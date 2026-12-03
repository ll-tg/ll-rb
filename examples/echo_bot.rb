#!/usr/bin/env ruby
# A complete bot definition. The framework stays agnostic to application state.
require "ll/rb"

bot = LL::RB::Bot.new(token: ENV.fetch("TELEGRAM_BOT_TOKEN"))
bot.command("/start") { |ctx| ctx.reply("Hello from Ruby") }
bot.text { |ctx| ctx.reply("Echo: #{ctx.text}") }
bot.start(mode: ENV.fetch("LL_RB_MODE", "polling"))
