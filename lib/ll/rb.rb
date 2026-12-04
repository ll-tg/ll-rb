# frozen_string_literal: true

require "json"
require "net/http"
require "uri"
require "openssl"
require "ipaddr"
require "webrick"
require "webrick/https"
require "securerandom"
require "time"
require "fileutils"
require "pathname"
require "pstore"
require "zlib"
require_relative "rb/scheduler"

module LL
  module RB
    API_SCHEMA_URL = "https://raw.githubusercontent.com/ll-tg/api/main/api.min.json"
    WORKER_COUNT = 9
    WEBHOOK_MAX_BYTES = 1_048_576
    EVENT_KEYS = %w[
      message edited_message channel_post edited_channel_post business_message
      edited_business_message deleted_business_messages callback_query inline_query
      chosen_inline_result shipping_query pre_checkout_query my_chat_member chat_member
      chat_join_request poll poll_answer message_reaction message_reaction_count chat_boost
      removed_chat_boost business_connection purchased_paid_media guest_message widget_query
      shared_widget_query managed_bot subscription stopped_message_generation
    ].freeze
    CONTEXT_FIELDS = %w[
      text chat_id callback_query_id inline_query_id shipping_query_id
      pre_checkout_query_id event_id update_id user_id message_id data query invoice_payload
    ].freeze

    class Error < StandardError
      attr_reader :retry_after, :error_code, :migrate_to_chat_id, :parameters

      def initialize(message, retry_after: nil, error_code: nil, migrate_to_chat_id: nil, parameters: nil)
        super(message)
        @retry_after = retry_after
        @error_code = error_code
        @migrate_to_chat_id = migrate_to_chat_id
        @parameters = parameters
      end
    end

    AuditEntry = Struct.new(:at, :principal, :action, :decision, keyword_init: true)

    class AuditLog
      def initialize(path: nil, max_entries: 10_000)
        @path = path.to_s
        @max_entries = Integer(max_entries)
        raise ArgumentError, "audit max_entries must be positive" unless @max_entries.positive?
        @mutex = Mutex.new
        @entries = []
        load!
      end

      def record(principal, action, decision)
        entry = AuditEntry.new(at: Time.now.utc, principal: clean(principal), action: clean(action), decision: clean(decision))
        @mutex.synchronize do
          @entries = (@entries + [entry]).last(@max_entries)
          if @path != ""
            directory = File.dirname(@path)
            FileUtils.mkdir_p(directory, mode: 0o700) unless directory == "."
            File.open(@path, File::WRONLY | File::CREAT | File::APPEND, 0o600) { |file| file.write([entry.at.iso8601(9), entry.principal, entry.action, entry.decision].join("\t") + "\n") }
            File.chmod(0o600, @path)
          end
        end
        entry
      rescue SystemCallError => e
        raise Error, "audit persistence failed: #{e.message}"
      end

      def snapshot = @mutex.synchronize { @entries.map(&:dup) }

      private

      def clean(value) = value.to_s.gsub(/[\t\r\n]/, " ")[0, 256]

      def load!
        return if @path == "" || !File.file?(@path)
        File.foreach(@path).last(@max_entries).each do |line|
          at, principal, action, decision = line.chomp.split("\t", 4)
          next unless at && principal && action && decision
          @entries << AuditEntry.new(at: Time.iso8601(at), principal: principal, action: action, decision: decision)
        end
      rescue ArgumentError, SystemCallError => e
        raise Error, "invalid audit log: #{e.message}"
      end
    end

    # Process-local weighted token buckets for structured rate_limit decisions.
    # This is intentionally bounded and is not shared across processes/hosts.
    class PolicyRateLimiter
      DEFAULT_CAPACITY = 30
      DEFAULT_REFILL_PER_SECOND = 30.0
      DEFAULT_MAX_BUCKETS = 10_000
      MAX_BUCKET_BYTES = 256
      PRUNE_INTERVAL = 1.0
      Bucket = Struct.new(:tokens, :updated_at)

      def initialize(capacity: DEFAULT_CAPACITY, refill_per_second: DEFAULT_REFILL_PER_SECOND,
                     max_buckets: DEFAULT_MAX_BUCKETS, clock: nil)
        @capacity = Float(capacity)
        @refill_per_second = Float(refill_per_second)
        @max_buckets = Integer(max_buckets)
        raise ArgumentError, "policy rate capacity must be positive and finite" unless @capacity.positive? && @capacity.finite?
        raise ArgumentError, "policy rate refill must be positive and finite" unless @refill_per_second.positive? && @refill_per_second.finite?
        raise ArgumentError, "policy rate max_buckets must be positive" unless @max_buckets.positive?

        @clock = clock || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
        raise ArgumentError, "policy rate clock must respond to call" unless @clock.respond_to?(:call)
        @buckets = {}
        @last_pruned_at = nil
        @mutex = Mutex.new
      end

      def allow?(bucket, cost: 1)
        return false unless cost.is_a?(Integer) && cost.positive?

        raw_key = bucket.nil? ? "default" : bucket.to_s
        return false if raw_key.bytesize > MAX_BUCKET_BYTES
        key = raw_key.dup
        key = "default" if key.empty?

        @mutex.synchronize do
          now = Float(@clock.call)
          return false unless now.finite?
          entry = @buckets[key]
          unless entry
            if @buckets.length >= @max_buckets
              prune_expired(now) if @last_pruned_at.nil? || now - @last_pruned_at >= PRUNE_INTERVAL
              return false if @buckets.length >= @max_buckets
            end
            return false if cost > @capacity
            @buckets[key] = Bucket.new(@capacity - cost, now)
            return true
          end

          elapsed = [now - entry.updated_at, 0.0].max
          tokens = [@capacity, entry.tokens + elapsed * @refill_per_second].min
          @buckets[key] = Bucket.new(tokens, now)
          return false if tokens < cost

          @buckets[key].tokens -= cost
          true
        end
      rescue ArgumentError, TypeError, RangeError
        false
      end

      def size = @mutex.synchronize { @buckets.size }

      private

      def prune_expired(now)
        fully_refilled_after = @capacity / @refill_per_second
        @buckets.delete_if do |_key, entry|
          now >= entry.updated_at && now - entry.updated_at >= fully_refilled_after
        end
        @last_pruned_at = now
      end
    end

    class ACL
      def initialize(audit: nil)
        @audit = audit
        @rules = Hash.new { |hash, key| hash[key] = {} }
        @mutex = Mutex.new
      end

      def grant(principal, capability)
        @mutex.synchronize { @rules[principal.to_s][capability.to_s] = true }
        self
      end

      def revoke(principal, capability)
        @mutex.synchronize { @rules[principal.to_s].delete(capability.to_s) }
        self
      end

      def check(principal, capability, policy: nil, context: nil)
        allowed = @mutex.synchronize { @rules[principal.to_s][capability.to_s] == true }
        allowed = !!policy.call(context, principal.to_s, capability.to_s) if allowed && policy
        @audit&.record(principal, capability, allowed ? "allowed" : "blocked")
        allowed
      rescue StandardError
        @audit&.record(principal, capability, "blocked") rescue nil
        false
      end
    end

    class Lease
      MAGIC = "LLRB1"
      attr_reader :ttl

      def initialize(path, owner:, ttl: 15.0)
        @path, @owner, @ttl = path.to_s, owner.to_s, Float(ttl)
        raise ArgumentError, "lease owner is required" if @owner.empty?
        raise ArgumentError, "lease ttl must be positive" unless @ttl.positive?
        @mutex = Mutex.new
      end

      def acquire(now: Time.now)
        @mutex.synchronize do
          with_lock do
            current = read_record
            return false if current && current[:expires] > now.to_f && current[:owner] != @owner
            write_record(owner: @owner, expires: now.to_f + @ttl, epoch: (current ? current[:epoch] + 1 : 1))
            true
          end
        end
      end

      def renew(now: Time.now)
        @mutex.synchronize do
          with_lock do
            current = read_record
            return false unless current && current[:owner] == @owner && current[:expires] > now.to_f
            write_record(owner: @owner, expires: now.to_f + @ttl, epoch: current[:epoch])
            true
          end
        end
      end

      def release
        @mutex.synchronize do
          with_lock do
            current = read_record
            raise Error, "lease owned by another process" if current && current[:owner] != @owner
            File.delete(@path) if File.file?(@path)
          end
        end
        true
      end

      def owned?(now: Time.now)
        record = read_record
        record && record[:owner] == @owner && record[:expires] > now.to_f
      end

      private

      def with_lock
        directory = File.dirname(@path)
        FileUtils.mkdir_p(directory, mode: 0o700) unless directory == "."
        File.open("#{@path}.lock", File::RDWR | File::CREAT, 0o600) { |file| file.flock(File::LOCK_EX); yield }
      end

      def read_record
        return nil unless File.file?(@path)
        raw = File.binread(@path).split("\0", 4)
        raise Error, "invalid lease record" unless raw.length == 4 && raw[0] == MAGIC
        {owner: raw[3], expires: Float(raw[1]), epoch: Integer(raw[2], 10)}
      rescue ArgumentError, Errno::ENOENT
        raise Error, "invalid lease record"
      end

      def write_record(owner:, expires:, epoch:)
        temp = "#{@path}.tmp.#{$$}.#{Thread.current.object_id}"
        File.open(temp, File::WRONLY | File::CREAT | File::TRUNC, 0o600) { |file| file.write([MAGIC, expires, epoch, owner].join("\0")); file.fsync }
        File.rename(temp, @path)
      ensure
        File.delete(temp) if temp && File.file?(temp)
      end
    end

    class HotReloader
      def initialize(path, interval: 1.0, &reload)
        @path, @interval, @reload = path.to_s, Float(interval), reload
        raise ArgumentError, "reload callback is required" unless @reload
      end

      def run(stop: nil)
        previous = File.file?(@path) ? File.mtime(@path) : nil
        until stop&.call
          if File.file?(@path) && (!previous || File.mtime(@path) > previous)
            @reload.call(File.binread(@path))
            previous = File.mtime(@path)
          end
          sleep(@interval)
        end
      end
    end

    class TLSReloader
      def initialize(cert_path, key_path)
        @cert_path, @key_path = cert_path.to_s, key_path.to_s
        raise ArgumentError, "TLS certificate and key are required" if @cert_path.empty? || @key_path.empty?
        @mutex = Mutex.new
        @certificate = load_certificate
        @mtimes = mtimes
      end

      def certificate
        @mutex.synchronize do
          current = mtimes
          @certificate = load_certificate if current != @mtimes
          @mtimes = current
          @certificate
        end
      end

      def ssl_options(verify_client: false, ca: nil)
        raise ArgumentError, "client certificate verification requires a CA" if verify_client && ca.to_s.empty?
        {SSLEnable: true, SSLCertificate: certificate[0], SSLPrivateKey: certificate[1], SSLVerifyClient: verify_client ? (OpenSSL::SSL::VERIFY_PEER | OpenSSL::SSL::VERIFY_FAIL_IF_NO_PEER_CERT) : OpenSSL::SSL::VERIFY_NONE}.tap do |options|
          options[:SSLCACertificateFile] = ca if ca && !ca.empty?
        end
      end

      private

      def mtimes = [File.mtime(@cert_path), File.mtime(@key_path)]

      def load_certificate
        [OpenSSL::X509::Certificate.new(File.binread(@cert_path)), OpenSSL::PKey.read(File.binread(@key_path))]
      rescue SystemCallError, OpenSSL::OpenSSLError => e
        raise Error, "TLS certificate reload failed: #{e.message}"
      end
    end

    # A deliberately bounded TOML reader for deployment configuration. Unsupported
    # syntax raises instead of being silently coerced into a different value.
    class Config
      attr_reader :data

      def initialize(data = {})
        @data = data
      end

      def [](key)
        @data[key.to_s]
      end

      def fetch(key, default = nil)
        @data.fetch(key.to_s, default)
      end

      def dig(*keys)
        keys.reduce(@data) do |value, key|
          value.is_a?(Hash) ? value[key.to_s] : nil
        end
      end

      def self.load(path)
        result = {}
        section = nil
        declared_tables = {}
        File.foreach(path).with_index(1) do |raw, line_number|
          line = strip_comment(raw).strip
          next if line.empty?

          if (match = line.match(/\A\[([A-Za-z0-9_.-]+)\]\z/))
            table_path = match[1]
            raise ArgumentError, "config line #{line_number}: duplicate table #{table_path}" if declared_tables[table_path]
            declared_tables[table_path] = true
            section = table_path.split(".").reduce(result) do |hash, key|
              raise ArgumentError, "config line #{line_number}: table conflicts with a value" unless hash.is_a?(Hash)
              hash[key] ||= {}
            end
            raise ArgumentError, "config line #{line_number}: table conflicts with a value" unless section.is_a?(Hash)
            next
          end

          key, raw_value = split_assignment(line)
          raise ArgumentError, "config line #{line_number}: malformed assignment" unless key && raw_value
          key = key.strip
          raise ArgumentError, "config line #{line_number}: invalid key" unless key.match?(/\A[A-Za-z0-9_-]+\z/)
          raise ArgumentError, "config line #{line_number}: empty value" if raw_value.strip.empty?

          table = section || result
          raise ArgumentError, "config line #{line_number}: duplicate key #{key}" if table.key?(key)
          table[key] = parse_value(raw_value.strip, line_number)
        end
        new(result)
      end

      def self.strip_comment(line)
        quote = nil
        escaped = false
        line.each_char.with_index do |char, index|
          if quote == '"'
            if escaped
              escaped = false
            elsif char == "\\"
              escaped = true
            elsif char == '"'
              quote = nil
            end
          elsif quote == "'"
            quote = nil if char == "'"
          elsif char == '"' || char == "'"
            quote = char
          elsif char == "#"
            return line[0...index]
          end
        end
        raise ArgumentError, "unterminated quoted string" if quote
        line
      end

      def self.split_assignment(line)
        quote = nil
        escaped = false
        line.each_char.with_index do |char, index|
          if quote == '"'
            if escaped
              escaped = false
            elsif char == "\\"
              escaped = true
            elsif char == '"'
              quote = nil
            end
          elsif quote == "'"
            quote = nil if char == "'"
          elsif char == '"' || char == "'"
            quote = char
          elsif char == "="
            return [line[0...index], line[(index + 1)..]]
          end
        end
        [nil, nil]
      end

      def self.parse_value(value, line_number)
        if value.start_with?('"')
          parsed = JSON.parse(value)
          raise ArgumentError, "config line #{line_number}: expected a string" unless parsed.is_a?(String)
          parsed
        elsif value.start_with?("'")
          raise ArgumentError, "config line #{line_number}: malformed literal string" unless value.end_with?("'") && value.length >= 2
          value[1...-1]
        elsif value == "true"
          true
        elsif value == "false"
          false
        elsif value.match?(/\A[+-]?(?:0|[1-9][0-9_]*)\z/)
          Integer(value.delete("_"), 10)
        elsif value.match?(/\A[+-]?(?:[0-9][0-9_]*)?\.[0-9][0-9_]*(?:[eE][+-]?[0-9]+)?\z/)
          Float(value.delete("_"))
        elsif value.start_with?("[") && value.end_with?("]")
          inside = value[1...-1].strip
          return [] if inside.empty?
          split_array(inside).map { |part| parse_value(part.strip, line_number) }
        else
          raise ArgumentError, "config line #{line_number}: unsupported value #{value.inspect}"
        end
      rescue JSON::ParserError, ArgumentError => e
        raise ArgumentError, "config line #{line_number}: #{e.message}"
      end

      def self.split_array(value)
        parts = []
        start = 0
        depth = 0
        quote = nil
        escaped = false
        value.each_char.with_index do |char, index|
          if quote == '"'
            if escaped
              escaped = false
            elsif char == "\\"
              escaped = true
            elsif char == '"'
              quote = nil
            end
          elsif quote == "'"
            quote = nil if char == "'"
          elsif char == '"' || char == "'"
            quote = char
          elsif char == "["
            depth += 1
          elsif char == "]"
            depth -= 1
          elsif char == "," && depth.zero?
            parts << value[start...index]
            start = index + 1
          end
        end
        raise ArgumentError, "malformed array" if quote || depth != 0
        parts << value[start..]
        parts.reject { |part| part.strip.empty? }
      end
    end

    class Schema
      attr_reader :methods, :types, :version, :source_sha256

      def initialize(payload)
        raise Error, "schema payload must be an object" unless payload.is_a?(Hash)
        root = payload
        api = root["api"].is_a?(Hash) ? root["api"] : {}
        @methods = root["methods"] || api["methods"] || {}
        @types = root["types"] || api["types"] || {}
        @methods = @methods.each_with_object({}) { |item, out| out[item["name"]] = item } if @methods.is_a?(Array)
        raise Error, "schema methods must be an object or array" unless @methods.is_a?(Hash)
        raise Error, "schema contains invalid method definitions" unless @methods.all? do |name, item|
          name.match?(/\A[a-z][A-Za-z0-9]*\z/) && item.is_a?(Hash) &&
            [item["fields"], item["parameters"], item["params"]].compact.all? do |fields|
              fields.is_a?(Array) && fields.all? { |field| field.is_a?(String) || (field.is_a?(Hash) && field["name"].is_a?(String)) }
            end
        end
        @version = root["version"] || api["version"]
        @source_sha256 = root["source_sha256"]
      end

      def method?(name)
        @methods.key?(name.to_s)
      end

      def method_names
        @methods.keys
      end

      def empty?
        @methods.empty?
      end

      def parameters(name)
        item = @methods[name.to_s]
        item.is_a?(Hash) ? (item["fields"] || item["parameters"] || item["params"] || []) : []
      end

      # Build parser metadata from the live response; never persist a remote schema.
      def parser_catalog
        @methods.each_with_object({}) do |(name, item), catalog|
          raw = item["fields"] || item["parameters"] || item["params"] || []
          parameters = raw.is_a?(Array) ? raw.filter_map do |parameter|
            if parameter.is_a?(Hash) && parameter["name"].is_a?(String)
              parameter.slice("name", "type", "types", "range", "minimum", "maximum", "required")
            elsif parameter.is_a?(String)
              {"name" => parameter}
            end
          end : []
          required = Array(item["required"])
          parameters.each do |parameter|
            required << parameter["name"] if parameter["required"] == true
          end
          catalog[name] = {"parameters" => parameters, "required" => required.uniq}
        end
      end

      def self.fetch(url = API_SCHEMA_URL, timeout: 15)
        uri = URI(url)
        raise Error, "schema URL must use HTTPS" unless uri.is_a?(URI::HTTPS)
        raise Error, "schema URL must include a host" if uri.host.to_s.empty?
        timeout = Float(timeout)
        raise Error, "schema timeout must be positive" unless timeout.positive? && timeout.finite?
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = true
        http.open_timeout = timeout
        http.read_timeout = timeout
        response = http.get(uri.request_uri)
        raise Error, "schema fetch failed: HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)
        raise Error, "schema response exceeds 8 MiB" if response.body.to_s.bytesize > 8 * 1024 * 1024
        schema = new(JSON.parse(response.body))
        raise Error, "schema fetch failed: no Telegram methods were present" if schema.empty?
        raise Error, "schema fetch failed: invalid Telegram API version" unless schema.version.is_a?(String) && schema.version.match?(/\ABot API \d+(?:\.\d+)*\z/)
        raise Error, "schema fetch failed: method count exceeds 2,000" if schema.methods.length > 2_000
        schema
      rescue URI::InvalidURIError, SocketError, SystemCallError, JSON::ParserError, Net::OpenTimeout, Net::ReadTimeout, ArgumentError => e
        raise Error, "schema fetch failed: #{e.message}"
      end
    end

    # Fixed metric names and label values keep cardinality independent of user
    # data, Telegram method names, error strings, or update identifiers.
    class PrometheusMetrics
      SERIES = {
        "ll_rb_webhook_requests_total" => {"outcome" => %w[accepted duplicate rejected]},
        "ll_rb_polling_requests_total" => {"outcome" => %w[success error]},
        "ll_rb_telegram_api_requests_total" => {"operation" => %w[post get], "outcome" => %w[success error]},
        "ll_rb_telegram_api_retries_total" => {"reason" => %w[retry_after connect_failure]},
        "ll_rb_policy_denials_total" => {"stage" => %w[before_update middleware acl authorize rate_policy rate_admission]},
        "ll_rb_policy_errors_total" => {},
        "ll_rb_update_dedup_total" => {"outcome" => %w[accepted duplicate]},
        "ll_rb_queue_enqueued_total" => {},
        "ll_rb_queue_rejected_total" => {},
        "ll_rb_queue_processed_total" => {},
        "ll_rb_queue_failed_total" => {},
        "ll_rb_queue_retried_total" => {},
        "ll_rb_dead_letters_total" => {},
        "ll_rb_queue_processing_total" => {"outcome" => %w[acknowledged retried dead_lettered]}
      }.freeze

      def initialize
        @started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @mutex = Mutex.new
        @counters = Hash.new(0)
      end

      def start!
        @mutex.synchronize { @started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC) }
      end

      def increment(metric, **labels)
        dimensions = SERIES.fetch(metric.to_s) { raise ArgumentError, "unknown metric series" }
        labels = labels.transform_keys(&:to_s)
        raise ArgumentError, "invalid metric labels" unless labels.keys.sort == dimensions.keys.sort &&
          labels.all? { |key, value| dimensions.fetch(key).include?(value.to_s) }
        key = [metric.to_s, *labels.sort.flatten.map(&:to_s)]
        @mutex.synchronize { @counters[key] += 1 }
      end

      def render(queue_size:, workers:, queue_pending: nil, queue_inflight: 0,
                 queue_spool_bytes: 0, queue_durable: false)
        uptime = @mutex.synchronize { Process.clock_gettime(Process::CLOCK_MONOTONIC) - @started_at }
        lines = []
        SERIES.each do |name, dimensions|
          lines << "# HELP #{name} Bounded runtime event counter."
          lines << "# TYPE #{name} counter"
          combinations = dimensions.values.reduce([[]]) do |sets, values|
            sets.flat_map { |prefix| values.map { |value| prefix + [value] } }
          end
          combinations.each do |values|
            labels = dimensions.keys.zip(values).map { |key, value| %(#{key}="#{value}") }.join(",")
            key = [name, *dimensions.keys.zip(values).flatten]
            value = @mutex.synchronize { @counters[key] }
            lines << (labels.empty? ? "#{name} #{value}" : "#{name}{#{labels}} #{value}")
          end
        end
        lines.concat([
          "# HELP ll_rb_queue_size Current pending and in-flight queue records.",
          "# TYPE ll_rb_queue_size gauge",
          "ll_rb_queue_size #{Integer(queue_size)}",
          "# HELP ll_rb_queue_pending Current records waiting to be processed.",
          "# TYPE ll_rb_queue_pending gauge",
          "ll_rb_queue_pending #{Integer(queue_pending.nil? ? queue_size : queue_pending)}",
          "# HELP ll_rb_queue_inflight Current records being processed by workers.",
          "# TYPE ll_rb_queue_inflight gauge",
          "ll_rb_queue_inflight #{Integer(queue_inflight)}",
          "# HELP ll_rb_queue_spool_bytes Current durable queue spool size in bytes.",
          "# TYPE ll_rb_queue_spool_bytes gauge",
          "ll_rb_queue_spool_bytes #{Integer(queue_spool_bytes)}",
          "# HELP ll_rb_queue_durable Whether the queue has a durable spool configured (1 or 0).",
          "# TYPE ll_rb_queue_durable gauge",
          "ll_rb_queue_durable #{queue_durable ? 1 : 0}",
          "# HELP ll_rb_workers Configured worker thread count.",
          "# TYPE ll_rb_workers gauge",
          "ll_rb_workers #{Integer(workers)}",
          "# HELP ll_rb_uptime_seconds Seconds since Bot#run started (or collector creation before run).",
          "# TYPE ll_rb_uptime_seconds gauge",
          "ll_rb_uptime_seconds #{uptime}"
        ])
        lines.join("\n") + "\n"
      end
    end

    class ApiRateLimiter
      def initialize(requests_per_second)
        rate = Float(requests_per_second)
        raise ArgumentError, "api_requests_per_second must be positive" unless rate.positive? && rate.finite?
        @interval = 1.0 / rate
        @mutex = Mutex.new
        @next_at = nil
      end

      def wait
        @mutex.synchronize do
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          sleep(@next_at - now) if @next_at && @next_at > now
          @next_at = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @interval
        end
      end
    end

    class Telegram
      attr_reader :token, :schema

      def initialize(token, schema: nil, timeout: 30, base_url: "https://api.telegram.org", file_root: nil, metrics: nil,
                     requests_per_second: 30, retry_max_attempts: 3, retry_base_delay: 1.0,
                     retry_max_delay: 30.0)
        raise ArgumentError, "token is required" if token.to_s.empty?
        @token = token.to_s
        @schema = schema
        @timeout = Float(timeout)
        @base_url = base_url.to_s.sub(%r{/+\z}, "")
        @file_root = file_root && !file_root.to_s.empty? ? File.expand_path(file_root.to_s) : nil
        @metrics = metrics
        @api_rate_limiter = ApiRateLimiter.new(requests_per_second)
        @retry_max_attempts = Integer(retry_max_attempts)
        @retry_base_delay = Float(retry_base_delay)
        @retry_max_delay = Float(retry_max_delay)
        raise ArgumentError, "retry_max_attempts must be positive" unless @retry_max_attempts.positive?
        unless @retry_base_delay.finite? && @retry_base_delay >= 0 && @retry_max_delay.finite? && @retry_max_delay >= 0
          raise ArgumentError, "API retry delays must be finite and nonnegative"
        end
      end

      def call(method, params = {})
        succeeded = false
        canonical = LL::RB.canonical_api_name(method)
        validate_method!(canonical)
        raise ArgumentError, "Telegram parameters must be a Hash" unless params.is_a?(Hash)
        normalized = normalize_telegram_value(params.each_with_object({}) { |(key, value), out| out[key.to_s] = value })
        validate_method_params!(canonical, normalized)

        uri = URI("#{@base_url}/bot#{@token}/#{canonical}")
        uploads = []
        form = normalized.transform_values { |value| encode_param(prepare_uploads(value, uploads)) }
        request = Net::HTTP::Post.new(uri)
        if uploads.empty?
          request.set_form_data(form)
        else
          boundary = "----ll-rb-#{SecureRandom.hex(16)}"
          request["Content-Type"] = "multipart/form-data; boundary=#{boundary}"
          request.body = multipart_body(form, uploads, boundary)
        end
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = uri.scheme == "https"
        http.open_timeout = @timeout
        http.read_timeout = @timeout
        attempt = 0
        transport_attempt = 0
        loop do
          @api_rate_limiter.wait
          begin
            response = http.request(request)
          rescue SocketError, SystemCallError, Net::OpenTimeout => e
            transport_attempt += 1
            if safe_connect_failure?(e) && transport_attempt < @retry_max_attempts
              @metrics&.increment("ll_rb_telegram_api_retries_total", reason: "connect_failure")
              delay = [@retry_base_delay * (2**(transport_attempt - 1)), @retry_max_delay].min
              sleep(delay) if delay.positive?
              next
            end
            raise
          end
          attempt += 1
          body = JSON.parse(response.body)
          unless response.is_a?(Net::HTTPSuccess) && body.is_a?(Hash) && body["ok"] == true
            params_body = body.is_a?(Hash) && body["parameters"].is_a?(Hash) ? body["parameters"] : {}
            error = telegram_error(body, params_body)
            if attempt < @retry_max_attempts && retry_after?(error.retry_after)
              @metrics&.increment("ll_rb_telegram_api_retries_total", reason: "retry_after")
              backoff = [@retry_base_delay * (2**(attempt - 1)), @retry_max_delay].min
              delay = [Float(error.retry_after), backoff].max
              sleep(delay) if delay.positive?
              next
            end
            raise error
          end
          succeeded = true
          return body["result"]
        end
      rescue JSON::ParserError => e
        raise Error, "invalid Telegram response: #{redact(e.message)}"
      rescue SocketError, SystemCallError, IOError, OpenSSL::SSL::SSLError, Net::OpenTimeout, Net::ReadTimeout => e
        raise Error, "Telegram #{canonical} transport failed: #{redact(e.message)}"
      ensure
        @metrics&.increment("ll_rb_telegram_api_requests_total", operation: "post", outcome: succeeded ? "success" : "error")
      end

      def call_get(method, params = {})
        succeeded = false
        canonical = LL::RB.canonical_api_name(method)
        validate_method!(canonical)
        raise ArgumentError, "Telegram parameters must be a Hash" unless params.is_a?(Hash)
        normalized = normalize_telegram_value(params.each_with_object({}) { |(key, value), out| out[key.to_s] = value })
        validate_method_params!(canonical, normalized)
        uri = URI("#{@base_url}/bot#{@token}/#{canonical}")
        uri.query = URI.encode_www_form(normalized.transform_values { |value| encode_param(value) }) unless normalized.empty?
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = uri.scheme == "https"
        http.open_timeout = @timeout
        http.read_timeout = @timeout
        @api_rate_limiter.wait
        response = http.get(uri.request_uri)
        body = JSON.parse(response.body)
        unless response.is_a?(Net::HTTPSuccess) && body.is_a?(Hash) && body["ok"] == true
          params_body = body.is_a?(Hash) && body["parameters"].is_a?(Hash) ? body["parameters"] : {}
          raise telegram_error(body, params_body)
        end
        succeeded = true
        body["result"]
      rescue JSON::ParserError => e
        raise Error, "invalid Telegram response: #{redact(e.message)}"
      rescue SocketError, SystemCallError, IOError, OpenSSL::SSL::SSLError, Net::OpenTimeout, Net::ReadTimeout => e
        raise Error, "Telegram #{canonical} transport failed: #{redact(e.message)}"
      ensure
        @metrics&.increment("ll_rb_telegram_api_requests_total", operation: "get", outcome: succeeded ? "success" : "error")
      end

      # call already serializes a native Hash as form data and validates it
      # against the loaded schema. These names make that contract explicit.
      def call_form(method, params = {}) = call(method, params)
      def call_checked(method, params = {})
        raise Error, "schema-checked calls require a Telegram API schema" unless @schema

        call(method, params)
      end

      def call_get_checked(method, params = {})
        raise Error, "schema-checked calls require a Telegram API schema" unless @schema

        call_get(method, params)
      end

      def retry_after?(value)
        parsed = Float(value)
        parsed.finite? && parsed >= 0
      rescue ArgumentError, TypeError
        false
      end

      # Only failures known to occur before an HTTP request can reach Telegram
      # are retried here. Read/write resets and TLS errors remain ambiguous and
      # are deliberately surfaced to avoid duplicating non-idempotent actions.
      def safe_connect_failure?(error)
        return true if error.is_a?(SocketError) || error.is_a?(Net::OpenTimeout)
        return false unless error.is_a?(SystemCallError)

        [Errno::ECONNREFUSED, Errno::ENETUNREACH, Errno::EHOSTUNREACH, Errno::ETIMEDOUT].any? do |klass|
          error.is_a?(klass)
        end
      end

      def updates(offset: nil, limit: 100, timeout: 25)
        params = {"limit" => limit, "timeout" => timeout}
        params["offset"] = offset unless offset.nil?
        call("getUpdates", params)
      end

      def method_missing(name, *args, **kwargs, &block)
        return super unless block.nil?
        canonical = LL::RB.canonical_api_name(name)
        return super unless respond_to_api?(canonical)
        call_shortcut(canonical, *args, **kwargs)
      end

      def call_shortcut(method, *args, **kwargs)
        canonical = LL::RB.canonical_api_name(method)
        raise ArgumentError, "unknown Telegram method #{method}" unless respond_to_api?(canonical)
        params = positional_params(canonical, args, excluded: kwargs.keys.map(&:to_s))
        kwargs.each { |key, value| params[key.to_s] = value }
        perform_shortcut(canonical, params)
      end

      def requires_parameter?(method, parameter)
        @schema && @schema.parameters(method).any? do |item|
          item.is_a?(Hash) && item["name"].to_s == parameter.to_s && item["required"] == true
        end
      end

      def accepts_parameter?(method, parameter)
        @schema && @schema.parameters(method).any? do |item|
          item.is_a?(Hash) && item["name"].to_s == parameter.to_s
        end
      end

      def respond_to_missing?(name, _include_private = false)
        respond_to_api?(LL::RB.canonical_api_name(name)) || super
      end

      private

      def telegram_error(body, params_body)
        description = body.is_a?(Hash) ? (body["description"] || "Telegram API error") : "Invalid Telegram response"
        Error.new(redact(description.to_s), retry_after: params_body["retry_after"],
                  error_code: body.is_a?(Hash) ? body["error_code"] : nil,
                  migrate_to_chat_id: params_body["migrate_to_chat_id"], parameters: params_body.dup)
      end

      def redact(message) = message.to_s.gsub(@token, "[REDACTED]")

      def normalize_telegram_value(value)
        case value
        when Array
          value.map { |child| normalize_telegram_value(child) }
        when Hash
          object = value.each_with_object({}) do |(key, child), out|
            out[key.to_s] = normalize_telegram_value(child)
          end
          legacy_type = object["@type"] == "KeyboardButtonRequestUser"
          legacy_json_type = object["type"] == "KeyboardButtonRequestUser"
          object["@type"] = "KeyboardButtonRequestUsers" if legacy_type
          object["type"] = "KeyboardButtonRequestUsers" if legacy_json_type
          is_button = object["@type"] == "KeyboardButton" ||
                      (object.key?("text") && (object.keys & %w[
                        request_user request_users request_chat request_contact
                        request_location request_poll web_app
                      ]).any?)
          if is_button && object.key?("request_user")
            raise ArgumentError, "KeyboardButton specifies both request_user and request_users" if object.key?("request_users")

            object["request_users"] = object.delete("request_user")
          end
          object
        else
          value
        end
      end

      def respond_to_api?(name)
        return false unless name.match?(/\A[A-Za-z][A-Za-z0-9]*\z/)
        @schema.nil? || @schema.empty? || @schema.method?(name) || name == "getUpdates"
      end

      def validate_method!(method)
        unless method.match?(/\A[A-Za-z][A-Za-z0-9]*\z/)
          raise Error, "invalid Telegram method name #{method.inspect}"
        end
        if @schema && !@schema.empty? && !@schema.method?(method)
          raise Error, "method #{method} is not present in fetched Telegram schema"
        end
      end

      def encode_param(value)
        case value
        when Hash, Array then JSON.generate(value)
        when true then "true"
        when false then "false"
        when nil then ""
        else value.to_s
        end
      end

      def prepare_uploads(value, uploads)
        case value
        when Hash
          value.each_with_object({}) { |(key, child), out| out[key] = prepare_uploads(child, uploads) }
        when Array
          value.map { |child| prepare_uploads(child, uploads) }
        when String
          return value if value.start_with?("attach://", "file_id:")
          explicit = value.match(/\Afile\((.*)\)\z/m)
          candidate = explicit ? explicit[1].strip.sub(/\A"(.*)"\z/m, '\\1') : value
          raise Error, "local upload path contains NUL" if candidate.include?("\0")
          candidate = candidate[1...-1] if explicit && candidate.start_with?("'") && candidate.end_with?("'")
          uri = URI.parse(candidate) rescue nil
          return candidate if uri && %w[http https].include?(uri.scheme)
          local_candidate = explicit || candidate.start_with?("./", "../", "/") || candidate.include?(File::SEPARATOR) ||
                            (@file_root && File.file?(File.join(@file_root, candidate)))
          if local_candidate
            path = safe_upload_path(candidate)
            name = "upload#{uploads.length}"
            uploads << {name: name, path: path}
            return "attach://#{name}"
          end
          value
        else
          value
        end
      end

      def safe_upload_path(value)
        raise Error, "local upload requires a configured file_root" unless @file_root
        raise Error, "local upload path is empty or contains NUL" if value.empty? || value.include?("\0")
        raise Error, "absolute local upload paths are not allowed" if Pathname.new(value).absolute?
        parts = Pathname.new(value).each_filename.to_a
        raise Error, "local upload path traversal is not allowed" if parts.include?("..")
        root = File.realpath(@file_root)
        candidate = File.realpath(File.join(root, value))
        raise Error, "local upload path escapes file_root" unless candidate.start_with?(root + File::SEPARATOR)
        stat = File.lstat(candidate)
        raise Error, "local upload must be a readable regular file" unless stat.file? && File.readable?(candidate)
        raise Error, "local upload exceeds 16 MiB" if stat.size > 16 * 1024 * 1024
        candidate
      rescue Errno::ENOENT, Errno::EACCES => e
        raise Error, "local upload is not readable: #{e.message}"
      end

      def multipart_body(fields, uploads, boundary)
        body = +"".b
        fields.each do |name, value|
          safe_name = name.to_s.gsub(/[\"\r\n]/, "_")
          body << "--#{boundary}\r\nContent-Disposition: form-data; name=\"#{safe_name}\"\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n#{value}\r\n".b
        end
        uploads.each do |upload|
          filename = File.basename(upload[:path]).gsub(/[\"\r\n]/, "_")
          body << "--#{boundary}\r\nContent-Disposition: form-data; name=\"#{upload[:name]}\"; filename=\"#{filename}\"\r\nContent-Type: application/octet-stream\r\n\r\n".b
          body << File.binread(upload[:path])
          body << "\r\n"
        end
        body << "--#{boundary}--\r\n".b
        body
      end

      def positional_params(method, args, excluded: [])
        return {} if args.empty?
        if args.length == 1 && args.first.is_a?(Hash)
          return args.first.each_with_object({}) { |(key, value), out| out[key.to_s] = value }
        end
        case method
        when "sendMessage"
          params = {"text" => args[0]}
          extras = args.drop(1)
          keyboards, extras = extras.partition { |item| item.is_a?(Array) || item.is_a?(Hash) }
          raise ArgumentError, "send_message accepts at most one keyboard or reply-markup object" if keyboards.length > 1
          unless keyboards.empty?
            keyboard = keyboards.first
            markup_keys = %w[inline_keyboard keyboard remove_keyboard force_reply selective resize_keyboard one_time_keyboard input_field_placeholder]
            markup = if keyboard.is_a?(Hash) && (keyboard.keys.map(&:to_s) & markup_keys).any?
                       keyboard.transform_keys(&:to_s)
                     else
                       {"inline_keyboard" => [normalize_keyboard_row(keyboard)]}
                     end
            params["reply_markup"] = markup
          end
          apply_modifiers(params, extras)
          params
        when "sendLocation"
          raise ArgumentError, "send_location requires latitude and longitude" unless args.length == 2
          {"latitude" => args[0], "longitude" => args[1]}
        when "sendPhoto", "sendDocument", "sendAudio", "sendVideo", "sendAnimation", "sendVoice"
          raise ArgumentError, "#{LL::RB.ruby_api_name(method)} accepts media and optional caption" unless (1..2).cover?(args.length)
          media_key = {"sendPhoto" => "photo", "sendDocument" => "document", "sendAudio" => "audio", "sendVideo" => "video", "sendAnimation" => "animation", "sendVoice" => "voice"}.fetch(method)
          media, caption = args
          if args.length == 2 && !media_reference?(media) && media_reference?(caption)
            media, caption = caption, media
          end
          params = {media_key => media}
          params["caption"] = caption if args.length == 2
          params
        when "answerCallbackQuery"
          raise ArgumentError, "answer_callback_query accepts text and optional alert modifier" unless args.length.between?(0, 2)
          params = {}
          params["text"] = args[0] unless args.empty?
          args.drop(1).each do |modifier|
            raise ArgumentError, "unknown answerCallbackQuery modifier #{modifier.inspect}" unless modifier.to_s.downcase == "alert"
            params["show_alert"] = true
          end
          params
        when "answerInlineQuery"
          raise ArgumentError, "answer_inline_query requires results" unless args.length == 1 && args[0].is_a?(Array)
          {"results" => args[0]}
        when "sendPoll"
          poll_positional_params(args, excluded: excluded)
        when "sendMediaGroup"
          raise ArgumentError, "send_media_group requires one media array" unless args.length == 1 && args[0].is_a?(Array)
          {"media" => args[0]}
        when "editMessageText"
          if args.length == 2 && args[1].to_s !~ /\A-?[0-9]+\z/ && !args[1].to_s.start_with?("@")
            return {"text" => args[0], "inline_message_id" => args[1]}
          end
          raise ArgumentError, "edit_message_text requires text and a target or two message identifiers" unless args.length == 3
          first, second = args[1], args[2]
          chat, message = order_edit_ids(first, second)
          {"text" => args[0], "chat_id" => chat, "message_id" => message}
        else
          names = @schema ? @schema.parameters(method).filter_map { |item| item["name"] if item.is_a?(Hash) && !excluded.include?(item["name"].to_s) } : []
          raise ArgumentError, "#{LL::RB.ruby_api_name(method)} has no positional profile; pass a parameter Hash" if names.empty?
          raise ArgumentError, "#{LL::RB.ruby_api_name(method)} positional arguments exceed known schema parameters" if args.length > names.length
          names.first(args.length).zip(args).to_h
        end
      end

      def perform_shortcut(method, params)
        pin = params.delete("pin") || params.delete(:pin)
        result = call(method, params)
        if pin && method == "sendMessage" && result.is_a?(Hash) && result["message_id"]
          pin_params = {"chat_id" => params["chat_id"], "message_id" => result["message_id"]}
          pin_params["disable_notification"] = params["disable_notification"] if params.key?("disable_notification")
          call("pinChatMessage", pin_params)
        end
        result
      end

      def apply_modifiers(params, modifiers)
        assigned = {}
        modifiers.each do |modifier|
          parameter, value = case modifier.to_s.downcase
          when "html" then ["parse_mode", "HTML"]
          when "markdown" then ["parse_mode", "Markdown"]
          when "markdownv2", "markdown_v2" then ["parse_mode", "MarkdownV2"]
          when "mute", "silent", "quiet" then ["disable_notification", true]
          when "unmute", "notify" then ["disable_notification", false]
          when "protect" then ["protect_content", true]
          when "preview_off" then ["link_preview_options", {"is_disabled" => true}]
          when "pin" then ["pin", true]
          else raise ArgumentError, "unknown sendMessage modifier #{modifier.inspect}"
          end
          raise ArgumentError, "conflicting sendMessage modifiers for #{parameter}" if assigned.key?(parameter)
          assigned[parameter] = value
        end
        params.merge!(assigned)
      end

      def media_reference?(value)
        value.is_a?(String) && (value.match?(%r{\A(?:https?://|file\(|attach://|file_id:|/|\./|\.\./)}i) ||
          value.match?(/\A[^:\/]+\.[A-Za-z0-9]{1,8}\z/) || File.file?(value))
      end

      def normalize_poll_options(value)
        raise ArgumentError, "poll options must be an Array" unless value.is_a?(Array)
        value.map { |item| item.is_a?(Hash) ? item.transform_keys(&:to_s) : {"text" => item.to_s} }
      end

      def poll_positional_params(args, excluded: [])
        raise ArgumentError, "send_poll requires question and options" unless args.length >= 2
        params = {"question" => args[0], "options" => normalize_poll_options(args[1])}
        names = if @schema && !@schema.empty?
                  entry = @schema.parser_catalog.fetch("sendPoll")
                  required = entry.fetch("required").reject { |name| name == "chat_id" || excluded.include?(name) }
                  optional = @schema.parameters("sendPoll").filter_map do |item|
                    name = item.is_a?(Hash) ? item["name"] : item.to_s
                    name if name && name != "chat_id" && !excluded.include?(name)
                  end
                  (required + optional).uniq
                else
                  %w[question options question_parse_mode disable_notification]
                end
        args.drop(2).each do |value|
          if value.is_a?(Symbol)
            parameter, normalized = case value.to_s.downcase
                                    when "html" then ["question_parse_mode", "HTML"]
                                    when "markdown" then ["question_parse_mode", "Markdown"]
                                    when "markdownv2" then ["question_parse_mode", "MarkdownV2"]
                                    when "mute", "silent", "quiet" then ["disable_notification", true]
                                    when "unmute", "notify" then ["disable_notification", false]
                                    end
            raise ArgumentError, "unknown sendPoll modifier #{value.inspect}" unless parameter && names.include?(parameter)
            raise ArgumentError, "conflicting sendPoll modifiers for #{parameter}" if params.key?(parameter)
            params[parameter] = normalized
          else
            parameter = names.find { |name| !params.key?(name) }
            raise ArgumentError, "send_poll positional arguments exceed known schema parameters" unless parameter
            params[parameter] = value
          end
        end
        params
      end

      def normalize_keyboard_row(buttons)
        buttons.map do |button|
          case button
          when Hash
            if (button.key?("text") || button.key?(:text)) && (button.key?("callback_data") || button.key?(:callback_data))
              [button.each_with_object({}) { |(key, value), out| out[key.to_s] = value }]
            else
              button.map { |label, data| {"text" => label.to_s, "callback_data" => data.to_s} }
            end
          when Array
            raise ArgumentError, "inline keyboard pairs require label and callback data" unless button.length == 2
            {"text" => button[0].to_s, "callback_data" => button[1].to_s}
          when String
            label, data = button.split(":", 2)
            raise ArgumentError, "inline keyboard button must use Label:callback syntax" unless data && !label.empty? && !data.empty?
            {"text" => label, "callback_data" => data}
          else
            raise ArgumentError, "inline keyboard buttons must be hashes, pairs, or Label:callback strings"
          end
        end.flatten
      end

      def order_edit_ids(first, second)
        first_id = first.to_s
        second_id = second.to_s
        chat_identifier = ->(value) { value == "{chat_id}" || value.start_with?("-", "@") }
        return [first, second] if chat_identifier.call(first_id)
        return [second, first] if chat_identifier.call(second_id)
        return [first, second] unless first_id.match?(/\A[+-]?\d+\z/) && second_id.match?(/\A[+-]?\d+\z/)
        Integer(first_id, 10) >= Integer(second_id, 10) ? [first, second] : [second, first]
      end

      def validate_method_params!(method, params)
        validate_schema_parameters!(method, params)
        case method
        when "getUpdates"
          bounded_int!(params, "limit", 1, 100)
          minimum_int!(params, "timeout", 0)
        when "setWebhook"
          bounded_int!(params, "max_connections", 1, 100)
          if params["url"] && !params["url"].to_s.empty?
            uri = URI.parse(params["url"].to_s)
            raise Error, "Telegram setWebhook url must be a valid HTTPS URL" unless uri.scheme == "https" && !uri.host.to_s.empty?
          end
          if params["ip_address"] && !params["ip_address"].to_s.empty?
            begin
              IPAddr.new(params["ip_address"].to_s)
            rescue IPAddr::InvalidAddressError
              raise Error, "Telegram setWebhook ip_address must be a valid IP address"
            end
          end
          bounded_text!(params, "secret_token", 1, 256)
          if params.key?("secret_token") && !params["secret_token"].to_s.match?(/\A[A-Za-z0-9_-]*\z/)
            raise Error, "Telegram setWebhook secret_token contains an unsupported character"
          end
        when "sendMessage", "editMessageText"
          bounded_text!(params, "text", 1, 4096)
          validate_chat_or_inline!(params) if method == "editMessageText"
        when "sendPhoto", "sendAudio", "sendDocument", "sendVideo", "sendAnimation", "sendVoice", "editMessageCaption"
          bounded_text!(params, "caption", 0, 1024)
          validate_chat_or_inline!(params) if method == "editMessageCaption"
        when "answerCallbackQuery"
          bounded_text!(params, "text", 0, 200)
          minimum_int!(params, "cache_time", 0)
        when "sendMediaGroup"
          items = collection!(params, "media", 2, 10)
          validate_media_group!(items) if items
        when "answerInlineQuery"
          collection!(params, "results", 0, 50)
          bounded_text!(params, "next_offset", 0, 64)
        when "sendPoll"
          bounded_text!(params, "question", 1, 300)
          options = collection!(params, "options", 2, 10)
          bounded_text!(params, "explanation", 0, 200)
          bounded_int!(params, "open_period", 5, 600)
          validate_poll_options!(options) if options
        when "sendDice"
          allowed = %w[🎲 🎯 🏀 ⚽ 🎰 🏈]
          raise Error, "Telegram sendDice emoji is not supported" if params.key?("emoji") && !allowed.include?(params["emoji"].to_s)
        when "sendChatAction"
          allowed = %w[typing upload_photo record_video upload_video record_voice upload_voice upload_document choose_sticker find_location record_video_note upload_video_note]
          raise Error, "Telegram sendChatAction action is not supported" if params.key?("action") && !allowed.include?(params["action"].to_s)
        when "sendVideoNote"
          bounded_int!(params, "length", 1, 640)
        when "setMyName"
          bounded_text!(params, "name", 0, 64)
        when "setMyDescription"
          bounded_text!(params, "description", 0, 512)
        when "setMyShortDescription"
          bounded_text!(params, "short_description", 0, 120)
        when "setChatTitle"
          bounded_text!(params, "title", 1, 128)
        when "setChatDescription"
          bounded_text!(params, "description", 0, 255)
        when "sendLocation", "editMessageLiveLocation"
          bounded_float!(params, "latitude", -90, 90)
          bounded_float!(params, "longitude", -180, 180)
          bounded_float!(params, "horizontal_accuracy", 0, 1500)
          bounded_int!(params, "live_period", 60, 86_400)
        when "setMyCommands"
          commands = collection!(params, "commands", 1, 100)
          validate_commands!(commands) if commands
        when "answerPreCheckoutQuery", "answerShippingQuery"
          if params.key?("ok") && params["ok"].to_s.casecmp("false").zero? && params["error_message"].to_s.strip.empty?
            raise Error, "Telegram #{method} requires error_message when ok is false"
          end
        when "editMessageReplyMarkup"
          validate_chat_or_inline!(params)
        end
        validate_file_refs!(params)
        true
      rescue URI::InvalidURIError => e
        raise Error, "invalid Telegram URL parameter: #{e.message}"
      end

      def validate_schema_parameters!(method, params)
        return unless @schema && !@schema.empty?
        specifications = @schema.parameters(method).select { |item| item.is_a?(Hash) && item["name"] }
        return if specifications.empty?
        known = specifications.map { |item| item["name"].to_s }
        unknown = params.keys - known
        raise Error, "Telegram method #{method} has unknown parameter(s): #{unknown.join(', ')}" unless unknown.empty?
        specifications.each do |item|
          name = item["name"].to_s
          next unless item["required"] == true
          value = params[name]
          raise Error, "Telegram method #{method} requires parameter #{name}" if value.nil? || value.to_s.empty?
        end
        specifications.each do |item|
          name = item["name"].to_s
          next unless params.key?(name) && !params[name].nil?

          declared_types = item["types"] || item["type"]
          types = declared_types.is_a?(Array) ? declared_types : [declared_types]
          types = types.compact.map { |type| type.to_s.downcase }.reject(&:empty?)
          next if types.empty? || types.include?("any") || types.any? { |type| schema_value_matches_type?(params[name], type) }

          raise Error, "Telegram method #{method} parameter #{name} must match schema type #{types.join('|')}"
        end
        specifications.each do |item|
          name = item["name"].to_s
          next unless params.key?(name) && !params[name].nil?

          minimum = item["minimum"] || item["min"]
          maximum = item["maximum"] || item["max"]
          next if minimum.nil? && maximum.nil?

          value = Float(params[name]) rescue nil
          raise Error, "Telegram method #{method} parameter #{name} must be numeric for schema bounds" unless value&.finite?
          if minimum
            bound = Float(minimum) rescue nil
            raise Error, "Telegram schema has invalid minimum for #{name}" unless bound&.finite?
            raise Error, "Telegram method #{method} parameter #{name} is below schema minimum #{minimum}" if value < bound
          end
          if maximum
            bound = Float(maximum) rescue nil
            raise Error, "Telegram schema has invalid maximum for #{name}" unless bound&.finite?
            raise Error, "Telegram method #{method} parameter #{name} exceeds schema maximum #{maximum}" if value > bound
          end
        end
      end

      def schema_value_matches_type?(value, type)
        type = type.to_s.downcase.strip
        return type.split("|").any? { |part| schema_value_matches_type?(value, part) } if type.include?("|")
        return schema_value_matches_type?(value, "array") if type.start_with?("array of ")
        return schema_value_matches_type?(value, "object") if type.start_with?("object of ") || type.end_with?(" object")
        parsed = value
        if value.is_a?(String) && %w[array object].include?(type)
          begin
            parsed = JSON.parse(value)
          rescue JSON::ParserError
            return false
          end
        end
        case type
        when "string"
          value.is_a?(String)
        when "integer"
          value.is_a?(Integer) || (value.is_a?(String) && value.match?(/\A[+-]?[0-9]+\z/))
        when "number", "float", "double"
          number = Float(value) rescue nil
          number && number.finite?
        when "boolean", "bool"
          value == true || value == false || %w[true false].include?(value.to_s.downcase)
        when "array"
          parsed.is_a?(Array)
        when "object"
          parsed.is_a?(Hash)
        else
          true
        end
      end

      def bounded_text!(params, key, min, max)
        return unless params.key?(key)
        value = params[key].to_s
        length = value.each_char.count
        raise Error, "Telegram parameter #{key} must contain #{min}..#{max} characters" if length < min || length > max
      end

      def bounded_int!(params, key, min, max)
        return unless params.key?(key)
        value = params[key]
        number = if value.is_a?(Integer)
                   value
                 elsif value.to_s.match?(/\A[+-]?[0-9]+\z/)
                   Integer(value, 10)
                 end
        raise Error, "Telegram parameter #{key} must be an integer in #{min}..#{max}" unless number && number.between?(min, max)
      end

      def minimum_int!(params, key, min)
        return unless params.key?(key)
        value = params[key]
        number = if value.is_a?(Integer)
                   value
                 elsif value.to_s.match?(/\A[+-]?[0-9]+\z/)
                   Integer(value, 10)
                 end
        raise Error, "Telegram parameter #{key} must be an integer >= #{min}" unless number && number >= min
      end

      def bounded_float!(params, key, min, max)
        return unless params.key?(key)
        number = Float(params[key]) rescue nil
        raise Error, "Telegram parameter #{key} must be a finite number in #{min}..#{max}" unless number && number.finite? && number.between?(min, max)
      end

      def collection!(params, key, min, max)
        return nil unless params.key?(key)
        value = params[key]
        if value.is_a?(String) && value.lstrip.start_with?("[")
          value = JSON.parse(value)
        end
        return nil unless value.is_a?(Array)
        raise Error, "Telegram parameter #{key} must contain #{min}..#{max} items" unless value.length.between?(min, max)
        value
      rescue JSON::ParserError => e
        raise Error, "Telegram parameter #{key} must be a JSON array: #{e.message}"
      end

      def validate_chat_or_inline!(params)
        chat = params.key?("chat_id") && !params["chat_id"].to_s.empty?
        message = params.key?("message_id") && !params["message_id"].to_s.empty?
        inline = params.key?("inline_message_id") && !params["inline_message_id"].to_s.empty?
        raise Error, "inline_message_id and chat_id/message_id are mutually exclusive" if inline && (chat || message)
        raise Error, "Telegram method requires inline_message_id or chat_id with message_id" unless inline || (chat && message)
      end

      def validate_media_group!(items)
        return if items.empty?
        types = items.map { |item| item.is_a?(Hash) ? (item["type"] || item[:type]).to_s : "" }
        raise Error, "Telegram media group item type is required" if types.any?(&:empty?)
        first = types.first
        if %w[audio document].include?(first)
          raise Error, "Telegram #{first} media groups must be homogeneous" unless types.all? { |type| type == first }
        else
          raise Error, "Telegram media groups may contain only photo/video combinations" unless types.all? { |type| %w[photo video].include?(type) }
        end
      end

      def validate_poll_options!(options)
        options.each do |option|
          text = option.is_a?(Hash) ? (option["text"] || option[:text]) : option
          raise Error, "Telegram poll option text must be a string" unless text.is_a?(String)
          bounded_text!({"option" => text}, "option", 1, 100)
        end
      end

      def validate_commands!(commands)
        commands.each do |item|
          next unless item.is_a?(Hash)
          command = item["command"] || item[:command]
          description = item["description"] || item[:description]
          if command
            length = command.to_s.each_char.count
            raise Error, "Telegram command must contain 1..32 characters" unless length.between?(1, 32)
          end
          if description
            length = description.to_s.each_char.count
            raise Error, "Telegram command description must contain 1..256 characters" unless length.between?(1, 256)
          end
        end
      end

      def validate_file_refs!(object)
        walk_values(object) do |value|
          next unless value.is_a?(String) && value.start_with?("file(")
          raise Error, "invalid file reference" unless value.end_with?(")")
          inner = value[5...-1].to_s.strip
          inner = inner[1...-1] if inner.length >= 2 && inner.start_with?('"') && inner.end_with?('"')
          raise Error, "file reference is empty or contains NUL" if inner.empty? || inner.include?("\0")
          next if inner.start_with?("attach://", "file_id:")
          uri = URI.parse(inner) rescue nil
          next if uri && %w[http https].include?(uri.scheme)
          if Pathname.new(inner).absolute?
            raise Error, "local file #{inner.inspect} is not readable" unless File.file?(inner) && File.readable?(inner)
          end
        end
      end

      def walk_values(value, &block)
        case value
        when Hash then value.each_value { |child| walk_values(child, &block) }
        when Array then value.each { |child| walk_values(child, &block) }
        else block.call(value)
        end
      end
    end

    class Context
      attr_reader :update, :bot

      def initialize(update, bot)
        @update = update
        @bot = bot
        @event_key = EVENT_KEYS.find { |key| update.is_a?(Hash) && update.key?(key) }
        @event = @event_key ? update[@event_key] : {}
      end

      def event_key = @event_key

      def text
        if message = message_object
          return (message["text"] || message["caption"]).to_s
        end
        return @event["data"].to_s if @event.is_a?(Hash) && @event.key?("data")
        return @event["query"].to_s if @event.is_a?(Hash) && @event.key?("query")
        return @event["invoice_payload"].to_s if @event.is_a?(Hash) && @event.key?("invoice_payload")
        ""
      end

      def payload
        return @event["data"].to_s if @event_key == "callback_query" && @event.is_a?(Hash) && @event.key?("data")
        return @event["query"].to_s if @event_key == "inline_query" && @event.is_a?(Hash) && @event.key?("query")
        return @event["invoice_payload"].to_s if @event_key == "pre_checkout_query" && @event.is_a?(Hash) && @event.key?("invoice_payload")
        return text unless text.empty?
        return @event["data"].to_s if @event.is_a?(Hash) && @event.key?("data")
        return @event["query"].to_s if @event.is_a?(Hash) && @event.key?("query")
        return @event["invoice_payload"].to_s if @event.is_a?(Hash) && @event.key?("invoice_payload")
        @event.is_a?(Hash) ? (@event["id"] || "").to_s : ""
      end

      def command
      end

      def command
        match = text.match(%r{\A/([^\s@]+)(?:@[^\s]+)?})
        match && match[1]
      end

      def chat_id
        message = message_object
        chat = message.is_a?(Hash) ? message["chat"] : nil
        chat ||= @event["chat"] if @event.is_a?(Hash)
        value = chat.is_a?(Hash) ? chat["id"] : nil
        value ||= @event["chat_id"] if @event.is_a?(Hash)
        value
      end

      def user_id
        user = @event.is_a?(Hash) ? (@event["from"] || @event["user"]) : nil
        value = user.is_a?(Hash) ? user["id"] : nil
        value ||= @event["user_id"] if @event.is_a?(Hash)
        value
      end

      def message_id
        message = message_object
        value = message.is_a?(Hash) ? message["message_id"] : nil
        value ||= @event["message_id"] if @event.is_a?(Hash)
        value
      end

      def callback_query_id = event_id_for("callback_query")
      def inline_query_id = event_id_for("inline_query")
      def shipping_query_id = event_id_for("shipping_query")
      def pre_checkout_query_id = event_id_for("pre_checkout_query")
      def update_id = @update.is_a?(Hash) ? @update["update_id"] : nil
      def event_id = @event.is_a?(Hash) ? @event["id"] : nil
      def data = @event.is_a?(Hash) ? @event["data"] : nil
      def query = @event.is_a?(Hash) ? @event["query"] : nil
      def invoice_payload = @event.is_a?(Hash) ? @event["invoice_payload"] : nil

      def field(name)
        key = name.to_s
        if key.match?(/\A[A-Za-z_][A-Za-z0-9_]*(?:\.(?:[A-Za-z_][A-Za-z0-9_]*|[0-9]+))+\z/)
          value = key.split(".").reduce(@update) do |node, part|
            case node
            when Hash
              if node.key?(part)
                node[part]
              elsif node.key?(part.to_sym)
                node[part.to_sym]
              end
            when Array
              index = Integer(part, 10) rescue nil
              index && node[index]
            end
          end
          raise ArgumentError, "context field #{key.inspect} is unavailable" if value.nil?
          return value
        end
        raise ArgumentError, "unsupported context field #{key.inspect}" unless CONTEXT_FIELDS.include?(key) || key == "#{@event_key}_id"
        value = public_send(key) if CONTEXT_FIELDS.include?(key)
        value ||= event_id if key == "#{@event_key}_id"
        raise ArgumentError, "context field #{key.inspect} is unavailable" if value.nil?
        value
      end

      def expand(template)
        template.to_s.gsub(/\{([A-Za-z_][A-Za-z0-9_]*(?:\.(?:[A-Za-z_][A-Za-z0-9_]*|[0-9]+))*)\}/) { field(Regexp.last_match(1)).to_s }
      end

      def reply(message, **params)
        @bot.api.call("sendMessage", {"chat_id" => chat_id, "text" => message}.merge(params.transform_keys(&:to_s)))
      end

      def reply_to_message(message, **params)
        raise Error, "reply_to_message requires a message_id" if message_id.nil?
        reply(message, **params.merge("reply_parameters" => {"message_id" => message_id}))
      end

      def forward(chat_id: self.chat_id)
        raise Error, "forward requires chat_id and message_id" if self.chat_id.nil? || message_id.nil?
        @bot.api.call("forwardMessage", {"from_chat_id" => self.chat_id, "chat_id" => chat_id, "message_id" => message_id})
      end

      def copy(chat_id: self.chat_id)
        raise Error, "copy requires chat_id and message_id" if self.chat_id.nil? || message_id.nil?
        @bot.api.call("copyMessage", {"from_chat_id" => self.chat_id, "chat_id" => chat_id, "message_id" => message_id})
      end

      def keyboard(message, buttons, *more)
        entries = [buttons, *more].flat_map { |item| item.is_a?(Hash) ? item.to_a : [item] }
        row = entries.map do |label, data|
          {"text" => label.to_s, "callback_data" => data.to_s}
        end
        @bot.api.call("sendMessage", {"chat_id" => chat_id, "text" => message,
          "reply_markup" => {"inline_keyboard" => [row]}})
      end

      def method_missing(name, *args, **kwargs, &block)
        return super unless block.nil?
        canonical = LL::RB.canonical_api_name(name)
        return super unless @bot.api.respond_to?(canonical)
        kwargs = kwargs.dup
        kwargs[:callback_query_id] ||= callback_query_id if canonical == "answerCallbackQuery" && callback_query_id
        kwargs[:inline_query_id] ||= inline_query_id if canonical == "answerInlineQuery" && inline_query_id
        edit_target_supplied = %w[editMessageText editMessageCaption editMessageReplyMarkup editMessageLiveLocation].include?(canonical) && args.length > 1
        kwargs[:chat_id] ||= chat_id if chat_id && !edit_target_supplied && @bot.api.accepts_parameter?(canonical, "chat_id")
        @bot.api.call_shortcut(canonical, *args, **kwargs)
      end

      def respond_to_missing?(name, include_private = false)
        @bot.api.respond_to?(LL::RB.canonical_api_name(name)) || super
      end

      private

      def message_object
        return nil unless @event.is_a?(Hash)
        return @event if %w[message edited_message channel_post edited_channel_post business_message edited_business_message].include?(@event_key)
        @event["message"] if %w[callback_query chosen_inline_result].include?(@event_key)
      end

      def event_id_for(expected)
        @event.is_a?(Hash) && @event_key == expected ? @event["id"] : nil
      end
    end

    class DurableQueue
      def initialize(capacity:, spool_path:, dlq_path:, max_attempts: 8, base_delay: 1.0)
        raise ArgumentError, "queue capacity must be positive" unless capacity.to_i.positive?
        raise ArgumentError, "max_attempts must be positive" unless max_attempts.to_i.positive?
        @capacity = capacity.to_i
        @spool = spool_path
        @dlq = dlq_path
        @max_attempts = max_attempts.to_i
        @base_delay = Float(base_delay)
        raise ArgumentError, "base_delay must be a finite nonnegative number" unless @base_delay.finite? && @base_delay >= 0
        @mutex = Mutex.new
        @condition = ConditionVariable.new
        @items = []
        @inflight = {}
        @closed = false
        replay
      end

      def size = @mutex.synchronize { @items.length + @inflight.length }

      def stats
        @mutex.synchronize do
          durable = !@spool.nil? && !@spool.to_s.empty?
          spool_bytes = if durable && File.file?(@spool)
                          begin
                            File.size(@spool)
                          rescue SystemCallError
                            0
                          end
                        else
                          0
                        end
          {pending: @items.length, inflight: @inflight.length,
           spool_bytes: spool_bytes, durable: durable}
        end
      end

      def push(update)
        raise Error, "update must be a Hash" unless update.is_a?(Hash)
        @mutex.synchronize do
          update_id = update["update_id"]
          if update_id
            existing = (@items + @inflight.values).find { |item| item.dig("update", "update_id") == update_id }
            return existing if existing
          end
          raise Error, "queue is full" if @items.length + @inflight.length >= @capacity
          record = {"id" => update["update_id"] || SecureRandom.uuid, "attempts" => 0, "update" => update}
          append_record(@spool, record)
          @items << record
          @condition.signal
          record
        end
      end

      def pop
        @mutex.synchronize do
          loop do
            @condition.wait(@mutex) while @items.empty? && !@closed
            return nil if @closed || @items.empty?
            index = @items.each_index.min_by { |i| @items[i].fetch("available_at", 0).to_f }
            wait = @items[index].fetch("available_at", 0).to_f - Time.now.to_f
            if wait.positive? && !@closed
              @condition.wait(@mutex, wait)
              next
            end
            record = @items.delete_at(index)
            @inflight[record["id"]] = record
            return record
          end
        end
      end

      def ack(record)
        @mutex.synchronize do
          prior = @inflight.delete(record["id"])
          return false unless prior
          begin
            rewrite_spool
          rescue StandardError
            @inflight[record["id"]] = prior
            raise
          end
          @condition.broadcast
          true
        end
      end

      def fail(record, error)
        @mutex.synchronize do
          current = @inflight[record["id"]]
          return false unless current
          previous = current.dup
          current["attempts"] = current.fetch("attempts", 0).to_i + 1
          if current["attempts"] >= @max_attempts
            append_record(@dlq, current.merge("error" => error.to_s, "failed_at" => Time.now.utc.iso8601))
            @inflight.delete(current["id"])
            begin
              rewrite_spool
            rescue StandardError
              @inflight[current["id"]] = previous
              raise
            end
          else
            @inflight.delete(current["id"])
            delay = @base_delay * (2**[current["attempts"] - 1, 6].min)
            current["available_at"] = Time.now.to_f + delay
            @items << current
            begin
              rewrite_spool
            rescue StandardError
              @items.delete(current)
              @inflight[current["id"]] = previous
              raise
            end
            @condition.signal
          end
        end
        true
      end

      def close
        @mutex.synchronize do
          @closed = true
          @condition.broadcast
        end
      end

      def dead_letters
        return [] if @dlq.nil? || @dlq.to_s.empty? || !File.file?(@dlq)
        records = PStore.new(@dlq).transaction(true) { |store| store.fetch(:records, []) }
        raise Error, "invalid dead-letter store" unless records.is_a?(Array)
        records.map(&:dup)
      rescue PStore::Error, TypeError, ArgumentError => e
        raise Error, "invalid dead-letter store: #{e.message}"
      end

      def will_dead_letter?(record)
        record.fetch("attempts", 0).to_i + 1 >= @max_attempts
      end

      def replay_dead_letters(ids: nil)
        selected = Array(ids).map(&:to_s)
        replayed = 0
        dead_letters.each do |record|
          next if selected.any? && !selected.include?(record["id"].to_s)
          push(record.fetch("update"))
          replayed += 1
        end
        replayed
      end

      private

      def append_record(path, record)
        return if path.nil? || path.to_s.empty?
        directory = File.dirname(path)
        FileUtils.mkdir_p(directory, mode: 0o700) unless directory == "."
        File.chmod(0o600, path) if File.exist?(path)
        PStore.new(path).transaction do |store|
          store[:records] ||= []
          store[:records] << record
        end
        File.chmod(0o600, path)
      end

      def replay
        return if @spool.nil? || !File.file?(@spool)
        ids = {}
        records = PStore.new(@spool).transaction(true) { |store| store.fetch(:records, []) }
        raise Error, "invalid durable queue store" unless records.is_a?(Array)
        records.each_with_index do |record, index|
          unless record.is_a?(Hash) && record["update"].is_a?(Hash)
            raise Error, "invalid durable queue record #{index + 1}"
          end
          record["id"] ||= record["update"]["update_id"] || SecureRandom.uuid
          record["attempts"] = record.fetch("attempts", 0).to_i
          if record.key?("available_at") && !record["available_at"].to_s.match?(/\A\d+(?:\.\d+)?\z/)
            raise Error, "invalid retry deadline in durable queue record #{index + 1}"
          end
          update_id = record.dig("update", "update_id")
          next if update_id && ids[update_id]
          ids[update_id] = true if update_id
          @items << record
        end
        raise Error, "durable queue contains #{@items.length} updates, above configured capacity #{@capacity}" if @items.length > @capacity
      rescue PStore::Error, TypeError, ArgumentError => e
        raise Error, "invalid durable queue store: #{e.message}"
      end

      def rewrite_spool
        return if @spool.nil? || @spool.to_s.empty?
        directory = File.dirname(@spool)
        FileUtils.mkdir_p(directory, mode: 0o700) unless directory == "."
        records = @items + @inflight.values
        File.chmod(0o600, @spool) if File.exist?(@spool)
        PStore.new(@spool).transaction do |store|
          store[:records] = records
        end
        File.chmod(0o600, @spool)
      end
    end

    # A shared PStore queue for processes on storage with reliable advisory locks.
    # Claims expire and are redelivered at least once after a worker failure.
    class SharedDurableQueue
      def initialize(path:, capacity: 1024, max_attempts: 8, base_delay: 1.0,
                     claim_timeout: 30.0, poll_interval: 0.05, clock: -> { Time.now.to_f })
        @path = path.to_s
        raise ArgumentError, "shared queue path is required" if @path.empty?
        raise ArgumentError, "queue capacity must be positive" unless capacity.to_i.positive?
        raise ArgumentError, "max_attempts must be positive" unless max_attempts.to_i.positive?
        @capacity, @max_attempts = capacity.to_i, max_attempts.to_i
        @base_delay, @claim_timeout, @poll_interval = Float(base_delay), Float(claim_timeout), Float(poll_interval)
        raise ArgumentError, "base_delay must be finite and nonnegative" unless @base_delay.finite? && @base_delay >= 0
        unless @claim_timeout.finite? && @poll_interval.finite? && @claim_timeout.positive? && @poll_interval.positive?
          raise ArgumentError, "claim_timeout and poll_interval must be positive and finite"
        end
        raise ArgumentError, "clock must respond to call" unless clock.respond_to?(:call)
        @clock = clock
        @mutex = Mutex.new
        @condition = ConditionVariable.new
        @closed = false
        directory = File.dirname(@path)
        FileUtils.mkdir_p(directory, mode: 0o700) unless directory == "."
        File.chmod(0o600, @path) if File.exist?(@path)
        transaction do |store|
          settings = {"capacity" => @capacity, "max_attempts" => @max_attempts,
                      "base_delay" => @base_delay, "claim_timeout" => @claim_timeout}
          raise Error, "shared queue client settings do not match" if store[:settings] && store[:settings] != settings
          store[:settings] ||= settings
          store[:items] ||= []
          store[:inflight] ||= {}
          store[:dead_letters] ||= []
          validate_store!(store)
        end
        File.chmod(0o600, @path)
      end

      def size
        transaction do |store|
          recover_expired!(store)
          store[:items].length + store[:inflight].length
        end
      end

      def stats
        snapshot = transaction do |store|
          recover_expired!(store)
          {pending: store[:items].length, inflight: store[:inflight].length}
        end
        spool_bytes = begin
          File.size(@path)
        rescue SystemCallError
          0
        end
        snapshot.merge(spool_bytes: spool_bytes, durable: true)
      end

      def push(update)
        raise Error, "update must be a Hash" unless update.is_a?(Hash)
        result = transaction do |store|
          recover_expired!(store)
          update_id = update["update_id"]
          prior = (store[:items] + store[:inflight].values.map { |claim| claim.fetch("record") }).find do |item|
            update_id && item.dig("update", "update_id") == update_id
          end
          next prior if prior
          raise Error, "queue is full" if store[:items].length + store[:inflight].length >= @capacity
          record = {"id" => update_id || SecureRandom.uuid, "attempts" => 0, "update" => update}
          store[:items] << record
          record
        end
        @mutex.synchronize { @condition.signal }
        result
      end

      def pop
        loop do
          return nil if @mutex.synchronize { @closed }
          claimed = transaction do |store|
            recover_expired!(store)
            now = @clock.call.to_f
            index = store[:items].each_index.select { |i| store[:items][i].fetch("available_at", 0).to_f <= now }
                         .min_by { |i| store[:items][i].fetch("available_at", 0).to_f }
            if index
              record = store[:items].delete_at(index)
              token = SecureRandom.hex(16)
              store[:inflight][record.fetch("id")] = {"record" => record, "token" => token, "expires_at" => now + @claim_timeout}
              record.merge("_claim_token" => token)
            end
          end
          return claimed if claimed
          @mutex.synchronize do
            return nil if @closed
            @condition.wait(@mutex, @poll_interval)
          end
        end
      end

      def ack(record)
        transaction do |store|
          claim = matching_claim(store, record)
          next false unless claim
          store[:inflight].delete(record["id"])
          true
        end
      end

      def fail(record, error)
        transaction do |store|
          claim = matching_claim(store, record)
          next false unless claim
          store[:inflight].delete(record["id"])
          retry_or_dead_letter(store, claim.fetch("record"), error.to_s)
          true
        end
      end

      def close
        @mutex.synchronize do
          @closed = true
          @condition.broadcast
        end
      end

      def dead_letters
        transaction { |store| store[:dead_letters].map(&:dup) }
      end

      def will_dead_letter?(record)
        record.fetch("attempts", 0).to_i + 1 >= @max_attempts
      end

      def replay_dead_letters(ids: nil)
        selected = Array(ids).map(&:to_s)
        records = dead_letters.select { |record| selected.empty? || selected.include?(record["id"].to_s) }
        records.count { |record| push(record.fetch("update")) }
      end

      private

      def transaction
        PStore.new(@path).transaction do |store|
          result = yield store
          File.chmod(0o600, @path) if File.exist?(@path)
          result
        end
      rescue PStore::Error, TypeError => e
        raise Error, "shared queue store failure: #{e.message}"
      end

      def validate_store!(store)
        unless store[:items].is_a?(Array) && store[:inflight].is_a?(Hash) && store[:dead_letters].is_a?(Array)
          raise Error, "invalid shared queue store"
        end
        raise Error, "shared queue exceeds configured capacity" if store[:items].length + store[:inflight].length > @capacity
      end

      def matching_claim(store, record)
        return nil unless record.is_a?(Hash)
        claim = store[:inflight][record["id"]]
        claim if claim && claim["token"] == record["_claim_token"]
      end

      def retry_or_dead_letter(store, record, error)
        record = record.dup
        record["attempts"] = record.fetch("attempts", 0).to_i + 1
        if record["attempts"] >= @max_attempts
          store[:dead_letters] << record.merge("error" => error, "failed_at" => Time.at(@clock.call.to_f).utc.iso8601)
        else
          record["available_at"] = @clock.call.to_f + @base_delay * (2**[record["attempts"] - 1, 6].min)
          store[:items] << record
        end
      end

      def recover_expired!(store)
        now = @clock.call.to_f
        store[:inflight].to_a.each do |id, claim|
          next if claim.fetch("expires_at").to_f > now
          store[:inflight].delete(id)
          retry_or_dead_letter(store, claim.fetch("record"), "shared queue claim expired")
        end
      end
    end

    # Persisted exact-ID admission window. At capacity, fail closed rather than
    # evicting IDs that are still protected from redelivery.
    class WebhookUpdateLedger
      WINDOW_SECONDS = 600
      MAX_ENTRIES = 100_000

      def initialize(path)
        @path = path
        @mutex = Mutex.new
        @entries = load_entries
      end

      def admit(id)
        @mutex.synchronize do
          with_process_lock do
            @entries = load_entries if persisted?
            prune_expired
            return :duplicate if @entries.key?(id.to_s)
            raise Error, "webhook deduplication ledger is full" if @entries.length >= MAX_ENTRIES
            yield
            @entries[id.to_s] = Time.now.to_f
            begin
              persist
            rescue StandardError
              # Admission is not committed until the durable replace succeeds.
              # The callback (queue admission) may already have committed, so
              # its update-ID idempotency is what makes a retry safe here.
              @entries.delete(id.to_s)
              raise
            end
            :accepted
          end
        end
      end

      private

      def load_entries
        return {} if @path.to_s.empty? || !File.file?(@path)
        data = PStore.new(@path).transaction(true) { |store| store[:entries] }
        unless data.is_a?(Hash)
          raise Error, "invalid webhook deduplication ledger"
        end
        data.each_with_object({}) do |(id, timestamp), entries|
          unless id.match?(/\A[1-9][0-9]*\z/) && timestamp.is_a?(Numeric) && timestamp.finite? && timestamp >= 0
            raise Error, "invalid webhook deduplication ledger entry"
          end
          entries[id] = timestamp.to_f
        end
      rescue PStore::Error, TypeError, ArgumentError => e
        raise Error, "invalid webhook deduplication ledger: #{e.message}"
      end

      def prune_expired
        cutoff = Time.now.to_f - WINDOW_SECONDS
        @entries.delete_if { |_id, at| at < cutoff }
      end

      def persisted?
        !@path.to_s.empty?
      end

      # Reload within the stable sidecar lock so processes never make decisions
      # from initialization-time snapshots of the PStore ledger.
      def with_process_lock
        return yield unless persisted?

        directory = File.dirname(@path)
        FileUtils.mkdir_p(directory, mode: 0o700) unless directory == "."
        File.open("#{@path}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
          lock.flock(File::LOCK_EX)
          yield
        ensure
          lock.flock(File::LOCK_UN)
        end
      end

      def persist
        return unless persisted?
        directory = File.dirname(@path)
        FileUtils.mkdir_p(directory, mode: 0o700) unless directory == "."
        File.chmod(0o600, @path) if File.exist?(@path)
        PStore.new(@path).transaction do |store|
          store[:entries] = @entries
        end
        File.chmod(0o600, @path)
      end
    end

    def self.canonical_api_name(name)
      value = name.to_s
      canonical = if value.match?(/[A-Z]/) && !value.include?("_")
                    value
                  else
                    value.split("_").each_with_index.map { |part, index| index.zero? ? part : part[0].to_s.upcase + part[1..].to_s }.join
                  end
      {"kickChatMember" => "banChatMember", "getChatMembersCount" => "getChatMemberCount"}.fetch(canonical, canonical)
    end

    def self.ruby_api_name(name)
      name.to_s.gsub(/([a-z0-9])([A-Z])/, '\\1_\\2').downcase
    end

    class KeyboardButtonRequestUser < Hash
      def initialize(request_id = nil, **attributes)
        request_id = attributes.delete(:request_id) if request_id.nil?
        raise ArgumentError, "request_id is required" if request_id.nil?
        super()
        self["request_id"] = request_id
        attributes.each { |key, value| self[key.to_s] = value }
      end
    end
    RequestUser = KeyboardButtonRequestUser

    def self.request_user(request_id = nil, **attributes)
      KeyboardButtonRequestUser.new(request_id, **attributes)
    end

    def self.keyboard_button_request_user(request_id = nil, **attributes)
      request_user(request_id, **attributes)
    end

    API_PREFERRED_ROUTES = {
      "sendMessage" => "send", "sendPhoto" => "photo", "sendDocument" => "document",
      "sendLocation" => "location", "sendPoll" => "poll", "editMessageText" => "edit",
      "sendMediaGroup" => "album", "forwardMessage" => "forward", "copyMessage" => "copy",
      "getUpdates" => "updates", "setWebhook" => "webhook", "deleteWebhook" => "off",
      "banChatMember" => "ban", "getChatMemberCount" => "count"
    }.freeze

    API_ACTION_PREFIXES = %w[
      add answer approve ban close convert copy create decline delete edit export forward get gift
      hide leave log open pin post promote read refund remove reopen replace repost restrict revoke save
      send set stop transfer unban unhide unpin upgrade upload verify
    ].freeze

    COMMON_CHAT_ACTIONS = %w[
      sendMessage sendPhoto sendDocument sendAudio sendVideo sendAnimation sendVoice sendPoll
      sendLocation sendMediaGroup forwardMessage copyMessage banChatMember getChatMemberCount
    ].freeze

    class Bot
      attr_reader :telegram, :queue

      def initialize(token:, schema_url: nil, schema: nil, queue_capacity: nil,
                     spool_path: "var/updates.spool", dlq_path: nil, max_attempts: nil, base_delay: nil, workers: nil,
                     queue: nil,
                     polling_timeout: nil, polling_limit: nil, api_timeout: nil, api_requests_per_second: nil,
                     api_retry_max_attempts: nil, api_retry_base_delay: nil, api_retry_max_delay: nil,
                     audit: nil, acl: nil, lease: nil,
                     policy_rate_capacity: PolicyRateLimiter::DEFAULT_CAPACITY,
                     policy_rate_refill_per_second: PolicyRateLimiter::DEFAULT_REFILL_PER_SECOND,
                     policy_rate_max_buckets: PolicyRateLimiter::DEFAULT_MAX_BUCKETS,
                     policy_rate_clock: nil)
        deployment = Thread.current[:ll_rb_deployment_config]
        @deployment_config = deployment
        schema_url ||= deployment&.fetch("api_schema_url", API_SCHEMA_URL) || API_SCHEMA_URL
        queue_capacity ||= deployment&.fetch("queue_capacity", 1024) || 1024
        if deployment && spool_path == "var/updates.spool"
          spool_path = deployment.fetch("spool_path", deployment.fetch("queue_spool_path", spool_path))
        end
        dlq_path ||= deployment&.fetch("dlq_path", deployment&.dig("runtime", "dead_letter_path") || "var/updates.dlq") || "var/updates.dlq"
        max_attempts ||= deployment&.dig("retry", "max_attempts") || deployment&.dig("runtime", "max_retries") || 8
        base_delay ||= deployment&.dig("retry", "base_delay") || deployment&.dig("runtime", "retry_base_seconds") || 1.0
        workers ||= deployment&.fetch("workers", WORKER_COUNT) || WORKER_COUNT
        polling_timeout ||= deployment&.dig("telegram", "polling_timeout") || 25
        polling_limit ||= deployment&.dig("telegram", "polling_limit") || 100
        api_timeout ||= deployment&.fetch("api_timeout", 30) || 30
        api_requests_per_second ||= deployment&.fetch("api_requests_per_second", 30) || 30
        # Accept the documented flat config keys, while keeping the early
        # nested api_retry table working for deployments that already use it.
        api_retry_max_attempts ||= deployment&.fetch("api_retry_max_attempts", deployment&.dig("api_retry", "max_attempts") || 3) || 3
        api_retry_base_delay ||= deployment&.fetch("api_retry_base_delay", deployment&.dig("api_retry", "base_delay") || 1.0) || 1.0
        api_retry_max_delay ||= deployment&.fetch("api_retry_max_delay", deployment&.dig("api_retry", "max_delay") || 30.0) || 30.0
        schema ||= Schema.fetch(schema_url)
        file_root = deployment&.fetch("file_root", deployment&.dig("runtime", "file_root"))
        @metrics = PrometheusMetrics.new
        @telegram = Telegram.new(token, schema: schema, timeout: api_timeout, file_root: file_root, metrics: @metrics,
                                 requests_per_second: api_requests_per_second,
                                 retry_max_attempts: api_retry_max_attempts,
                                 retry_base_delay: api_retry_base_delay,
                                 retry_max_delay: api_retry_max_delay)
        @routes = []
        @commands = {}
        @text_handler = nil
        @update_handlers = []
        @update_policies = []
        @middleware = []
        @update_transformers = []
        @authorization = []
        @rate_policies = []
        @policy_rate_limiter = PolicyRateLimiter.new(
          capacity: policy_rate_capacity,
          refill_per_second: policy_rate_refill_per_second,
          max_buckets: policy_rate_max_buckets,
          clock: policy_rate_clock
        )
        @audit = audit
        @acl = acl
        @lease = lease
        @event_handlers = Hash.new { |hash, key| hash[key] = [] }
        @shutdown_hooks = []
        @reload_hooks = []
        @scheduler = IntervalScheduler.new
        @scheduler_started = false
        @stop = false
        @lease_monitor_mutex = Mutex.new
        @lease_monitor_condition = ConditionVariable.new
        @worker_count = Integer(workers)
        raise ArgumentError, "workers cannot be negative" if @worker_count.negative?
        @polling_timeout = Integer(polling_timeout)
        @polling_limit = Integer(polling_limit)
        raise ArgumentError, "polling_limit must be in 1..100" unless @polling_limit.between?(1, 100)
        raise ArgumentError, "polling_timeout must be in 0..60" unless @polling_timeout.between?(0, 60)
        @offset_path = deployment&.dig("telegram", "polling_offset_path") || (spool_path.to_s.empty? ? "" : "#{spool_path}.offset")
        @queue = queue || DurableQueue.new(capacity: queue_capacity, spool_path: spool_path,
                                           dlq_path: dlq_path, max_attempts: max_attempts,
                                           base_delay: base_delay)
        unless %i[push pop ack fail close size].all? { |method| @queue.respond_to?(method) }
          raise ArgumentError, "queue backend must implement push, pop, ack, fail, close, and size"
        end
        checkpoint_path = spool_path.to_s.empty? ? "" : "#{spool_path}.webhook-dedup.ledger"
        @webhook_checkpoint = WebhookUpdateLedger.new(checkpoint_path)
        @http_server = nil
      end

      def api = @telegram
      def on_command(name, &block) = (@commands[name.to_s.sub(%r{\A/}, "").split("@", 2).first] = block)
      alias command on_command
      def on_text(pattern = nil, &block) = (@text_handler = [pattern, block])
      alias text on_text
      def on_update(&block) = (@update_handlers << block)
      def before_update(&block)
        raise ArgumentError, "before_update requires a block" unless block
        @update_policies << block
        self
      end
      def use(&block)
        raise ArgumentError, "middleware requires a block" unless block
        @middleware << block
        self
      end
      alias middleware use
      def transform_update(&block)
        raise ArgumentError, "transform_update requires a block" unless block
        @update_transformers << block
        self
      end
      def authorize(&block)
        raise ArgumentError, "authorize requires a block" unless block
        @authorization << block
        self
      end
      def rate_limit(&block)
        raise ArgumentError, "rate_limit requires a block" unless block
        @rate_policies << block
        self
      end
      def on_event(name, payload: nil, &block)
        raise ArgumentError, "event handler requires a block" unless block
        @event_handlers[name.to_s] << [payload, block]
        self
      end
      def event(name, payload: nil, &block) = on_event(name, payload: payload, &block)
      def callback_query(payload: nil, &block) = on_event(:callback_query, payload: payload, &block)
      def inline_query(payload: nil, &block) = on_event(:inline_query, payload: payload, &block)
      (EVENT_KEYS - %w[callback_query inline_query]).each do |event_name|
        define_method(event_name) { |payload: nil, &block| on_event(event_name, payload: payload, &block) }
      end
      def on_shutdown(&block) = (@shutdown_hooks << block)
      def on_reload(&block) = (@reload_hooks << block)
      def reload! = (@reload_hooks.each(&:call); true)
      alias reload reload!

      def every(every_seconds, callback = nil, &block)
        raise RuntimeError, "scheduled tasks must be registered before bot startup" if @scheduler_started
        @scheduler.add(every_seconds, callback, &block)
        self
      end

      def route(pattern, *action_args, event: nil, payload: nil, reply: nil, **route_options, &block)
        event_name = event&.to_s
        event_name ||= pattern.to_s if EVENT_KEYS.include?(pattern.to_s)
        action_method = if action_args.empty? && route_options.empty? && reply.nil? && block.nil?
                          canonical_api_method_for_route(pattern)
                        end
        unless action_args.empty? && route_options.empty?
          raise ArgumentError, "API route actions cannot also define reply:, event:, payload:, or a block" if reply || (event && event.to_s != pattern.to_s) || (payload && !EVENT_KEYS.include?(pattern.to_s)) || block
          raise ArgumentError, "named API route parameters are not supported; use positional values" unless route_options.empty?
          action_method = canonical_api_method_for_route(pattern)
          action_method ||= {"callback_query" => "answerCallbackQuery", "inline_query" => "answerInlineQuery"}[event_name]
          raise ArgumentError, "#{pattern.inspect} is not a canonical method-free Telegram route" unless action_method
          if action_args.any? { |value| value.is_a?(String) && (value.match?(/\A[A-Za-z][A-Za-z0-9_]*\s*\(/) || value.match?(/\A[A-Za-z_][A-Za-z0-9_]*=/)) }
            raise ArgumentError, "API route values must be positional, not method calls or name=value assignments"
          end
          if %w[sendPhoto sendDocument sendAudio sendVideo sendAnimation sendVoice].include?(action_method) &&
             action_args.length == 2 && media_reference?(action_args[0]) && !media_reference?(action_args[1])
            raise ArgumentError, "media route caption must precede the media value"
          end
        end
        raise ArgumentError, "route requires a block, reply:, or API action" if block.nil? && reply.nil? && action_method.nil?
        @routes << {pattern: pattern.to_s, event: event_name, payload: payload, reply: reply, block: block,
                    action_method: action_method, action_args: action_args}
        self
      end

      def enqueue(update)
        raise Error, "invalid Telegram update" unless valid_update?(update)
        record = @queue.push(update)
        @metrics.increment("ll_rb_queue_enqueued_total")
        record
      rescue StandardError
        @metrics.increment("ll_rb_queue_rejected_total")
        raise
      end

      def valid_update?(update)
        update.is_a?(Hash) && update["update_id"].is_a?(Integer) && update["update_id"] >= 0
      end

      def handle(update)
        raise Error, "invalid Telegram update" unless update.is_a?(Hash)
        @update_transformers.each do |transformer|
          transformed = transformer.call(update)
          return nil if transformed == false || transformed.nil?
          raise Error, "update transformer must return a Hash" unless transformed.is_a?(Hash)
          update = transformed
        end
        context = Context.new(update, self)
        @update_policies.each do |policy|
          if denied_policy_decision?(evaluate_policy { policy.call(context) })
            @metrics.increment("ll_rb_policy_denials_total", stage: "before_update")
            return context
          end
        end
        @middleware.each do |hook|
          decision = evaluate_policy { hook.call(context) }
          if denied_policy_decision?(decision)
            @metrics.increment("ll_rb_policy_denials_total", stage: "middleware")
            return context
          end
        end
        if @acl && !evaluate_policy { @acl.check("telegram", "telegram.receive", context: context) }
          @metrics.increment("ll_rb_policy_denials_total", stage: "acl")
          return context
        end
        @authorization.each do |policy|
          if denied_policy_decision?(evaluate_policy { policy.call(context) })
            @metrics.increment("ll_rb_policy_denials_total", stage: "authorize")
            return context
          end
        end
        @rate_policies.each do |policy|
          decision = evaluate_policy { policy.call(context) }
          if denied_policy_decision?(decision)
            @metrics.increment("ll_rb_policy_denials_total", stage: "rate_policy")
            return context
          end
          if decision.is_a?(Hash)
            bucket = decision.key?(:bucket) ? decision[:bucket] : decision["bucket"]
            cost = decision.key?(:cost) ? decision[:cost] : decision.fetch("cost", 1)
            unless @policy_rate_limiter.allow?(bucket, cost: cost)
              @metrics.increment("ll_rb_policy_denials_total", stage: "rate_admission")
              return context
            end
          end
        end
        @audit&.record("telegram", "update", "allowed")
        @update_handlers.each { |handler| handler.call(context) }
        update.each_key do |key|
          next unless @event_handlers.key?(key)
          @event_handlers[key].each do |filter, handler|
            handler.call(context) if filter.nil? || context.payload == filter.to_s
          end
        end
        @routes.each { |spec| invoke_route(spec, context) if route_matches?(spec, context) }
        if context.command && (handler = @commands[context.command])
          handler.call(context)
        elsif @text_handler && !context.text.empty? && !context.command
          pattern, handler = @text_handler
          match = pattern.nil? || (pattern.is_a?(Regexp) ? pattern.match?(context.text) : context.text == pattern.to_s)
          handler.call(context) if match
        end
        context
      end

      def start(**options) = run(**options)

      def stop
        @stop = true
        @queue.close
        @http_server&.shutdown
        @lease_monitor_mutex.synchronize { @lease_monitor_condition.broadcast }
        true
      end

      def health
        {"status" => "ok", "queue" => @queue.size, "workers" => @worker_count}
      end

      def run(mode: "polling", listen: "127.0.0.1:8080", webhook_path: "/telegram/webhook",
              webhook_secret: nil, tls: {})
        raise ArgumentError, "mode must be polling or webhook" unless %w[polling webhook].include?(mode.to_s)
        @metrics.start!
        @stop = false
        if mode.to_s == "polling" && @lease && !@lease.acquire
          raise Error, "another process owns the polling lease"
        end
        lease_keeper = start_lease_keeper if mode.to_s == "polling" && @lease
        workers = Array.new(@worker_count) { Thread.new { worker_loop } }
        @scheduler_started = true
        @scheduler.start
        trap_signals
        mode.to_s == "webhook" ? serve_webhook(listen, webhook_path, webhook_secret, tls) : poll_loop
      ensure
        stop
        @scheduler.stop
        @scheduler_started = false
        lease_keeper&.join
        workers&.each(&:join)
        @lease&.release rescue nil
        @shutdown_hooks.each(&:call)
      end

      def method_missing(name, *args, **kwargs, &block)
        return super unless block.nil?
        canonical = LL::RB.canonical_api_name(name)
        return super unless @telegram.respond_to?(canonical)
        @telegram.public_send(name, *args, **kwargs)
      end

      def respond_to_missing?(name, include_private = false)
        @telegram.respond_to?(LL::RB.canonical_api_name(name)) || super
      end

      private

      def denied_policy_decision?(decision)
        decision == false || (decision.respond_to?(:[]) && (decision[:allow] == false || decision["allow"] == false))
      end

      def evaluate_policy
        yield
      rescue StandardError
        @metrics.increment("ll_rb_policy_errors_total")
        raise
      end

      def route_matches?(spec, context)
        if spec[:event]
          return false unless context.event_key == spec[:event]
          return spec[:payload].nil? || context.payload == spec[:payload].to_s
        end
        pattern = spec[:pattern]
        return context.text == pattern if pattern.start_with?("/")
        return !context.text.empty? && context.command.nil? if pattern == "text"
        context.text == pattern
      end

      def invoke_route(spec, context)
        if spec[:action_method]
          method = spec[:action_method]
          args = expand_route_value(spec[:action_args], context)
          chat_context = context.chat_id
          if method == "answerCallbackQuery" || method == "answerInlineQuery"
            identifier = method == "answerCallbackQuery" ? context.callback_query_id : context.inline_query_id
            raise Error, "#{LL::RB.ruby_api_name(method)} requires matching update context" if identifier.nil?
            parameter = method == "answerCallbackQuery" ? :callback_query_id : :inline_query_id
            return @telegram.call_shortcut(method, *args, **{parameter => identifier})
          end
          if method == "forwardMessage" || method == "copyMessage"
            raise ArgumentError, "#{LL::RB.ruby_api_name(method)} route takes no positional values" unless args.empty?
            raise Error, "#{LL::RB.ruby_api_name(method)} requires chat_id and message_id context" if chat_context.nil? || context.message_id.nil?
            params = {"from_chat_id" => chat_context, "chat_id" => chat_context, "message_id" => context.message_id}
            return @telegram.call(method, params)
          end
          media_keys = {"sendPhoto" => "photo", "sendDocument" => "document", "sendAudio" => "audio",
                        "sendVideo" => "video", "sendAnimation" => "animation", "sendVoice" => "voice"}
          if media_keys.key?(method) && args.length == 2
            params = {"caption" => args[0], media_keys.fetch(method) => args[1]}
            if chat_context && (@telegram.schema.nil? || @telegram.schema.empty? || @telegram.accepts_parameter?(method, "chat_id"))
              params["chat_id"] = chat_context
            end
            return @telegram.call(method, params)
          end
          kwargs = {}
          explicit_target_method = %w[editMessageText editMessageCaption editMessageReplyMarkup editMessageLiveLocation].include?(method)
          positional_chat_target = method == "getChatMemberCount" && args.length == 1
          accepts_chat = @telegram.accepts_parameter?(method, "chat_id") ||
                         ((@telegram.schema.nil? || @telegram.schema.empty?) && COMMON_CHAT_ACTIONS.include?(method))
          if !explicit_target_method && !positional_chat_target && accepts_chat
            kwargs[:chat_id] = chat_context unless chat_context.nil?
          end
          if method == "sendMessage" && spec[:pattern] == "/reply"
            raise Error, "reply route requires message_id context" if context.message_id.nil?
            kwargs[:reply_parameters] = {"message_id" => context.message_id}
          end
          return @telegram.call_shortcut(method, *args, **kwargs)
        end
        if spec[:block]
          spec[:block].call(context)
        else
          context.reply(context.expand(spec[:reply].to_s))
        end
      end

      def canonical_api_method_for_route(pattern)
        value = pattern.to_s
        return nil unless value.start_with?("/") && value.count("/") == 1
        route = value.delete_prefix("/")
        return "sendMessage" if route == "reply"
        aliases = canonical_api_routes
        return aliases[route] if aliases.key?(route)
        methods = @telegram.schema ? @telegram.schema.method_names : []
        if methods.any? { |method| [method, LL::RB.ruby_api_name(method), LL::RB.ruby_api_name(method).tr("_", "-")].include?(route) }
          raise ArgumentError, "#{value.inspect} is a redundant API-method spelling; use its canonical short route"
        end
        nil
      end

      def media_reference?(value)
        value.is_a?(String) && (value.match?(%r{\A(?:https?://|file\(|attach://|file_id:|/|\./|\.\./)}i) ||
          value.match?(/\A[^:\/]+\.[A-Za-z0-9]{1,8}\z/) || File.file?(value))
      end

      def expand_route_value(value, context)
        case value
        when String then context.expand(value)
        when Array then value.map { |child| expand_route_value(child, context) }
        when Hash then value.each_with_object({}) { |(key, child), out| out[key] = expand_route_value(child, context) }
        else value
        end
      end

      def canonical_api_routes
        methods = @telegram.schema ? @telegram.schema.method_names : []
        methods = methods.reject { |method| %w[answerCallbackQuery answerInlineQuery].include?(method) }
        methods = API_PREFERRED_ROUTES.keys if methods.empty?
        methods = (methods + API_PREFERRED_ROUTES.keys).uniq
        candidates = methods.map do |method|
          preferred = API_PREFERRED_ROUTES[method]
          full = LL::RB.ruby_api_name(method).tr("_", "-")
          prefix, suffix = full.split("-", 2)
          candidate = if preferred
                        preferred
                      elsif suffix && API_ACTION_PREFIXES.include?(prefix) && method.match?(/\A#{Regexp.escape(prefix)}[A-Z]/)
                        suffix
                      else
                        full
                      end
          [method, candidate, preferred, full]
        end
        counts = candidates.each_with_object(Hash.new(0)) { |(_, candidate, _, _), out| out[candidate] += 1 }
        candidates.each_with_object({}) do |(method, candidate, preferred, full), routes|
          routes[preferred || (counts[candidate] == 1 ? candidate : full)] = method
        end
      end

      def worker_loop
        until @stop
          record = @queue.pop
          break unless record
          begin
            handle(record["update"])
            if @queue.ack(record)
              @metrics.increment("ll_rb_queue_processing_total", outcome: "acknowledged")
              @metrics.increment("ll_rb_queue_processed_total")
            end
          rescue StandardError => error
            dead_lettering = @queue.respond_to?(:will_dead_letter?) && @queue.will_dead_letter?(record)
            if @queue.fail(record, error)
              @metrics.increment("ll_rb_queue_failed_total")
              outcome = dead_lettering ? "dead_lettered" : "retried"
              @metrics.increment("ll_rb_queue_processing_total", outcome: outcome)
              if dead_lettering
                @metrics.increment("ll_rb_dead_letters_total")
              else
                @metrics.increment("ll_rb_queue_retried_total")
              end
            end
          end
        end
      end

      def start_lease_keeper
        unless @lease.respond_to?(:renew) && @lease.respond_to?(:owned?)
          raise Error, "polling lease backend must implement renew and owned?"
        end
        interval = @lease.respond_to?(:ttl) ? Float(@lease.ttl) / 3.0 : 5.0
        interval = [[interval, 0.01].max, 5.0].min
        Thread.new do
          loop do
            stopping = @lease_monitor_mutex.synchronize do
              @lease_monitor_condition.wait(@lease_monitor_mutex, interval)
              @stop
            end
            break if stopping
            begin
              unless @lease.renew
                warn "ll-rb polling: lease renewal lost ownership; stopping poller"
                stop
                break
              end
            rescue StandardError => error
              warn "ll-rb polling: lease renewal failed (#{error.message}); stopping poller"
              stop
              break
            end
          end
        end
      end

      def poll_loop
        offset = load_polling_offset
        backoff = 1.0
        until @stop
          begin
            batch = @telegram.updates(offset: offset, limit: @polling_limit, timeout: @polling_timeout)
            raise Error, "getUpdates result must be an Array" unless batch.is_a?(Array)
            @metrics.increment("ll_rb_polling_requests_total", outcome: "success")
            ensure_polling_ownership!
            batch.each do |update|
              break if @stop
              ensure_polling_ownership!
              unless valid_update?(update)
                warn "ll-rb polling: getUpdates returned an invalid update"
                sleep(backoff)
                next
              end
              begin
                enqueue(update)
              rescue StandardError => error
                warn "ll-rb polling: #{error.message}"
                sleep(backoff)
                break
              end
              next_offset = update["update_id"] + 1
              save_polling_offset(next_offset) unless @offset_path.to_s.empty?
              offset = next_offset
            end
            backoff = 1.0
          rescue StandardError => error
            @metrics.increment("ll_rb_polling_requests_total", outcome: "error")
            warn "ll-rb polling: #{error.message}" unless @stop
            sleep(backoff) unless @stop
            backoff = [backoff * 2, 30.0].min
          end
        end
      end

      def ensure_polling_ownership!
        return unless @lease
        return if @lease.owned?
        stop
        raise Error, "polling lease ownership was lost"
      rescue StandardError
        stop
        raise
      end

      def load_polling_offset
        return nil if @offset_path.to_s.empty? || !File.file?(@offset_path)
        raw = File.binread(@offset_path)
        if raw.bytesize == 20 && raw.byteslice(0, 4) == "LGO1"
          payload = raw.byteslice(0, 12)
          checksum = raw.byteslice(12, 4).unpack1("N")
          raise Error, "polling offset checksum mismatch" unless Zlib.crc32(payload) == checksum
          offset = raw.byteslice(4, 8).unpack1("Q>")
          raise Error, "invalid polling offset file" unless offset.positive?
          offset
        else
          # Read prior text checkpoints during upgrade; the next save uses the
          # checksummed format so subsequent bit-rot cannot silently skip updates.
          legacy = raw.force_encoding(Encoding::UTF_8).strip
          raise Error, "invalid polling offset file" unless legacy.match?(/\A[1-9][0-9]*\z/)
          Integer(legacy, 10)
        end
      end

      def save_polling_offset(offset)
        raise Error, "polling offset must be a positive integer" unless offset.is_a?(Integer) && offset.positive?
        payload = "LGO1" + [offset].pack("Q>")
        checkpoint = payload + [Zlib.crc32(payload)].pack("N") + ("\0" * 4)
        directory = File.dirname(@offset_path)
        FileUtils.mkdir_p(directory, mode: 0o700) unless directory == "."
        temp = "#{@offset_path}.tmp.#{$$}.#{Thread.current.object_id}"
        File.open(temp, File::WRONLY | File::CREAT | File::TRUNC, 0o600) do |file|
          file.write(checkpoint)
          file.flush
          file.fsync
        end
        File.rename(temp, @offset_path)
        File.open(directory, File::RDONLY) { |dir| dir.fsync } unless directory == "."
      ensure
        File.delete(temp) if temp && File.exist?(temp)
      end

      def serve_webhook(listen, path, secret, tls)
        host, port = listen.to_s.split(":", 2)
        server = WEBrick::HTTPServer.new(BindAddress: host, Port: Integer(port || 8080), AccessLog: [],
          Logger: WEBrick::Log.new($stderr, WEBrick::Log::WARN), **tls_options(tls))
        @http_server = server
        server.mount_proc(path) do |request, response|
          begin
            raise Error, "webhook only accepts POST" unless request.request_method == "POST"
            raise Error, "webhook secret is not configured" if secret.to_s.empty?
            supplied = request.header["x-telegram-bot-api-secret-token"].to_a.first.to_s
            valid_secret = OpenSSL.fixed_length_secure_compare(
              OpenSSL::Digest::SHA256.digest(supplied), OpenSSL::Digest::SHA256.digest(secret.to_s)
            )
            raise Error, "invalid webhook secret" unless valid_secret
            body = request.body.to_s
            raise Error, "webhook payload too large" if body.bytesize > WEBHOOK_MAX_BYTES
            update = JSON.parse(body)
            raise Error, "invalid Telegram update" unless valid_update?(update)
            admission = @webhook_checkpoint.admit(update["update_id"]) do
              enqueue(update)
            end
            duplicate = admission == :duplicate
            @metrics.increment("ll_rb_update_dedup_total", outcome: duplicate ? "duplicate" : "accepted")
            @metrics.increment("ll_rb_webhook_requests_total", outcome: duplicate ? "duplicate" : "accepted")
            # Queue admission and this checkpoint cannot form one filesystem
            # transaction. Persist only after successful admission; a crash in
            # between may cause a replay, so handlers still need idempotency.
            response["X-LL-RB-Duplicate"] = "true" if duplicate
            response.status = 202
            response.body = "accepted\n"
          rescue JSON::ParserError
            @metrics.increment("ll_rb_webhook_requests_total", outcome: "rejected")
            response.status = 400
            response.body = "invalid JSON\n"
          rescue StandardError => error
            @metrics.increment("ll_rb_webhook_requests_total", outcome: "rejected")
            response.status = if error.message.include?("too large")
                                413
                              elsif error.message.include?("secret")
                                403
                              elsif error.message.include?("only accepts POST")
                                405
                              else
                                503
                              end
            response.body = "rejected\n"
          end
        end
        server.mount_proc("/healthz") { |_request, response| response["Content-Type"] = "application/json"; response.body = JSON.generate(health) }
        server.mount_proc("/readyz") { |_request, response| response.status = (@stop ? 503 : 200); response.body = JSON.generate(health) }
        server.mount_proc("/metrics") do |_request, response|
          response["Content-Type"] = "text/plain; version=0.0.4; charset=utf-8"
          stats = if @queue.respond_to?(:stats)
                    @queue.stats
                  else
                    {pending: @queue.size, inflight: 0, spool_bytes: 0, durable: false}
                  end
          queue_pending = Integer(stats.fetch(:pending, 0))
          queue_inflight = Integer(stats.fetch(:inflight, 0))
          response.body = @metrics.render(queue_size: queue_pending + queue_inflight,
            workers: @worker_count, queue_pending: queue_pending,
            queue_inflight: queue_inflight, queue_spool_bytes: stats.fetch(:spool_bytes, 0),
            queue_durable: stats.fetch(:durable, false))
        end
        trap("TERM") { server.shutdown }
        trap("INT") { server.shutdown }
        server.start
      end

      def tls_options(tls)
        return {} unless tls && tls["cert"] && tls["key"]
        if tls["verify_client"] && tls["ca"].to_s.empty?
          raise ArgumentError, "client certificate verification requires security.ca"
        end
        options = {
          SSLEnable: true,
          SSLCertificate: OpenSSL::X509::Certificate.new(File.read(tls["cert"])),
          SSLPrivateKey: OpenSSL::PKey.read(File.read(tls["key"])),
          SSLVerifyClient: tls["verify_client"] ? (OpenSSL::SSL::VERIFY_PEER | OpenSSL::SSL::VERIFY_FAIL_IF_NO_PEER_CERT) : OpenSSL::SSL::VERIFY_NONE
        }
        options[:SSLCACertificateFile] = tls["ca"] if tls["ca"] && !tls["ca"].empty?
        options
      end

      def trap_signals
        trap("TERM") { @stop = true }
        trap("INT") { @stop = true }
      rescue ArgumentError
        # Signal handlers cannot be installed from non-main Ruby threads.
      end
    end

    module CLI
      def self.run(args)
        args = Array(args).dup
        if args.include?("--fetch-schema")
          Schema.fetch
          puts "schema fetched and parsed in memory"
          return 0
        end
        config = nil
        if (index = args.index("--config"))
          raise ArgumentError, "--config requires a path" unless args[index + 1]
          config = Config.load(args[index + 1])
          args.slice!(index, 2)
        end
        token = ENV["TELEGRAM_BOT_TOKEN"] || config&.dig("telegram", "token")
        raise ArgumentError, "TELEGRAM_BOT_TOKEN or telegram.token is required" if token.to_s.empty?
        entrypoint = args.find { |arg| !arg.start_with?("-") } || "src/launcher/main.rb"
        run_entrypoint(entrypoint, config, token)
        0
      rescue Interrupt
        0
      rescue StandardError => error
        warn "ll-rb: #{error.message}"
        1
      end

      def self.run_entrypoint(path, config, token)
        source_path = File.expand_path(path, Dir.pwd)
        raise ArgumentError, "entrypoint not found: #{path}" unless File.file?(source_path)
        raise ArgumentError, "entrypoint must be a Ruby file: #{path}" unless File.extname(source_path) == ".rb"
        previous_token = ENV["TELEGRAM_BOT_TOKEN"]
        previous_deployment = Thread.current[:ll_rb_deployment_config]
        Thread.current[:ll_rb_deployment_config] = config
        ENV["TELEGRAM_BOT_TOKEN"] ||= token
        source = File.read(source_path)
        if DSLParser.looks_like?(source)
          schema_url = config&.fetch("api_schema_url", API_SCHEMA_URL) || API_SCHEMA_URL
          schema = Schema.fetch(schema_url)
          program = DSLParser.parse(source, schema: schema)
          bot = DSLParser::Runner.new(token: token, config: config, schema: schema).run(program)
          mode = ENV.fetch("LL_RB_MODE") { config&.fetch("mode", "polling") || "polling" }
          listen = config&.fetch("listen", "127.0.0.1:8080") || "127.0.0.1:8080"
          webhook_path = config&.fetch("webhook_path", "/telegram/webhook") || "/telegram/webhook"
          webhook_secret = config&.fetch("webhook_secret", nil) || config&.dig("security", "webhook_secret")
          tls = config ? {"cert" => config.dig("security", "cert"), "key" => config.dig("security", "key"),
                          "ca" => config.dig("security", "ca"), "verify_client" => config.dig("security", "verify_client")} : {}
          return bot.start(mode: mode, listen: listen, webhook_path: webhook_path, webhook_secret: webhook_secret, tls: tls)
        end
        user_binding = TOPLEVEL_BINDING.dup
        user_binding.eval(source, source_path, 1)
        bot = user_binding.local_variable_get(:bot)
        raise ArgumentError, "entrypoint must define a local variable named bot" unless bot.is_a?(Bot)
        mode = ENV.fetch("LL_RB_MODE") { config&.fetch("mode", "polling") || "polling" }
        listen = config&.fetch("listen", "127.0.0.1:8080") || "127.0.0.1:8080"
        webhook_path = config&.fetch("webhook_path", "/telegram/webhook") || "/telegram/webhook"
        webhook_secret = config&.fetch("webhook_secret", nil) || config&.dig("security", "webhook_secret")
        tls = config ? {"cert" => config.dig("security", "cert"), "key" => config.dig("security", "key"),
                        "ca" => config.dig("security", "ca"), "verify_client" => config.dig("security", "verify_client")} : {}
        bot.start(mode: mode, listen: listen, webhook_path: webhook_path, webhook_secret: webhook_secret, tls: tls)
      ensure
        Thread.current[:ll_rb_deployment_config] = previous_deployment
        if previous_token.nil?
          ENV.delete("TELEGRAM_BOT_TOKEN")
        else
          ENV["TELEGRAM_BOT_TOKEN"] = previous_token
        end
      end
    end
  end
end

require_relative "rb/dsl_parser"
