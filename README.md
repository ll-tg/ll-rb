# lazygram — Ruby port

This repository retains its `ll-rb` name and remote, while the product/framework name is **lazygram**. The official `src/launcher/ll-rb` launcher accepts either ordinary Ruby bots or raw canonical lazygram DSL stored in one `.rb` file; a separate `.lz` file or lazygram executable is not required.

## Requirements and quick start

Requires Ruby 3.1+ and WEBrick. This source-only repository does not build or publish a RubyGem. Install the runtime dependency from the checkout with `bundle install`.

```sh
export TELEGRAM_BOT_TOKEN='...'
ruby src/launcher/ll-rb src/launcher/main.rb
# Or run the other standalone entrypoint instead:
ruby src/launcher/ll-rb src/launcher/bot.rb
```

The launcher loads the checkout's runtime, evaluates only the selected entrypoint, verifies that it defines `bot`, and starts polling automatically. Neither entrypoint needs to require the other file or call `run`/`start`. `LL_RB_MODE=webhook` selects webhook mode; `--config configs/config.toml` loads deployment settings. Entrypoints can still be used as normal library definitions when applications choose to manage lifecycle themselves.

### Ruby ecosystem dependencies

Use Ruby's normal gem and `require` mechanisms for application libraries; there is no foreign-language bridge or automatic package installation. Add a gem to the checkout's `Gemfile`, require its library from the bot source, resolve dependencies in the usual way, and launch under Bundler so the selected gem environment is active:

```ruby
# Gemfile
gem "httparty", "~> 0.22"
```

```ruby
# In the Ruby bot source
require "httparty"
status = HTTParty.get("https://status.example.test/health").code
bot.text { |ctx| ctx.reply("Status: #{status}") }
```

```sh
bundle install
bundle exec ruby src/launcher/ll-rb src/launcher/main.rb
```

This illustrates standard Bundler resolution and Ruby imports; dependency installation is an operator action, not performed by the runtime. Existing Gemfile dependencies (including WEBrick) are likewise ordinary Ruby gems.

Raw DSL source is detected automatically, so either root entrypoint may contain the syntax directly. The parser and runner are bundled in this repository; the complete route/method catalog is fetched from the authoritative API schema at runtime, with no `.lz` sidecar, local catalog snapshot, or external parser binary:

```sh
export TELEGRAM_BOT_TOKEN='...'
ruby src/launcher/ll-rb src/launcher/main.rb
# Equivalently, provide the DSL source in bot.rb:
ruby src/launcher/ll-rb src/launcher/bot.rb
# Complete standalone raw shortest-syntax example:
ruby src/launcher/ll-rb examples/shortest-syntax-bot.rb
```

The shortest-syntax parser intentionally excludes Lazygram language blocks and named block targets. Use ordinary Ruby callbacks or Ruby DSL blocks in `.rb` source instead; no cross-language runtimes or permissions are involved.

## Native shortest syntax

Use `route` for exact slash-command routes, ordinary message text, direct Telegram event names, and canonical method-free Telegram API actions. Values after action names are positional; route names select the API operation. Common parameter profiles use generated Telegram schema order, with native special cases for common actions.

```ruby
bot.route("/start", reply: "Welcome, {user_id}!")
bot.route("text", reply: "You wrote: {text}")
bot.route("callback_query", "Approved", :alert, payload: "approve")
bot.route("inline_query", [], payload: "")
bot.route("/location", 16.8409, 96.1735) # latitude, longitude
bot.route("/photo", "A caption", "./photo.jpg") # caption, then media (file_root = "assets")
bot.route("/send", "Choose", ["Yes:yes", "No:no"], :mute, :html, :pin)
bot.route("/poll", "Tea?", ["Yes", "No"])
bot.route("/album", [
  {type: "photo", media: "https://example.com/a.jpg"},
  {type: "video", media: "BAACAg"}
])
bot.route("/reply", "Reply to this message")
bot.route("/forward")
bot.route("/copy")
```

A leading `/` route matches the complete message payload (not a command plus trailing arguments); `text` matches non-command message text. Telegram update event names can be used directly, and `payload:` filters their extracted scalar payload. All update event keys known to the runtime are listed in api.md. `callback_query` and `inline_query` routes fill their response IDs from the update. Context helpers include `reply`, `reply_to_message`, `forward`, and `copy`; placeholders include common context fields and nested update paths such as `{message.from.id}`, and `before_update` hooks can reject updates by returning `false`; `ctx.send_photo` and other schema-backed API helpers remain available.

Short send modifiers can be Ruby symbols (or their documented string aliases) and are order-independent: `:html`, `:markdown`, `:markdownv2`, `:mute`/`:silent`/`:quiet`, `:unmute`/`:notify`, `:protect`, `:preview_off`, and `:pin`. A compact array of `"Label:callback"` strings builds a single inline-keyboard row. Use an ordinary Ruby Hash for a full Telegram object/markup layout. Placeholders such as `{text}`, `{chat_id}`, and `{user_id}` are expanded once in route replies and positional API parameter values; in callback blocks, Ruby interpolation and `ctx.expand` are available.

