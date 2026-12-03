# frozen_string_literal: true

require "minitest/autorun"
require "ll/rb"

class LlRbTest < Minitest::Test
  def test_live_schema_is_loaded_from_the_authoritative_api_url
    schema = LL::RB::Schema.fetch
    assert_operator schema.method_names.length, :>, 100
    assert schema.method?("sendMessage")
    assert_equal "https://raw.githubusercontent.com/ll-tg/api/main/api.min.json", LL::RB::API_SCHEMA_URL
  end

  def test_shortest_syntax_routes_and_modifiers
    source = <<~'RUBY'
      /start "Welcome {user_id}"
      text "Echo: {text}"
      /send "Choose" [Yes:yes, No:no] mute HTML
      /location 16.8409 96.1735
    RUBY
    program = LL::RB::DSLParser.parse(source, schema: LL::RB::Schema.fetch)
    assert_equal %w[/start text /send /location], program.routes.map(&:pattern)
    send_route = program.routes.find { |route| route.pattern == "/send" }
    assert_equal :api, send_route.kind
    assert_equal "sendMessage", send_route.value[:method]
  end

  def test_language_blocks_are_rejected
    error = assert_raises(LL::RB::DSLParser::SyntaxError) do
      LL::RB::DSLParser.parse('@lua bot { print("no") }')
    end
    assert_match(/language blocks are outside/, error.message)
  end

  def test_sequence_keeps_caption_before_media_in_telegram_payload
    schema = LL::RB::Schema.fetch
    program = LL::RB::DSLParser.parse('/welcome "Welcome" | photo:https://example.com/a.jpg "A photo"', schema: schema)
    route = program.routes.first
    assert_equal :sequence, route.kind
    assert_equal ["A photo", "https://example.com/a.jpg"], route.value.last[:args]
  end

  def test_native_ruby_routes_are_registered_without_an_import_in_the_entrypoint
    schema = LL::RB::Schema.fetch
    bot = LL::RB::Bot.new(token: "test-token", schema: schema, spool_path: "", dlq_path: "")
    bot.route("/start", reply: "ok")
    route = bot.instance_variable_get(:@routes).first
    assert_equal "/start", route[:pattern]
    assert_nil route[:action_method]
    assert_equal "ok", route[:reply]
  end

  def test_nested_placeholders_traverse_mixed_hash_and_array_paths
    update = {
      "update_id" => 7,
      "message" => {
        "from" => {"id" => 42},
        "entities" => [{"type" => "bot_command"}]
      }
    }
    context = LL::RB::Context.new(update, Object.new)
    assert_equal "42 bot_command", context.expand("{message.from.id} {message.entities.0.type}")
    error = assert_raises(ArgumentError) { context.expand("{message.entities.1.type}") }
    assert_match(/unavailable/, error.message)
  end

  def test_callback_payload_prefers_callback_data_over_attached_message_text
    update = {"callback_query" => {"id" => "callback-id", "data" => "approve",
      "message" => {"text" => "Original menu", "chat" => {"id" => -42}}}}
    context = LL::RB::Context.new(update, Object.new)
    assert_equal "approve", context.payload
    assert_equal "Original menu", context.text
  end

  def test_edit_shortcut_recognizes_negative_and_username_chat_ids
    telegram = LL::RB::Telegram.new("test-token")
    negative_first = telegram.send(:positional_params, "editMessageText", ["updated", -100, 12345])
    negative_second = telegram.send(:positional_params, "editMessageText", ["updated", 12345, -100])
    username_second = telegram.send(:positional_params, "editMessageText", ["updated", 12345, "@channel"])
    assert_equal({"text" => "updated", "chat_id" => -100, "message_id" => 12345}, negative_first)
    assert_equal({"text" => "updated", "chat_id" => -100, "message_id" => 12345}, negative_second)
    assert_equal({"text" => "updated", "chat_id" => "@channel", "message_id" => 12345}, username_second)
  end
end
