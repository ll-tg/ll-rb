# Ruby API and shortest native syntax

Ruby bots are ordinary `.rb` files. The repo launcher loads the library and starts the bot; Ruby source does not need a `.lz` file, a separate parser, or a user-authored `run()`/`start()` call. The DSL is expressed with idiomatic Ruby method calls, symbols, arrays, hashes, and blocks.

## Routes, commands, and text

```ruby
bot.route("/start", reply: "Hello {user_id}")
bot.route("text", reply: "You wrote: {text}")
bot.route("/location", 16.8409, 96.1735)
bot.route("/photo", "A caption", "https://example.com/photo.jpg")
bot.route("/send", "Choose", ["Yes:yes", "No:no"], :mute, :html)
```

Slash-command routes match the exact message payload: `/ask` does not also match `/ask with arguments`. `text` matches ordinary non-command message text. A quoted-reply equivalent is `route(pattern, reply: "...")`; use a block for arbitrary Ruby control flow. API action routes are method-free: `/location` selects `sendLocation`, with latitude then longitude; `/photo` takes caption then media; `/send` selects `sendMessage`. Media-first/caption-second is rejected for the canonical route. With no caption, provide only the media value.

Every method in the fetched Telegram API schema gets a canonical route. Preferred aliases include `/send`, `/photo`, `/document`, `/location`, `/edit`, `/poll`, `/updates`, `/album`, `/reply`, `/forward`, `/copy`, `/webhook`, `/off`, `/ban`, and `/count`. Other method routes are derived by shortening a unique leading action verb; collisions use the full lowercase kebab-case method name. API values are positional in the generated schema order, except for documented common profiles such as latitude/longitude, caption/media, question/options, and edit targets. Hash arguments are available for complex object layouts and ordinary direct library calls. API method wrappers and `name=value` route strings are not alternate action-route spellings.

`/send` accepts an inline-keyboard row as an array of `"Label:callback"` strings. For richer Telegram markup, use a Hash value. A caption and media route can use an explicit upload path, for example `/photo`, `"A caption"`, `"./photo.jpg"` when the configured file root is `assets`. `/album` takes an array of typed media Hashes; Telegram's 2–10 item and homogeneous audio/document restrictions are validated. `reply`, `forward`, and `copy` operate on the triggering message context; forward/copy require a message ID and source chat.

A route block can perform a Ruby-native action sequence in order:

```ruby
bot.route("/welcome") do |ctx|
  ctx.reply("Welcome")
  ctx.send_photo("A photo", "https://example.com/a.jpg")
end
```

### Modifiers and aliases

The `/send` positional form and direct `ctx.reply`/`ctx.send_message` shortcuts accept order-independent modifiers: `:html`, `:markdown`, `:markdownv2`, `:mute`/`:silent`/`:quiet`, `:unmute`/`:notify`, `:protect`, `:preview_off`, and `:pin`. `:pin` sends first, then pins the returned message, and carries the notification-suppression setting to the pin call. Conflicting parse-mode or notification choices are rejected. The `KeyboardButtonRequestUser` object can be built with either `LL::RB::KeyboardButtonRequestUser.new(request_id: 1)` or `LL::RB.request_user(request_id: 1)` (also `keyboard_button_request_user`). Legacy method aliases such as `kick_chat_member` and `get_chat_members_count` remain normalized to current methods.

## Telegram events and payload filters

Use event names directly, either as routes or callbacks. The runtime recognizes `message`, `edited_message`, `channel_post`, `edited_channel_post`, `business_message`, `edited_business_message`, `callback_query`, `inline_query`, `chosen_inline_result`, `shipping_query`, `pre_checkout_query`, `my_chat_member`, `chat_member`, `chat_join_request`, `poll`, `poll_answer`, `message_reaction`, `message_reaction_count`, `chat_boost`, `removed_chat_boost`, `business_connection`, `purchased_paid_media`, `deleted_business_messages`, `guest_message`, `widget_query`, `shared_widget_query`, `managed_bot`, `subscription`, and `stopped_message_generation`.

```ruby
bot.route("shipping_query", payload: "order-9") { |ctx| warn ctx.payload }
bot.event(:poll_answer, payload: "choice-a") { |ctx| warn ctx.update.inspect }
bot.poll_answer(payload: "choice-a") { |ctx| warn ctx.payload }
bot.route("callback_query", "Received", :alert, payload: "approve")
bot.route("inline_query", [], payload: "")
```

Event routes without a payload filter match any update for that event. The runtime extracts a bounded scalar payload from common fields such as `data`, `query`, `id`, `user_id`, `chat_id`, and `invoice_payload`; the exact value depends on the update type. `text` applies only to ordinary message text, not callback data or slash commands. Routes are exact and are not regular-expression, glob, or compound-predicate expressions. Callback and inline-query answer routes fill their event IDs from the active update.

`Context#payload` reads message text or common event payloads. `Context#expand("Hello {text}")` expands the documented scalar context fields and raises if a requested value is absent. Arbitrary nested update paths are also supported with dot-separated hash keys and zero-based array indexes, for example `{message.from.id}` or `{message.entities.0.type}`; missing keys and indexes fail closed with a context-field error. Route reply strings and string values nested in positional API arguments/arrays/hashes are expanded once before the API call. Use Ruby interpolation or inspect `ctx.update` for richer application-specific access.

## Direct API helpers and context shortcuts

