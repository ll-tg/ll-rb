#!/usr/bin/env ruby
# Concise native Ruby routes; `src/launcher/ll-rb` starts this bot automatically.
require "ll/rb"

bot = LL::RB::Bot.new(token: ENV.fetch("TELEGRAM_BOT_TOKEN"))

# Exact command/reply and ordinary non-command text.
bot.route("/start", reply: "Welcome, {user_id}!")
bot.route("/help", reply: "Send text to echo it.")
bot.route("text") { |ctx| ctx.reply("You wrote: #{ctx.payload}") }

# Direct Telegram event names and bounded payload filters.
bot.route("callback_query", "Approved", :alert, payload: "approve")
bot.route("inline_query", [], payload: "")
bot.poll_answer(payload: "choice-a") { |ctx| warn "poll answer: #{ctx.update.inspect}" }
bot.shipping_query { |ctx| warn "shipping query: #{ctx.payload}" }

# Canonical method-free API actions: location order, caption-before-media,
# schema-ordered actions, unordered send modifiers, and mixed media albums.
bot.route("/location", 16.8409, 96.1735)
bot.route("/photo", "A sample photo", "https://example.com/photo.jpg")
bot.route("/send", "Choose", ["Yes:yes", "No:no"], :mute, :html)
bot.route("/poll", "Tea or coffee?", ["Tea", "Coffee"])
bot.route("/album", [
  {type: "photo", media: "https://example.com/a.jpg"},
  {type: "video", media: "BAACAg"}
])
bot.route("/reply", "Reply to the triggering message")
bot.route("/forward")
bot.route("/copy")

# Ruby blocks express ordered multi-action sequences and custom control flow.
bot.route("/welcome") do |ctx|
  ctx.reply("Welcome")
  ctx.send_photo("A photo", "https://example.com/a.jpg")
end

# Existing direct helpers remain part of the Ruby library.
bot.command("/manual-location") { |ctx| ctx.send_location(16.8409, 96.1735) }
bot.command("/choose") { |ctx| ctx.keyboard("Choose one", {"Yes" => "yes", "No" => "no"}) }
