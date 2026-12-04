# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "rbconfig"
require "timeout"
require "ll/rb"

class NativeRuntimeTest < Minitest::Test
  def test_acl_is_fail_closed_and_audited
    Dir.mktmpdir do |dir|
      audit = LL::RB::AuditLog.new(path: File.join(dir, "audit.log"))
      acl = LL::RB::ACL.new(audit: audit).grant("worker", "updates.read")
      assert acl.check("worker", "updates.read")
      refute acl.check("guest", "updates.read")
      assert_equal %w[allowed blocked], audit.snapshot.map(&:decision)
      assert File.stat(File.join(dir, "audit.log")).mode.to_s(8).end_with?("600")
    end
  end

  def test_lease_allows_one_owner_until_expiry
    Dir.mktmpdir do |dir|
      path = File.join(dir, "poll.lease")
      first = LL::RB::Lease.new(path, owner: "a", ttl: 10)
      second = LL::RB::Lease.new(path, owner: "b", ttl: 10)
      now = Time.at(100)
      assert first.acquire(now: now)
      refute second.acquire(now: now)
      assert first.owned?(now: now + 1)
      assert second.acquire(now: now + 11)
      assert_raises(LL::RB::Error) { first.release }
    end
  end

  def test_lease_renewal_extends_live_owner_but_cannot_revive_expired_owner
    Dir.mktmpdir do |dir|
      first = LL::RB::Lease.new(File.join(dir, "poll.lease"), owner: "a", ttl: 10)
      second = LL::RB::Lease.new(File.join(dir, "poll.lease"), owner: "b", ttl: 10)
      start = Time.at(100)

      assert first.acquire(now: start)
      assert first.renew(now: start + 9)
      refute second.acquire(now: start + 18)
      assert second.acquire(now: start + 20)
      refute first.renew(now: start + 20)
    end
  end

  def test_concurrent_lease_acquisition_has_single_winner
    Dir.mktmpdir do |dir|
      leases = %w[a b].map { |owner| LL::RB::Lease.new(File.join(dir, "poll.lease"), owner: owner, ttl: 10) }
      ready = Queue.new
      start = Queue.new
      results = Queue.new
      threads = leases.map do |lease|
        Thread.new do
          ready << true
          start.pop
          results << lease.acquire(now: Time.at(100))
        end
      end
      2.times { ready.pop }
      2.times { start << true }
      threads.each(&:join)

      assert_equal 1, 2.times.map { results.pop }.count(true)
    end
  end

  def test_shared_queue_claim_is_exclusive_across_clients
    Dir.mktmpdir do |dir|
      path = File.join(dir, "shared.queue")
      first = LL::RB::SharedDurableQueue.new(path: path, poll_interval: 0.005)
      second = LL::RB::SharedDurableQueue.new(path: path, poll_interval: 0.005)
      first.push("update_id" => 41)
      pending = first.stats
      assert_equal 1, pending.fetch(:pending)
      assert_equal 0, pending.fetch(:inflight)
      assert_operator pending.fetch(:spool_bytes), :>, 0
      assert_equal true, pending.fetch(:durable)
      ready = Queue.new
      start = Queue.new
      results = Queue.new
      threads = [first, second].map do |client|
        Thread.new do
          ready << true
          start.pop
          results << client.pop
        end
      end
      2.times { ready.pop }
      2.times { start << true }
      claimed = results.pop
      first.close
      second.close
      threads.each(&:join)
      outcomes = [claimed, results.pop]

      assert_equal 1, outcomes.count { |record| record.is_a?(Hash) }
      assert_equal 1, outcomes.count(&:nil?)
      owner = outcomes.compact.first
      inflight = second.stats
      assert_equal 0, inflight.fetch(:pending)
      assert_equal 1, inflight.fetch(:inflight)
      refute first.ack(owner.merge("_claim_token" => "not-the-owner"))
      assert first.ack(owner)
      assert_equal 0, second.size
    end
  end

  def test_shared_queue_recovers_expired_claim_after_worker_failure
    Dir.mktmpdir do |dir|
      now = 100.0
      path = File.join(dir, "shared.queue")
      first = LL::RB::SharedDurableQueue.new(path: path, claim_timeout: 5, base_delay: 0, clock: -> { now })
      original = first.push("update_id" => 77)
      claim = first.pop
      assert_equal original["id"], claim["id"]
      second = LL::RB::SharedDurableQueue.new(path: path, claim_timeout: 5, base_delay: 0, clock: -> { now })

      now = 106.0
      recovered = second.pop
      assert_equal 1, recovered["attempts"]
      refute first.ack(claim)
      assert second.ack(recovered)
      assert_equal 0, first.size
    end
  end

  def test_shared_queue_is_visible_to_separate_ruby_processes
    Dir.mktmpdir do |dir|
      path = File.join(dir, "shared.queue")
      queue = LL::RB::SharedDurableQueue.new(path: path)
      queue.push("update_id" => 501)
      queue.push("update_id" => 502)
      library = File.expand_path("../lib", __dir__)
      program = <<~'RUBY'
        require "ll/rb"
        queue = LL::RB::SharedDurableQueue.new(path: ARGV.fetch(0))
        claim = queue.pop
        abort "no shared claim" unless claim
        puts claim.fetch("id")
        abort "shared ACK failed" unless queue.ack(claim)
      RUBY
      workers = 2.times.map do
        IO.popen([RbConfig.ruby, "-I#{library}", "-e", program, path], "r")
      end
      results = workers.map do |worker|
        output = worker.read.strip
        worker.close
        [output, $?.success?]
      end

      assert_equal %w[501 502], results.map(&:first).sort
      assert results.all?(&:last)
      assert_equal 0, queue.size
    end
  end

  def test_bot_run_consumes_updates_from_injected_shared_queue
    Dir.mktmpdir do |dir|
      queue = LL::RB::SharedDurableQueue.new(path: File.join(dir, "shared.queue"), poll_interval: 0.005)
      bot = LL::RB::Bot.new(token: "test-token", schema: LL::RB::Schema.new({"methods" => {}}), queue: queue,
                            spool_path: "", dlq_path: "", workers: 1, polling_timeout: 0)
      update = {"update_id" => 88, "message" => {"text" => "shared"}}
      calls = 0
      processed = Queue.new
      bot.api.define_singleton_method(:updates) do |**_options|
        calls += 1
        calls == 1 ? [update] : []
      end
      bot.on_update do |context|
        processed << context.text
        bot.stop
      end

      bot.run(mode: "polling")

      assert_equal "shared", processed.pop
      assert_equal 0, queue.size
    end
  end

  def test_update_id_zero_is_accepted_but_negative_ids_are_rejected
    bot = LL::RB::Bot.new(token: "test-token", schema: LL::RB::Schema.new({"methods" => {}}),
                          spool_path: "", dlq_path: "", workers: 0)

    assert bot.valid_update?("update_id" => 0, "message" => {"text" => "first"})
    refute bot.valid_update?("update_id" => -1, "message" => {"text" => "invalid"})
    assert bot.enqueue("update_id" => 0, "message" => {"text" => "first"})
  end

  def test_bot_stops_poller_when_periodic_lease_renewal_is_lost
    lease = Object.new
    owned = true
    renewals = Queue.new
    lease.define_singleton_method(:ttl) { 0.03 }
    lease.define_singleton_method(:acquire) { true }
    lease.define_singleton_method(:renew) { renewals << true; owned = false; false }
    lease.define_singleton_method(:owned?) { owned }
    lease.define_singleton_method(:release) { true }
    bot = LL::RB::Bot.new(token: "test-token", schema: LL::RB::Schema.new({"methods" => {}}), lease: lease,
                          spool_path: "", dlq_path: "", workers: 0, polling_timeout: 0)
    bot.api.define_singleton_method(:updates) { |**_options| sleep(0.001); [] }

    bot.run(mode: "polling")

    assert renewals.pop
    assert bot.instance_variable_get(:@stop)
  end

  def test_native_policy_pipeline_can_transform_and_narrow
    bot = LL::RB::Bot.new(token: "test-token", schema: LL::RB::Schema.new({"methods" => {}}), spool_path: "", dlq_path: "", workers: 0)
    seen = []
    bot.transform_update { |update| update.merge("message" => update.fetch("message").merge("text" => "changed")) }
    bot.use { |ctx| seen << ctx.text; true }
    bot.authorize { |_ctx| false }
    bot.on_update { raise "must not run" }
    context = bot.handle("update_id" => 1, "message" => {"chat" => {"id" => 7}, "text" => "original"})
    assert_equal "changed", seen.first
    assert_equal 0, context.bot.instance_variable_get(:@update_handlers).length - 1
  end

  def test_before_update_hash_denial_stops_later_policy_stages
    bot = LL::RB::Bot.new(token: "test-token", schema: LL::RB::Schema.new({"methods" => {}}), spool_path: "", dlq_path: "", workers: 0)
    stages = []
    bot.before_update { |ctx| stages << [:before, ctx.text]; {"allow" => false} }
    bot.use { stages << :middleware; true }
    bot.authorize { stages << :authorize; true }
    bot.rate_limit { stages << :rate; true }
    bot.on_update { stages << :update }

    context = bot.handle("update_id" => 1, "message" => {"text" => "blocked"})

    assert_instance_of LL::RB::Context, context
    assert_equal [[:before, "blocked"]], stages
  end

  def test_authorization_and_rate_hooks_honor_structured_decisions
    bot = LL::RB::Bot.new(token: "test-token", schema: LL::RB::Schema.new({"methods" => {}}), spool_path: "", dlq_path: "", workers: 0)
    stages = []
    bot.authorize { |ctx| stages << [:authorize, ctx.user_id]; {allow: true} }
    bot.rate_limit { |ctx| stages << [:rate, ctx.user_id]; {"allow" => false, "bucket" => "user:42", "cost" => 2} }
    bot.on_update { stages << :update }

    bot.handle("update_id" => 1, "message" => {"from" => {"id" => 42}, "text" => "limited"})

    assert_equal [[:authorize, 42], [:rate, 42]], stages
  end

  def test_policy_rate_limiter_refills_weighted_cost_per_bucket
    now = 100.0
    limiter = LL::RB::PolicyRateLimiter.new(capacity: 3, refill_per_second: 1, max_buckets: 4, clock: -> { now })

    assert limiter.allow?("user:1", cost: 2)
    refute limiter.allow?("user:1", cost: 2)
    assert limiter.allow?("user:2", cost: 3)
    now += 1.1
    assert limiter.allow?("user:1", cost: 2)
    refute limiter.allow?("user:1", cost: 2)
    refute limiter.allow?("user:3", cost: 0)
    refute limiter.allow?("x" * (LL::RB::PolicyRateLimiter::MAX_BUCKET_BYTES + 1))
    assert_equal 2, limiter.size
  end

  def test_policy_rate_limiter_bounds_state_and_prunes_fully_refilled_buckets
    now = 0.0
    limiter = LL::RB::PolicyRateLimiter.new(capacity: 1, refill_per_second: 1, max_buckets: 1, clock: -> { now })

    assert limiter.allow?("old")
    refute limiter.allow?("new")
    assert_equal 1, limiter.size
    now = 1.0
    assert limiter.allow?("new")
    assert_equal 1, limiter.size
    assert_raises(ArgumentError) { LL::RB::PolicyRateLimiter.new(capacity: 0) }
  end

  def test_rate_policy_admits_cost_after_authorization_and_does_not_charge_denials
    now = 0.0
    bot = LL::RB::Bot.new(
      token: "test-token", schema: LL::RB::Schema.new({"methods" => {}}), spool_path: "", dlq_path: "", workers: 0,
      policy_rate_capacity: 1, policy_rate_refill_per_second: 1, policy_rate_clock: -> { now }
    )
    stages = []
    bot.authorize { stages << :authorize; true }
    bot.rate_limit do |ctx|
      stages << [:rate, ctx.text]
      {allow: ctx.text != "policy-denial", bucket: "shared", cost: 1}
    end
    bot.on_update { |ctx| stages << [:update, ctx.text] }

    bot.handle("update_id" => 1, "message" => {"text" => "policy-denial"})
    bot.handle("update_id" => 2, "message" => {"text" => "admitted"})
    bot.handle("update_id" => 3, "message" => {"text" => "quota-denial"})
    now = 1.0
    bot.handle("update_id" => 4, "message" => {"text" => "refilled"})

    assert_equal [
      :authorize, [:rate, "policy-denial"],
      :authorize, [:rate, "admitted"], [:update, "admitted"],
      :authorize, [:rate, "quota-denial"],
      :authorize, [:rate, "refilled"], [:update, "refilled"]
    ], stages
  end

  def test_authorization_hash_denial_short_circuits_rate_admission
    bot = LL::RB::Bot.new(token: "test-token", schema: LL::RB::Schema.new({"methods" => {}}), spool_path: "", dlq_path: "", workers: 0)
    stages = []
    bot.authorize { stages << :authorize; {allow: false} }
    bot.rate_limit { stages << :rate; true }
    bot.on_update { stages << :update }

    bot.handle("update_id" => 1, "message" => {"text" => "unauthorized"})

    assert_equal [:authorize], stages
  end

  def test_middleware_hash_denial_and_transformer_drop_keep_existing_semantics
    bot = LL::RB::Bot.new(token: "test-token", schema: LL::RB::Schema.new({"methods" => {}}), spool_path: "", dlq_path: "", workers: 0)
    stages = []
    bot.transform_update { |update| update.merge("transformed" => true) }
    bot.use { |ctx| stages << ctx.update["transformed"]; {allow: false} }
    bot.authorize { stages << :authorize; true }
    bot.on_update { stages << :update }

    bot.handle("update_id" => 1, "message" => {"text" => "middleware"})

    assert_equal [true], stages

    dropped = LL::RB::Bot.new(token: "test-token", schema: LL::RB::Schema.new({"methods" => {}}), spool_path: "", dlq_path: "", workers: 0)
    dropped.transform_update { nil }
    dropped.on_update { flunk "dropped update must not reach handlers" }
    assert_nil dropped.handle("update_id" => 2, "message" => {"text" => "dropped"})
  end

  def test_dead_letter_records_can_be_replayed
    Dir.mktmpdir do |dir|
      queue = LL::RB::DurableQueue.new(capacity: 4, spool_path: File.join(dir, "spool"), dlq_path: File.join(dir, "dlq"), max_attempts: 1)
      record = queue.push("update_id" => 1)
      queue.pop
      queue.fail(record, "boom")
      assert_equal 1, queue.dead_letters.length
      assert_equal 1, queue.replay_dead_letters
      assert_equal 1, queue.size
    end
  end

  def test_durable_queue_stats_track_pending_inflight_and_spool_bytes
    Dir.mktmpdir do |dir|
      queue = LL::RB::DurableQueue.new(capacity: 4, spool_path: File.join(dir, "spool"), dlq_path: File.join(dir, "dlq"))
      queue.push("update_id" => 1)
      pending = queue.stats
      assert_equal 1, pending.fetch(:pending)
      assert_equal 0, pending.fetch(:inflight)
      assert_operator pending.fetch(:spool_bytes), :>, 0
      assert_equal true, pending.fetch(:durable)

      record = queue.pop
      inflight = queue.stats
      assert_equal 0, inflight.fetch(:pending)
      assert_equal 1, inflight.fetch(:inflight)
      queue.ack(record)
      empty = queue.stats
      assert_equal 0, empty.fetch(:pending)
      assert_equal 0, empty.fetch(:inflight)
    end
  end

  def test_webhook_health_readiness_and_metrics_endpoints_report_bounded_outcomes
    bot = LL::RB::Bot.new(token: "test-token", schema: LL::RB::Schema.new({"methods" => {}}),
                          spool_path: "", dlq_path: "", workers: 0)
    runtime = Thread.new do
      bot.run(mode: "webhook", listen: "127.0.0.1:0", webhook_secret: "hook-secret")
    end
    begin
      Timeout.timeout(2) do
        sleep 0.005 until (server = bot.instance_variable_get(:@http_server)) && server.status == :Running
      end
      server = bot.instance_variable_get(:@http_server)
      origin = URI("http://127.0.0.1:#{server.config[:Port]}")
      post_update = lambda do |secret, update_id|
        uri = origin.dup
        uri.path = "/telegram/webhook"
        request = Net::HTTP::Post.new(uri)
        request["X-Telegram-Bot-Api-Secret-Token"] = secret
        request.body = JSON.generate("update_id" => update_id, "message" => {"text" => "metric test"})
        Net::HTTP.start(uri.host, uri.port) { |http| http.request(request) }
      end

      assert_equal "202", post_update.call("hook-secret", 101).code
      duplicate = post_update.call("hook-secret", 101)
      assert_equal "202", duplicate.code
      assert_equal "true", duplicate["X-LL-RB-Duplicate"]
      assert_equal "403", post_update.call("wrong-secret", 102).code

      health_uri = origin.dup
      health_uri.path = "/healthz"
      health = Net::HTTP.get_response(health_uri)
      assert_equal "200", health.code
      assert_equal 1, JSON.parse(health.body).fetch("queue")
      ready_uri = origin.dup
      ready_uri.path = "/readyz"
      assert_equal "200", Net::HTTP.get_response(ready_uri).code

      metrics_uri = origin.dup
      metrics_uri.path = "/metrics"
      metrics = Net::HTTP.get_response(metrics_uri)
      assert_equal "200", metrics.code
      assert_match(/text\/plain; version=0\.0\.4/, metrics["Content-Type"])
      assert_match(/ll_rb_webhook_requests_total\{outcome="accepted"\} 1/, metrics.body)
      assert_match(/ll_rb_webhook_requests_total\{outcome="duplicate"\} 1/, metrics.body)
      assert_match(/ll_rb_webhook_requests_total\{outcome="rejected"\} 1/, metrics.body)
      assert_match(/ll_rb_update_dedup_total\{outcome="duplicate"\} 1/, metrics.body)
      assert_match(/ll_rb_queue_enqueued_total 1/, metrics.body)
      assert_match(/ll_rb_queue_pending 1/, metrics.body)
      assert_match(/ll_rb_queue_inflight 0/, metrics.body)
      assert_match(/ll_rb_queue_spool_bytes 0/, metrics.body)
      assert_match(/ll_rb_queue_durable 0/, metrics.body)
      assert_match(/ll_rb_uptime_seconds [0-9.]+/, metrics.body)
      refute_match(/101|102|hook-secret|wrong-secret/, metrics.body)
    ensure
      bot.stop
      runtime.join(2)
      runtime.kill if runtime.alive?
    end
  end

  def test_policy_metrics_use_fixed_labels_and_preserve_fail_closed_errors
    bot = LL::RB::Bot.new(token: "test-token", schema: LL::RB::Schema.new({"methods" => {}}),
                          spool_path: "", dlq_path: "", workers: 0)
    bot.authorize { false }
    bot.handle("update_id" => 201, "message" => {"text" => "denied"})
    metrics = bot.instance_variable_get(:@metrics)
    assert_match(/ll_rb_policy_denials_total\{stage="authorize"\} 1/, metrics.render(queue_size: 0, workers: 0))

    failing = LL::RB::Bot.new(token: "test-token", schema: LL::RB::Schema.new({"methods" => {}}),
                              spool_path: "", dlq_path: "", workers: 0)
    failing.before_update { raise "policy backend unavailable" }
    assert_raises(RuntimeError) { failing.handle("update_id" => 202, "message" => {"text" => "error"}) }
    assert_match(/ll_rb_policy_errors_total 1/, failing.instance_variable_get(:@metrics).render(queue_size: 0, workers: 0))
    assert_raises(ArgumentError) { metrics.increment("ll_rb_policy_denials_total", stage: "user:201") }
  end

  def test_telegram_api_metrics_count_outcomes_and_only_safe_retry_attempts
    server = WEBrick::HTTPServer.new(Port: 0, BindAddress: "127.0.0.1", Logger: WEBrick::Log.new(File::NULL), AccessLog: [])
    mode = :retry_then_success
    calls = 0
    server.mount_proc("/") do |_request, response|
      calls += 1
      response["Content-Type"] = "application/json"
      response.body = if mode == :retry_then_success && calls == 1
                        '{"ok":false,"error_code":429,"description":"slow down","parameters":{"retry_after":0}}'
                      elsif mode == :failure
                        '{"ok":false,"error_code":400,"description":"bad request"}'
                      else
                        '{"ok":true,"result":{"id":1}}'
                      end
    end
    thread = Thread.new { server.start }
    begin
      sleep 0.005 until server.status == :Running
      bot = LL::RB::Bot.new(token: "test-token", schema: LL::RB::Schema.new({"methods" => {}}),
                            spool_path: "", dlq_path: "", workers: 0, api_requests_per_second: 1000,
                            api_retry_max_attempts: 2, api_retry_base_delay: 0, api_retry_max_delay: 0)
      bot.api.instance_variable_set(:@base_url, "http://127.0.0.1:#{server.config[:Port]}")

      assert_equal({"id" => 1}, bot.api.call("getMe"))
      mode = :failure
      assert_raises(LL::RB::Error) { bot.api.call("getMe") }
      mode = :success
      assert_equal({"id" => 1}, bot.api.call_get("getMe"))
      metrics = bot.instance_variable_get(:@metrics).render(queue_size: 0, workers: 0)
      assert_match(/ll_rb_telegram_api_requests_total\{operation="post",outcome="success"\} 1/, metrics)
      assert_match(/ll_rb_telegram_api_requests_total\{operation="post",outcome="error"\} 1/, metrics)
      assert_match(/ll_rb_telegram_api_requests_total\{operation="get",outcome="success"\} 1/, metrics)
      assert_match(/ll_rb_telegram_api_retries_total\{reason="retry_after"\} 1/, metrics)
    ensure
      server.shutdown
      thread.join
    end
  end

  def test_queue_retry_and_dead_letter_metrics_follow_durable_transitions
    Dir.mktmpdir do |dir|
      bot = LL::RB::Bot.new(token: "test-token", schema: LL::RB::Schema.new({"methods" => {}}),
                            spool_path: File.join(dir, "retry.spool"), dlq_path: File.join(dir, "retry.dlq"),
                            max_attempts: 2, base_delay: 0, workers: 0)
      attempts = 0
      bot.on_update do
        attempts += 1
        raise "first attempt" if attempts == 1
      end
      bot.enqueue("update_id" => 301, "message" => {"text" => "retry"})
      worker = Thread.new { bot.send(:worker_loop) }
      Timeout.timeout(2) { sleep 0.005 until bot.instance_variable_get(:@metrics).render(queue_size: 0, workers: 0).include?("ll_rb_queue_processed_total 1") }
      bot.stop
      worker.join(2)
      retry_metrics = bot.instance_variable_get(:@metrics).render(queue_size: 0, workers: 0)
      assert_match(/ll_rb_queue_failed_total 1/, retry_metrics)
      assert_match(/ll_rb_queue_retried_total 1/, retry_metrics)
      assert_match(/ll_rb_queue_processed_total 1/, retry_metrics)

      dlq_bot = LL::RB::Bot.new(token: "test-token", schema: LL::RB::Schema.new({"methods" => {}}),
                                spool_path: File.join(dir, "dlq.spool"), dlq_path: File.join(dir, "dlq.store"),
                                max_attempts: 1, base_delay: 0, workers: 0)
      dlq_bot.on_update { raise "terminal failure" }
      dlq_bot.enqueue("update_id" => 302, "message" => {"text" => "dead letter"})
      dlq_worker = Thread.new { dlq_bot.send(:worker_loop) }
      Timeout.timeout(2) { sleep 0.005 until dlq_bot.queue.dead_letters.length == 1 }
      dlq_bot.stop
      dlq_worker.join(2)
      dlq_metrics = dlq_bot.instance_variable_get(:@metrics).render(queue_size: 0, workers: 0)
      assert_match(/ll_rb_queue_failed_total 1/, dlq_metrics)
      assert_match(/ll_rb_dead_letters_total 1/, dlq_metrics)
      refute_match(/ll_rb_queue_retried_total 1/, dlq_metrics)
    end
  end

  def test_dsl_runner_applies_deployment_config_to_bot
    Dir.mktmpdir do |dir|
      config = LL::RB::Config.new(
        "queue_capacity" => 3,
        "spool_path" => "",
        "dlq_path" => "",
        "workers" => 0,
        "file_root" => dir,
        "api_requests_per_second" => 1_000,
        "api_retry_max_attempts" => 5,
        "api_retry_base_delay" => 0.25,
        "api_retry_max_delay" => 2.0,
        "api_retry" => {"max_attempts" => 2, "base_delay" => 0.5, "max_delay" => 1.0}
      )
      schema = LL::RB::Schema.new("methods" => {"sendMessage" => {"parameters" => []}})
      runner = LL::RB::DSLParser::Runner.new(token: "test-token", config: config, schema: schema)
      thread_key = :ll_rb_deployment_config
      prior = Thread.current[thread_key]
      Thread.current[thread_key] = {"workers" => 99}

      bot = runner.run(LL::RB::DSLParser::Program.new(routes: []))

      assert_equal 3, bot.queue.instance_variable_get(:@capacity)
      assert_equal 0, bot.instance_variable_get(:@worker_count)
      assert_equal File.expand_path(dir), bot.telegram.instance_variable_get(:@file_root)
      assert_equal 5, bot.telegram.instance_variable_get(:@retry_max_attempts)
      assert_equal 0.25, bot.telegram.instance_variable_get(:@retry_base_delay)
      assert_equal 2.0, bot.telegram.instance_variable_get(:@retry_max_delay)
      assert_equal({"workers" => 99}, Thread.current[thread_key])

      nested = LL::RB::Config.new(
        "spool_path" => "",
        "dlq_path" => "",
        "workers" => 0,
        "api_retry" => {"max_attempts" => 4, "base_delay" => 0.75, "max_delay" => 3.0}
      )
      nested_bot = LL::RB::DSLParser::Runner.new(token: "test-token", config: nested, schema: schema)
        .run(LL::RB::DSLParser::Program.new(routes: []))
      assert_equal 4, nested_bot.telegram.instance_variable_get(:@retry_max_attempts)
      assert_equal 0.75, nested_bot.telegram.instance_variable_get(:@retry_base_delay)
      assert_equal 3.0, nested_bot.telegram.instance_variable_get(:@retry_max_delay)
    ensure
      Thread.current[thread_key] = prior
    end
  end

  def test_dsl_runner_fetches_configured_api_schema_url
    schema_url = "https://schema.example.test/api.min.json"
    config = LL::RB::Config.new("api_schema_url" => schema_url)
    schema = LL::RB::Schema.new("methods" => {"sendMessage" => {"parameters" => []}})
    fetched_url = nil

    LL::RB::Schema.stub(:fetch, ->(url) { fetched_url = url; schema }) do
      LL::RB::DSLParser::Runner.new(token: "test-token", config: config)
    end

    assert_equal schema_url, fetched_url
  end

  def test_schema_array_of_type_is_checked
    schema = LL::RB::Schema.new("methods" => {"example" => {"parameters" => [{"name" => "items", "types" => ["Array of String"]}]}})
    telegram = LL::RB::Telegram.new("test", schema: schema)
    error = assert_raises(LL::RB::Error) { telegram.call("example", "items" => "not-an-array") }
    assert_match(/schema type/, error.message)
  end

  def test_telegram_client_supports_get_and_explicit_form_checked_calls
    server = WEBrick::HTTPServer.new(Port: 0, BindAddress: "127.0.0.1", Logger: WEBrick::Log.new(File::NULL), AccessLog: [])
    received = Queue.new
    server.mount_proc("/") do |request, response|
      received << [request.request_method, request.query, request["content-type"]]
      response["Content-Type"] = "application/json"
      response.body = '{"ok":true,"result":"ok"}'
    end
    thread = Thread.new { server.start }
    begin
      sleep 0.01 until server.status == :Running
      schema = LL::RB::Schema.new("methods" => {
        "exampleGet" => {"parameters" => [{"name" => "search", "type" => "String"}]},
        "sendMessage" => {"parameters" => [{"name" => "text", "type" => "String"}]}
      })
      telegram = LL::RB::Telegram.new("secret", schema: schema, base_url: "http://127.0.0.1:#{server.config[:Port]}", requests_per_second: 1000)
      assert_equal "ok", telegram.call_get_checked("exampleGet", "search" => "a b")
      assert_equal "ok", telegram.call_form("sendMessage", "text" => "hello world")
      get = received.pop
      post = received.pop
      assert_equal "GET", get[0]
      assert_equal "a b", get[1]["search"]
      assert_equal "POST", post[0]
      assert_match(%r{application/x-www-form-urlencoded}, post[2])
      assert_raises(LL::RB::Error) { telegram.call_checked("sendMessage", "unknown" => 1) }
    ensure
      server.shutdown
      thread.join
    end
  end

  def test_telegram_errors_expose_canonical_metadata_and_redact_token
    server = WEBrick::HTTPServer.new(Port: 0, BindAddress: "127.0.0.1", Logger: WEBrick::Log.new(File::NULL), AccessLog: [])
    server.mount_proc("/") do |_request, response|
      response["Content-Type"] = "application/json"
      response.body = '{"ok":false,"error_code":400,"description":"bad secret","parameters":{"retry_after":2,"migrate_to_chat_id":-100}}'
    end
    thread = Thread.new { server.start }
    begin
      sleep 0.01 until server.status == :Running
      telegram = LL::RB::Telegram.new("secret", base_url: "http://127.0.0.1:#{server.config[:Port]}", requests_per_second: 1000, retry_max_attempts: 1)
      error = assert_raises(LL::RB::Error) { telegram.call("sendMessage", "text" => "hi") }
      assert_equal 400, error.error_code
      assert_equal 2, error.retry_after
      assert_equal(-100, error.migrate_to_chat_id)
      assert_equal({"retry_after" => 2, "migrate_to_chat_id" => -100}, error.parameters)
      assert_equal "bad [REDACTED]", error.message
      refute_includes error.message, "secret"
    ensure
      server.shutdown
      thread.join
    end
  end

  def test_schema_numeric_minimum_and_maximum_are_enforced
    schema = LL::RB::Schema.new("methods" => {"example" => {"parameters" => [
      {"name" => "count", "type" => "Integer", "minimum" => 1, "maximum" => 5}
    ]}})
    telegram = LL::RB::Telegram.new("test", schema: schema)

    assert telegram.send(:validate_method_params!, "example", {"count" => 1})
    assert telegram.send(:validate_method_params!, "example", {"count" => "5"})
    assert_match(/below schema minimum/, assert_raises(LL::RB::Error) {
      telegram.send(:validate_method_params!, "example", {"count" => 0})
    }.message)
    assert_match(/exceeds schema maximum/, assert_raises(LL::RB::Error) {
      telegram.send(:validate_method_params!, "example", {"count" => 6})
    }.message)
  end

  def test_explicit_checked_api_helpers_require_a_loaded_schema
    telegram = LL::RB::Telegram.new("test", requests_per_second: 1000)

    assert_match(/schema-checked calls require/, assert_raises(LL::RB::Error) {
      telegram.call_checked("getMe")
    }.message)
    assert_match(/schema-checked calls require/, assert_raises(LL::RB::Error) {
      telegram.call_get_checked("getMe")
    }.message)
  end

  def test_interval_scheduler_waits_for_active_callback_on_stop
    scheduler = LL::RB::IntervalScheduler.new
    entered = Queue.new
    release = Queue.new
    calls = 0
    scheduler.add(0) { flunk "invalid task ran" }
    scheduler.add(0.005) do
      calls += 1
      entered << true
      release.pop
    end

    assert scheduler.start
    refute scheduler.start
    Timeout.timeout(1) { entered.pop }
    stopper = Thread.new { scheduler.stop }
    sleep 0.02
    assert stopper.alive?, "stop must wait for the running callback"
    release << true
    Timeout.timeout(1) { stopper.join }
    refute scheduler.running?
    assert_equal 1, calls
  end

  def test_bot_every_is_lifecycle_managed_and_joins_active_callback
    bot = LL::RB::Bot.new(token: "test-token", schema: LL::RB::Schema.new({"methods" => {}}),
                          spool_path: "", dlq_path: "", workers: 0)
    entered_run = Queue.new
    entered_callback = Queue.new
    release = Queue.new
    bot.define_singleton_method(:poll_loop) do
      entered_run << true
      sleep 0.001 until @stop
    end
    registered = bot.every(0.005) do
      entered_callback << true
      release.pop
    end
    assert_same bot, registered

    runtime = Thread.new { bot.run(mode: "polling") }
    Timeout.timeout(1) { entered_run.pop }
    Timeout.timeout(1) { entered_callback.pop }
    assert_raises(RuntimeError) { bot.every(1) {} }
    bot.stop
    sleep 0.02
    assert runtime.alive?, "run cleanup must wait for an active scheduled callback"
    release << true
    Timeout.timeout(1) { runtime.join }

    failed = LL::RB::Bot.new(token: "test-token", schema: LL::RB::Schema.new({"methods" => {}}),
                             spool_path: "", dlq_path: "", workers: 0)
    assert_raises(ArgumentError) { failed.run(mode: "invalid") }
    assert_same failed, failed.every(1) {}
  end
end