Explicit callbacks and direct Telegram API calls remain supported:

```ruby
bot.command("/start") { |ctx| ctx.reply("Hello") }
bot.text { |ctx| ctx.reply("Echo: #{ctx.text}") }
bot.event(:callback_query) { |ctx| ctx.answer_callback_query("Acknowledged", :alert) }

bot.send_location(16.8409, 96.1735)
bot.send_photo("./photo.jpg", "Caption") # media-first; relative to file_root = "assets"
bot.get_updates("offset" => 10)
```

Telegram camelCase API methods and Ruby snake_case names are accepted. A method-specific helper is provided for frequent actions; other methods accept a parameter Hash or schema-ordered positional values. The method-free action route has caption-first `/photo` order; the direct Ruby method retains its existing media-first convention for compatibility. Context shortcuts include `reply`, `reply_to_message`, `forward`, `copy`, and `keyboard`. Context API actions infer the current chat ID where applicable; callback/inline answer helpers infer their update IDs.

## Local uploads and configuration

Uploads require a configured runtime root. Set `file_root = "assets"` at the top level of the TOML file or `runtime.file_root = "assets"`; alternatively, construct `Telegram` with `file_root:` when using the library directly. Paths must be relative to that root. `./photo.jpg` and `file("photo.jpg")` are local uploads when the configured root is `assets`; local files are transmitted as multipart/form-data, including nested media-group values.

Absolute paths, `..` traversal, symlinks that resolve outside the root, non-regular/unreadable files, and files larger than 16 MiB are rejected. Remote HTTP(S) URLs, Telegram file IDs, and `attach://` references remain references rather than local files. If no upload root is configured, local paths fail closed.

TOML/CLI/environment configuration owns deployment concerns: credentials, TLS, polling/webhook mode, queue/retry settings, metrics, and the upload root. Credentials and file roots should not be embedded in the bot source. `--config configs/config.toml` is supported; `LL_RB_MODE` overrides the configured mode.

## Lifecycle and independent entrypoints

`start(**options)` remains an alias for `run(**options)` when the application uses the library directly. Under the repo launcher, startup is automatic. Root `main.rb` and `bot.rb` each independently define a bot and neither imports the other:

```sh
export TELEGRAM_BOT_TOKEN='...'
ruby src/launcher/ll-rb src/launcher/main.rb
ruby src/launcher/ll-rb src/launcher/bot.rb
```

The launcher defaults to `main.rb` when no source path is supplied. It owns config handling and startup. Running `ruby main.rb` directly is not the launcher path. See [`examples/shortest-syntax-bot.rb`](../../examples/shortest-syntax-bot.rb) for a complete raw shortest-syntax example; launch it with `ruby src/launcher/ll-rb examples/shortest-syntax-bot.rb`.

Register process-local periodic callbacks before startup with `bot.every(30) { refresh_cache }`; it returns the bot for chaining. `Bot#run` starts these callbacks after runtime worker setup and always stops and joins scheduler threads during cleanup, including exceptional startup/runtime exit paths. Callbacks first run after their interval and callbacks for one task do not overlap; callback errors do not stop future repetitions. Registration after startup raises `RuntimeError`. `LL::RB::IntervalScheduler` remains available as a standalone helper (`add`, `start`, `stop`). These are process-local interval timers, not the canonical daemon scheduler: they have no persisted schedule configuration, daemon service management, or distributed/cluster execution.

## Parity boundary

The Ruby port includes a bundled parser for canonical method-free shortest syntax and supports ordinary Ruby callbacks through its native API. Telegram update keys and schema-generated actions are available subject to local validation and configuration. Language blocks (`@language`) and named language-block route targets are outside the parser grammar; use Ruby callbacks/DSL blocks in ordinary `.rb` source. No cross-language runtime or block permission mechanism is provided, and no claim of exact whole-platform parity is made.

## Parser-time positional validation

The shortest-syntax parser uses parsed in-memory upstream schema metadata at auto-start for route generation, positional fields, requiredness, and available primitive types; it falls back to its bounded native catalog for explicit offline/library parsing. It also applies conservative checks for core schema parameters, including latitude/longitude ranges, limits and timeouts, and array/boolean types. Diagnostics include the source line and parameter name, such as `value for latitude is out of range`; placeholder values remain deferred until update-time expansion. Fetched schema bytes and method counts are bounded; parsing itself does not perform network access.

Outbound Telegram API requests share a per-client rate limiter across worker threads. Configure the maximum request admission rate with top-level `api_requests_per_second` (positive finite numeric value; default `30`). Telegram errors with a valid `parameters.retry_after` are retried up to `api_retry_max_attempts` response attempts (default `3`). `api_retry_base_delay` (default `1.0` seconds) supplies an exponential fallback delay, capped by `api_retry_max_delay` (default `30.0` seconds); Telegram's own `retry_after` value is always honored even if it exceeds that fallback cap. Separately, bounded retries use the same attempt and delay settings for recognized connection-establishment failures (DNS lookup, connect refusal/unreachable, and open timeout) before a request is sent. Write/read failures, TLS failures, and other ambiguous transport errors are not retried automatically because Telegram may already have performed a non-idempotent action. These retries do not provide at-least-once or exactly-once execution. The same options can be passed directly to `Telegram` as `retry_max_attempts:`, `retry_base_delay:`, and `retry_max_delay:`.
