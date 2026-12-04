# frozen_string_literal: true

require "minitest/autorun"
require "ll/rb"

class LlRbConformanceTest < Minitest::Test
  def setup
    @schema = LL::RB::Schema.fetch
  end

  def test_every_authoritative_method_has_one_canonical_shortest_route
    routes = LL::RB::DSLParser.build_api_routes(@schema.parser_catalog)
    assert_operator routes.length, :>, 100
    refute_empty routes
    assert_equal routes.length, routes.values.uniq.length
    @schema.method_names.each do |method|
      next if %w[answerCallbackQuery answerInlineQuery].include?(method)
      assert_includes routes.values, method, "missing canonical route for #{method}"
    end
  end

  def test_all_event_routes_and_shortest_forms_parse
    source = <<~SOURCE
      /start "hello"
      text "echo {text}"
      message "message"
      edited_message "edited"
      callback_query "accepted" alert
      inline_query []
      /send "choose" [Yes:yes, No:no] HTML mute
      /photo "caption" https://example.com/p.jpg
      /location 16.8409 96.1735
      /poll "Tea?" [Yes, No]
      /album [photo:https://example.com/a.jpg, video:BAACAg]
      /welcome "Welcome" | photo:https://example.com/a.jpg "A photo"
      /reply "reply"
      /forward
      /copy
    SOURCE
    program = LL::RB::DSLParser.parse(source, schema: @schema)
    assert_equal 15, program.routes.length
    assert_equal :sequence, program.routes.find { |route| route.pattern == "/welcome" }.kind
  end

  def test_poll_compact_modifiers_map_to_question_fields_and_runtime_payload
    program = LL::RB::DSLParser.parse('/poll "Tea?" [Yes, No] HTML quiet', schema: @schema)
    route = program.routes.first
    assert_equal ["Tea?", ["Yes", "No"], :html, :quiet], route.value[:args]

    captured = nil
    telegram = LL::RB::Telegram.new("test-token", schema: @schema)
    telegram.stub(:call, ->(method, params) { captured = [method, params]; {"message_id" => 1} }) do
      telegram.call_shortcut(route.value[:method], *route.value[:args], chat_id: 123)
    end
    assert_equal "sendPoll", captured[0]
    assert_equal({
      "question" => "Tea?",
      "options" => [{"text" => "Yes"}, {"text" => "No"}],
      "question_parse_mode" => "HTML",
      "disable_notification" => true,
      "chat_id" => 123
    }, captured[1])

    notify = LL::RB::DSLParser.parse('/poll "Tea?" [Yes, No] notify', schema: @schema)
    assert_equal :notify, notify.routes.first.value[:args].last
  end

  def test_send_keyboard_shorthand_respects_quoted_component_delimiters
    source = '/send "Choose" ["Primary, menu: ready":"callback, with: colon", Next:go]'
    route = LL::RB::DSLParser.parse(source, schema: @schema).routes.first

    assert_equal ["Choose", {
      "inline_keyboard" => [[
        {"text" => "Primary, menu: ready", "callback_data" => "callback, with: colon"},
        {"text" => "Next", "callback_data" => "go"}
      ]]
    }], route.value[:args]

    assert_nil LL::RB::DSLParser::Parser.new(source, schema: @schema)
      .send(:parse_inline_keyboard_shorthand, '["literal:colon"]', 1)
  end

  def test_direct_quoted_reply_accepts_compact_inline_keyboard
    source = '/menu "Choose" ["Primary, menu: ready":"callback, with: colon", Next:go]'
    program = LL::RB::DSLParser.parse(source, schema: @schema)
    route = program.routes.first

    assert_equal :send_reply, route.kind
    assert_equal "Choose", route.value[:text]
    assert_equal({"inline_keyboard" => [[
      {"text" => "Primary, menu: ready", "callback_data" => "callback, with: colon"},
      {"text" => "Next", "callback_data" => "go"}
    ]]}, route.value[:reply_markup])

    runner = LL::RB::DSLParser::Runner.new(token: "test-token", schema: @schema)
    bot = runner.run(program)
    captured = nil
    bot.api.stub(:call, ->(method, params) { captured = [method, params]; {"message_id" => 1} }) do
      bot.handle("update_id" => 1, "message" => {"text" => "/menu", "chat" => {"id" => 123}})
    end
    assert_equal "sendMessage", captured[0]
    assert_equal({"inline_keyboard" => [[
      {"text" => "Primary, menu: ready", "callback_data" => "callback, with: colon"},
      {"text" => "Next", "callback_data" => "go"}
    ]]}, captured[1]["reply_markup"])
  end

  def test_invalid_forms_are_rejected
    invalid = [
      ["event:message \"bad\"", /event:/],
      ["/sendMessage \"bad\"", /redundant|canonical/],
      ["/send text=bad", /name=value|positional/],
      ["/photo https://example.com/p.jpg \"caption\"", /caption first/],
      ["/poll \"Tea?\" []", /options|2-10/],
      ["/album [audio:a, photo:p]", /may not mix|album/],
      ["callback_query \"x\" nope", /alert/],
      ["inline_query {}", /array/]
    ]
    invalid.each do |source, message|
      error = assert_raises(LL::RB::DSLParser::SyntaxError) { LL::RB::DSLParser.parse(source, schema: @schema) }
      assert_match message, error.message, source
    end
  end

  def test_schema_is_not_written_to_the_repository
    refute File.exist?(File.expand_path("../src/data/api_methods.rb", __dir__))
    refute Dir.glob(File.expand_path("../**/*.json", __dir__)).any? { |path| !path.include?(".git/") }
    assert_equal LL::RB::API_SCHEMA_URL, "https://raw.githubusercontent.com/ll-tg/api/main/api.min.json"
  end

  def test_outbound_keyboard_compatibility_aliases_are_normalized_recursively
    telegram = LL::RB::Telegram.new("test-token", schema: @schema)
    normalized = telegram.send(:normalize_telegram_value, {
      "reply_markup" => {
        "keyboard" => [[
          {"text" => "Pick", "request_user" => {"request_id" => 7}},
          {"text" => "Other", "type" => "KeyboardButtonRequestUser"}
        ]]
      }
    })
    first = normalized.fetch("reply_markup").fetch("keyboard").first.first
    assert_equal 7, first.fetch("request_users").fetch("request_id")
    refute first.key?("request_user")
    second = normalized.fetch("reply_markup").fetch("keyboard").first[1]
    assert_equal "KeyboardButtonRequestUsers", second.fetch("type")

    assert_raises(ArgumentError) do
      telegram.send(:normalize_telegram_value, {
        "text" => "Pick", "request_user" => {}, "request_users" => {}
      })
    end
  end
end