A single Ruby block can express a multi-action sequence in normal host-language control flow:

```ruby
bot.route("/welcome") do |ctx|
  ctx.reply("Welcome")
  ctx.send_photo("A photo", "https://example.com/a.jpg")
end
```

## Events, API, and uploads

The runtime dispatches `message`, `edited_message`, `channel_post`, `edited_channel_post`, `business_message`, `edited_business_message`, `callback_query`, `inline_query`, `chosen_inline_result`, `shipping_query`, `pre_checkout_query`, `my_chat_member`, `chat_member`, `chat_join_request`, `poll`, `poll_answer`, `message_reaction`, `message_reaction_count`, `chat_boost`, `removed_chat_boost`, `business_connection`, `purchased_paid_media`, `deleted_business_messages`, `guest_message`, `widget_query`, `shared_widget_query`, `managed_bot`, `subscription`, and `stopped_message_generation` events. Register a matching callback with `bot.event(:poll_answer, payload: "...") { |ctx| ... }` or call an event-named helper such as `bot.poll_answer(payload: "...") { |ctx| ... }`.

All methods in the fetched Telegram schema are addressable by their canonical method-free route, using generated parameter order unless a common profile applies. Ruby Hash arguments, snake_case helpers, and Telegram camelCase helpers remain available for ordinary library use. `LL::RB.request_user(...)` and `LL::RB::KeyboardButtonRequestUser.new(...)` construct the `KeyboardButtonRequestUser` object alias. The native `Telegram` client exposes `call_form`/`call` for schema-validated form-encoded POST, and `call_get` for schema-validated GET query parameters; `call_checked` and `call_get_checked` are explicit names for the same validation contract. API errors expose `error_code`, `retry_after`, `migrate_to_chat_id`, and the response `parameters`; token occurrences are redacted from error text. Per-client pacing applies to these requests. No new automatic retry path is added for GET requests.

Local upload paths must be under an explicitly configured runtime `file_root` (top-level `file_root` or `runtime.file_root` in the TOML config). A relative path such as `./photo.jpg` is converted to a multipart upload when `file_root = "assets"`. Absolute paths, traversal, symlink escapes, non-regular/unreadable files, and files above 16 MiB are rejected; a bare path can also be written `file("photo.jpg")`.

See api.md, security.md, storage.md, and config.toml.example. The runtime retains schema-aware Telegram API validation, long polling and webhook delivery, TLS/mTLS, health/readiness/metrics, durable update spooling, retries/dead letters and replay, offset persistence, worker threads, TOML configuration, native Ruby middleware/policy stages, ACL/audit logging, expiring polling leases, and safe TLS certificate reload primitives.

For a direct inventory of shortest-syntax coverage and known differences from the reference runtime, see lazygram-parity.md. This Ruby target does not claim full parity with the reference daemon.

## Scope and validation

The Ruby port implements the canonical route/API source grammar in a bundled parser, but it does not claim complete execution parity with the reference daemon. Language blocks (`@language` and named language targets), foreign runtimes, multi-node clustering, and daemon bridge features are outside this implementation's supported scope. Ordinary Ruby callbacks and native Ruby library entrypoints remain supported.

Run the complete test set and syntax checks with native Ruby commands:

```sh
# Set LL_REPO_TESTS_DIR to the external preserved test-copy root when running tests.
ruby -c lib/ll/rb.rb
ruby -c src/launcher/ll-rb
ruby -c src/launcher/main.rb
ruby -c src/launcher/bot.rb
ruby src/launcher/ll-rb examples/shortest-syntax-bot.rb
ruby -Ilib -e 'require "ll/rb"; LL::RB::DSLParser.parse(File.read("examples/shortest-syntax-bot.rb"))'
```

Keep bot tokens, webhook secrets, and upload roots in deployment configuration rather than source. The method/parameter catalog is fetched from the authoritative HTTPS API schema at runtime and is never stored as a local snapshot. Telegram's wire protocol and the source language's structured-object values still use JSON, and therefore a literal JSON-free runtime is not feasible without changing Telegram's protocol and the supported source grammar.


## Raw shortest-syntax example

shortest-syntax-bot.rb contains raw shortest DSL (not Ruby wrapper code). Parse/check it without a token, runner, or Telegram connection with:

```sh
ruby -Ilib -e 'require "ll/rb"; LL::RB::DSLParser.parse(File.read("examples/shortest-syntax-bot.rb"))'
```

The Ruby parser validates the source from its contents and needs no `.lz` sidecar. The launcher accepts this `.rb` file, detects its raw shortest-syntax source, fetches the configured API schema, and starts the bot automatically (polling by default). To parse without connecting to Telegram, use the parser-only command above.
