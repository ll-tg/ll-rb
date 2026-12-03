#!/usr/bin/env ruby
# frozen_string_literal: true

bot = LL::RB::Bot.new(token: ENV.fetch("TELEGRAM_BOT_TOKEN"))
bot.command("/start") { |ctx| ctx.reply("Hello from Ruby") }
bot.text { |ctx| ctx.reply("Echo: #{ctx.text}") }

bot
