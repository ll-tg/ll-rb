# frozen_string_literal: true

require "json"
require "pathname"
require "stringio"

module LL
  module RB
    # Parser/runner for canonical lazygram source embedded directly in a .rb file.
    # Route and parameter metadata comes from the current Telegram API schema fetched
    # at runtime; this implementation keeps no local API catalog snapshot.
    module DSLParser
      # Native Ruby behavior belongs in ordinary Ruby callbacks; the .rb source
      # grammar deliberately excludes Lazygram's language-block feature.
      LANGUAGES = [].freeze
      EVENTS = %w[
        message edited_message channel_post edited_channel_post business_message
        edited_business_message callback_query inline_query chosen_inline_result
        shipping_query pre_checkout_query my_chat_member chat_member chat_join_request
        poll poll_answer message_reaction message_reaction_count chat_boost removed_chat_boost
        business_connection purchased_paid_media deleted_business_messages guest_message
        widget_query shared_widget_query managed_bot subscription stopped_message_generation
      ].freeze
      PREFERRED_ROUTES = {
        "sendMessage" => "send", "sendPhoto" => "photo", "sendDocument" => "document",
        "sendLocation" => "location", "sendPoll" => "poll", "editMessageText" => "edit",
        "sendMediaGroup" => "album", "forwardMessage" => "forward", "copyMessage" => "copy",
        "getUpdates" => "updates", "setWebhook" => "webhook", "deleteWebhook" => "off",
        "banChatMember" => "ban", "getChatMemberCount" => "count"
      }.freeze
      ACTION_PREFIXES = %w[
        add answer approve ban close convert copy create decline delete edit export forward get gift
        hide leave log open pin post promote read refund remove reopen replace repost restrict revoke
        save send set stop transfer unban unhide unpin upgrade upload verify
      ].freeze
      MODIFIERS = %w[
        html markdown markdownv2 mute silent quiet unmute notify protect preview_off pin
      ].freeze
      NATIVE_OUTPUT_MUTEX = Mutex.new
      Route = Struct.new(:pattern, :event, :payload, :kind, :value, :line, keyword_init: true)
      Program = Struct.new(:routes, keyword_init: true)

      class SyntaxError < StandardError
        attr_reader :line
        def initialize(line, message)
          @line = line
          super("line #{line}: #{message}")
        end
      end

      def self.build_api_routes(catalog)
        candidates = catalog.keys.reject { |name| %w[answerCallbackQuery answerInlineQuery].include?(name) }.map do |method|
          preferred = PREFERRED_ROUTES[method]
          full = kebab_case(method)
          prefix, suffix = full.split("-", 2)
          shortened = if suffix && ACTION_PREFIXES.include?(prefix) && method.match?(/\A#{Regexp.escape(prefix)}[A-Z]/)
                        suffix
                      else
                        full
                      end
          [method, preferred || shortened, !preferred.nil?, full]
        end
        counts = candidates.each_with_object(Hash.new(0)) { |(_, candidate, _, _), hash| hash[candidate] += 1 }
        candidates.each_with_object({}) do |(method, candidate, preferred, full), routes|
          routes[preferred ? candidate : (counts[candidate] == 1 ? candidate : full)] = method
        end
      end

      def self.kebab_case(method)
        method.gsub(/([a-z0-9])([A-Z])/, '\\1-\\2').downcase
      end

      # The bundled catalog currently carries names/requiredness. These bounded
      # rules supplement it and are overridden by richer generated metadata.
      PARAMETER_RULES = {
        "latitude" => {type: :number, range: [-90.0, 90.0]},
        "longitude" => {type: :number, range: [-180.0, 180.0]},
        "horizontal_accuracy" => {type: :number, range: [0.0, 1500.0]},
        "live_period" => {type: :integer, range: [60, 86_400]},
        "open_period" => {type: :integer, range: [5, 600]},
        "limit" => {type: :integer, range: [1, 100]},
        "timeout" => {type: :integer, range: [0, 60]},
        "max_connections" => {type: :integer, range: [1, 100]},
        "length" => {type: :integer, range: [1, 640]},
        "cache_time" => {type: :integer, range: [0, nil]},
        "duration" => {type: :integer, range: [0, nil]},
        "width" => {type: :integer, range: [0, nil]},
        "height" => {type: :integer, range: [0, nil]},
        "options" => {type: :array}, "results" => {type: :array},
        "media" => {type: :array}, "allowed_updates" => {type: :array},
        "message_ids" => {type: :array}, "commands" => {type: :array},
        "prices" => {type: :array}, "show_alert" => {type: :boolean},
        "disable_notification" => {type: :boolean}, "drop_pending_updates" => {type: :boolean}
      }.freeze

      def self.looks_like?(source)
        significant = source.lines.map(&:strip).reject { |line| line.empty? || line.start_with?("//") }
        return false if significant.empty?
        first = significant.first
        first.start_with?("@", "event:", ">") || first.match?(/\A(?:route|handle|on)\b/) ||
          first.include?("=>") || first.match?(%r{\A/[^\s]+(?:\s|\z)}) ||
          first.match?(/\A(?:text|#{EVENTS.map { |event| Regexp.escape(event) }.join('|')})(?::|\s|\z)/)
      end

      def self.parse(source, schema: nil)
        Parser.new(source, schema: schema).parse
      end

      def self.parse_value(raw, line)
        text = raw.strip
        raise SyntaxError.new(line, "empty API value") if text.empty?
        if text.start_with?('"')
          return decode_quoted(text, line)
        end
        if text.match?(/\Afile\(.*\)\z/m)
          inner = text[5...-1].strip
          path = inner.start_with?('"') ? decode_quoted(inner, line) : inner
          raise SyntaxError.new(line, "file() requires a non-empty quoted path") unless path.is_a?(String) && !path.empty?
          return "file(#{JSON.generate(path)})"
        end
        if text.start_with?("json(") && text.end_with?(")")
          begin
            return JSON.parse(text[5...-1])
          rescue JSON::ParserError => error
            raise SyntaxError.new(line, "malformed JSON value: #{error.message}")
          end
        end
        if text.start_with?("[") && text.end_with?("]")
          inside = text[1...-1].strip
          return [] if inside.empty?
          return split_values(inside, line).map { |part| parse_value(part, line) }
        end
        if text.start_with?("{") && text.end_with?("}")
          begin
            value = JSON.parse(text)
            raise SyntaxError.new(line, "JSON object expected") unless value.is_a?(Hash)
            return value
          rescue JSON::ParserError => error
            raise SyntaxError.new(line, "malformed JSON value: #{error.message}")
          end
        end
        return true if text == "true"
        return false if text == "false"
        return nil if text == "null"
        return Integer(text, 10) if text.match?(/\A[+-]?(?:0|[1-9][0-9]*)\z/)
        return Float(text) if text.match?(/\A[+-]?(?:\d+\.\d*|\d*\.\d+)(?:[eE][+-]?\d+)?\z/)
        raise SyntaxError.new(line, "bare value may not contain whitespace") if text.match?(/\s/)
        text
      rescue ArgumentError
        raise SyntaxError.new(line, "malformed number #{text.inspect}")
      end

      def self.decode_quoted(text, line)
        raise SyntaxError.new(line, "malformed quoted string") unless text.start_with?('"')
        escaped = false
        closing = nil
        text.each_char.with_index do |char, index|
          next if index.zero?
          if escaped
            escaped = false
          elsif char == "\\"
            escaped = true
          elsif char == '"'
            closing = index
            break
          end
        end
        raise SyntaxError.new(line, "unterminated quoted string") unless closing == text.length - 1
        body = text[1...-1]
        out = +""
        i = 0
        while i < body.length
          char = body[i]
          if char != "\\"
            out << char
            i += 1
            next
          end
          i += 1
          raise SyntaxError.new(line, "unterminated string escape") if i >= body.length
          escape = body[i]
          mapping = { '"' => '"', "\\" => "\\", "/" => "/", "n" => "\n", "r" => "\r", "t" => "\t", "b" => "\b", "f" => "\f" }
          if mapping.key?(escape)
            out << mapping.fetch(escape)
            i += 1
          elsif escape == "u"
            hex = body[(i + 1), 4]
            raise SyntaxError.new(line, "invalid unicode escape") unless hex && hex.match?(/\A[0-9a-fA-F]{4}\z/)
            codepoint = hex.to_i(16)
            if codepoint.between?(0xD800, 0xDBFF)
              low = body[(i + 7), 4]
              unless body[(i + 5), 2] == "\\u" && low && low.match?(/\A[0-9a-fA-F]{4}\z/) && low.to_i(16).between?(0xDC00, 0xDFFF)
                raise SyntaxError.new(line, "invalid unicode surrogate pair")
              end
              codepoint = 0x10000 + ((codepoint - 0xD800) << 10) + (low.to_i(16) - 0xDC00)
              i += 11
            else
              raise SyntaxError.new(line, "unexpected low unicode surrogate") if codepoint.between?(0xDC00, 0xDFFF)
              i += 5
            end
            out << [codepoint].pack("U")
          else
            raise SyntaxError.new(line, "unsupported string escape \\#{escape}")
          end
        end
        out
      rescue RangeError
        raise SyntaxError.new(line, "invalid unicode escape")
      end

      def self.split_values(text, line)
        values = []
        current = +""
        stack = []
        quote = false
        escaped = false
        after_comma = false
        chars = text.chars
        chars.each_with_index do |char, index|
          if quote
            current << char
            if escaped
              escaped = false
            elsif char == "\\"
              escaped = true
            elsif char == '"'
              quote = false
            end
            next
          end
          case char
          when '"'
            quote = true
            current << char
          when "[", "{", "("
            stack << char
            current << char
          when "]", "}", ")"
            expected = { "]" => "[", "}" => "{", ")" => "(" }.fetch(char)
            raise SyntaxError.new(line, "unbalanced delimiter") unless stack.pop == expected
            current << char
          when "," then if stack.empty?
            raise SyntaxError.new(line, "empty API argument") if current.strip.empty?
            values << current.strip
            current = +""
            after_comma = true
          else
            current << char
          end
          else
            if char.match?(/\s/) && stack.empty?
              upcoming = chars[(index + 1)..].to_a.find { |item| !item.match?(/\s/) }
              if current.strip.end_with?("=") || upcoming == "="
                current << char
              elsif !current.strip.empty?
                values << current.strip
                current = +""
                after_comma = false
              end
            else
              current << char
              after_comma = false
            end
          end
        end
        raise SyntaxError.new(line, "unterminated quoted string or unbalanced API value") if quote || !stack.empty?
        values << current.strip unless current.strip.empty?
        raise SyntaxError.new(line, "trailing comma") if after_comma && current.strip.empty?
        values
      end

      class Parser
        def initialize(source, schema: nil)
          @source = source
          @schema = schema || LL::RB::Schema.fetch
          raise Error, "runtime API schema is empty" if @schema.empty?
          @catalog = @schema.parser_catalog
          @api_routes = DSLParser.build_api_routes(@catalog)
          @routes = []
          @errors = []
        end

        def parse
          statements.each do |text, line|
            begin
              raise SyntaxError.new(line, "language blocks are outside ll-rb source syntax") if text.lstrip.start_with?("@")
              parse_route(text, line)
            rescue SyntaxError => error
              @errors << error
            end
          end
          raise @errors.first unless @errors.empty?
          validate_references
          Program.new(routes: @routes)
        end

        private

        def statements
          lines = @source.lines
          result = []
          i = 0
          while i < lines.length
            raw = lines[i]
            stripped = raw.strip
            if stripped.empty? || stripped.start_with?("//")
              i += 1
              next
            end
            start = i
            text = +raw.chomp
            if stripped.start_with?("@")
              open = find_outside(text, "{")
              raise SyntaxError.new(start + 1, "block must be @language name [requires package, ...] {") unless open
              body, i = collect_block(lines, i, open)
              text = text[0...open] + "{" + body + "}"
            else
              i += 1
              while !balanced_statement?(text) && i < lines.length
                text << "\n" << lines[i].chomp
                i += 1
              end
              raise SyntaxError.new(start + 1, "unterminated quoted string or unbalanced value") unless balanced_statement?(text)
            end
            result << [text, start + 1]
          end
          result
        end

        def find_outside(text, wanted)
          quote = false
          escaped = false
          text.each_char.with_index do |char, index|
            if quote
              if escaped then escaped = false
              elsif char == "\\" then escaped = true
              elsif char == '"' then quote = false
              end
            elsif char == '"'
              quote = true
            elsif char == wanted
              return index
            end
          end
          nil
        end

        def balanced_statement?(text)
          quote = false
          escaped = false
          stack = []
          text.each_char do |char|
            if quote
              if escaped then escaped = false
              elsif char == "\\" then escaped = true
              elsif char == '"' then quote = false
              end
              next
            end
            if char == '"'
              quote = true
            elsif ["[", "{", "("].include?(char)
              stack << char
            elsif ["]", "}", ")"].include?(char)
              expected = { "]" => "[", "}" => "{", ")" => "(" }.fetch(char)
              return false unless stack.pop == expected
            end
          end
          !quote && stack.empty?
        end

        def collect_block(lines, start, open)
          body = +""
          depth = 1
          quote = nil
          escaped = false
          (start...lines.length).each do |line_index|
            line = lines[line_index]
            content = line_index == start ? line[(open + 1)..] : line
            chars = content.each_char
            keep = +""
            comment = false
            chars.each do |char|
              break if comment
              if quote
                keep << char
                if escaped then escaped = false
                elsif char == "\\" then escaped = true
                elsif char == quote then quote = nil
                end
              elsif char == '"' || char == "'" || char == "`"
                quote = char
                keep << char
              elsif char == "#"
                comment = true
              elsif char == "{"
                depth += 1
                keep << char
              elsif char == "}"
                depth -= 1
                if depth.zero?
                  body << keep
                  trailing = content[(content.index(char) || 0) + 1..].to_s.strip
                  raise SyntaxError.new(start + 1, "unexpected content after language block") unless trailing.empty? || trailing.start_with?("//")
                  return [body, line_index + 1]
                end
                keep << char
              else
                keep << char
              end
            end
            body << keep
            body << "\n" if line_index < lines.length - 1
          end
          raise SyntaxError.new(start + 1, "unterminated language block")
        end

        def parse_route(text, line)
          pattern, action = text.strip.split(/\s+/, 2)
          action = action.to_s
          raise SyntaxError.new(line, "expected route or language block") if pattern.to_s.empty?
          if %w[route handle on > =>].include?(pattern)
            raise SyntaxError.new(line, "route, handle, on, >, and => are not canonical source forms")
          end
          if pattern.start_with?("event:")
            raise SyntaxError.new(line, "event: prefixes are not source syntax; use the event name directly")
          end
          if pattern.include?(" ") || pattern.match?(/[{}\[\]]/)
            raise SyntaxError.new(line, "route pattern must be a single token")
          end
          if @routes.any? { |route| route.pattern == pattern }
            raise SyntaxError.new(line, "duplicate route: #{pattern}")
          end
          if pattern.start_with?("/") && pattern.count("/") != 1
            raise SyntaxError.new(line, "slash route must be a single command token")
          end
          if pattern.start_with?("/")
            route_name = pattern.delete_prefix("/")
            redundant = @catalog.keys.find do |method|
              [method, LL::RB.ruby_api_name(method), LL::RB.ruby_api_name(method).tr("_", "-")].include?(route_name)
            end
            raise SyntaxError.new(line, "#{pattern.inspect} is a redundant API-method spelling; use its canonical short route") if redundant
          end
          event = nil
          payload = nil
          if pattern.include?(":")
            candidate, payload_value = pattern.split(":", 2)
            if EVENTS.include?(candidate)
              raise SyntaxError.new(line, "payload filter must not be empty") if payload_value.nil? || payload_value.empty?
              event = candidate
              payload = payload_value
            end
          elsif EVENTS.include?(pattern)
            event = pattern
          end
          raise SyntaxError.new(line, "route target is required") if action.to_s.empty? && !pattern.start_with?("/")
          api_shortcut = pattern.start_with?("/") && @api_routes.key?(pattern.delete_prefix("/"))
          route = if action.include?("|")
                    parse_sequence(pattern, event, payload, action, line)
                  elsif action.start_with?('"') && !api_shortcut && event != "callback_query" && !%w[/send /reply].include?(pattern)
                    parse_reply(pattern, event, payload, action, line)
                  elsif event == "callback_query"
                    parse_callback(pattern, event, payload, action, line)
                  elsif event == "inline_query"
                    parse_inline_query(pattern, event, payload, action, line)
                  elsif action.match?(/\A[a-z]+:[A-Za-z_][A-Za-z0-9_-]*\z/)
                    raise SyntaxError.new(line, "named language-block targets are outside ll-rb source syntax")
                  else
                    parse_api(pattern, event, payload, action, line)
                  end
          @routes << route
        end

        def parse_reply(pattern, event, payload, action, line)
          parts = scan_quoted_prefix(action, line)
          reply, suffix = parts
          keyboard = parse_inline_keyboard_shorthand(suffix.sub(/\A,\s*/, ""), line) unless suffix.empty?
          if keyboard
            return Route.new(pattern: pattern, event: event, payload: payload,
                             kind: :send_reply, value: {text: reply, modifiers: [], reply_markup: keyboard}, line: line)
          end
          modifiers = suffix.empty? ? [] : split_modifiers(suffix, line)
          unless modifiers.all? { |word| MODIFIERS.include?(word.downcase) }
            raise SyntaxError.new(line, "unknown inline reply modifier")
          end
          validate_modifier_groups!(modifiers, line)
          Route.new(pattern: pattern, event: event, payload: payload,
                    kind: modifiers.empty? ? :reply : :send_reply,
                    value: {text: reply, modifiers: modifiers}, line: line)
        end

        def parse_callback(pattern, event, payload, action, line)
          reply, suffix = scan_quoted_prefix(action, line)
          raise SyntaxError.new(line, "callback_query accepts only optional alert modifier") unless suffix.empty? || suffix.casecmp("alert").zero?
          Route.new(pattern: pattern, event: event, payload: payload, kind: :api,
                    value: {method: "answerCallbackQuery", args: [reply] + (suffix.empty? ? [] : [:alert])}, line: line)
        end

        def parse_inline_query(pattern, event, payload, action, line)
          args = DSLParser.split_values(action, line)
          raise SyntaxError.new(line, "inline_query requires one JSON result array") unless args.length == 1
          results = DSLParser.parse_value(args.first, line)
          raise SyntaxError.new(line, "inline_query requires an array") unless results.is_a?(Array)
          Route.new(pattern: pattern, event: event, payload: payload, kind: :api,
                    value: {method: "answerInlineQuery", args: [results]}, line: line)
        end

        def parse_block_target(pattern, event, payload, action, line)
          raise SyntaxError.new(line, "named language-block targets are outside ll-rb source syntax")
        end

        def parse_sequence(pattern, event, payload, action, line)
          parts = split_top_level(action, "|", line)
          raise SyntaxError.new(line, "a sequence requires a message and at least one typed media item") if parts.length < 2
          text, suffix = scan_quoted_prefix(parts.shift, line)
          first_args = [text] + (suffix.empty? ? [] : split_modifiers(suffix, line).map { |word| modifier_value(word, line) })
          actions = [{method: "sendMessage", args: first_args}]
          parts.each do |part|
            args = DSLParser.split_values(part, line)
            kind, media = args.shift.to_s.split(":", 2)
            method = {"photo" => "sendPhoto", "video" => "sendVideo", "audio" => "sendAudio", "document" => "sendDocument"}[kind]
            raise SyntaxError.new(line, "sequence items must use photo:, video:, audio:, or document:") unless method && media && !media.empty?
            media_value = DSLParser.parse_value(media, line)
            caption = args.empty? ? nil : DSLParser.parse_value(args.shift, line)
            raise SyntaxError.new(line, "too many typed media arguments") unless args.empty?
            actions << {method: method, args: caption.nil? ? [media_value] : [caption, media_value]}
          end
          validate_actions(actions, line, context: true)
          Route.new(pattern: pattern, event: event, payload: payload, kind: :sequence, value: actions, line: line)
        end

        def parse_api(pattern, event, payload, action, line)
          if action.match?(/\A[A-Za-z][A-Za-z0-9_]*\s*\(/) || action.match?(/\A[A-Za-z_][A-Za-z0-9_]*\s*=/)
            raise SyntaxError.new(line, "API methods and name=value parameters are not source syntax; use positional route values")
          end
          method = method_for_pattern(pattern, line)
          raise SyntaxError.new(line, "unknown or non-canonical Telegram route #{pattern.inspect}") unless method
          args = if action.strip.empty?
                   []
                 elsif pattern == "/send" && action.lstrip.start_with?('"')
                   text, suffix = scan_quoted_prefix(action, line)
                   [text] + (suffix.empty? ? [] : split_send_suffix(suffix, line))
                 elsif pattern == "/poll" && action.lstrip.start_with?('"')
                   question, suffix = scan_quoted_prefix(action, line)
                   [question] + (suffix.empty? ? [] : split_poll_suffix(suffix, line))
                 else
                   DSLParser.split_values(action, line).map { |value| DSLParser.parse_value(value, line) }
                 end
          if method == "sendMediaGroup" && args.length == 1 && args.first.is_a?(Array)
            args[0] = normalize_album(args[0], line)
          elsif method == "sendPoll" && args.length >= 2 && args[1].is_a?(Array)
            args[1] = args[1].map { |item| item.is_a?(Hash) ? item : item.to_s }
          end
          if method == "sendMessage" && args.length > 1
            args = normalize_send_args(args, line)
          end
          if %w[sendPhoto sendDocument sendAudio sendVideo sendAnimation sendVoice].include?(method) && args.length == 2 && media_reference?(args[0]) && !media_reference?(args[1])
            raise SyntaxError.new(line, "media shortcut order is caption first, then media")
          end
          if %w[sendPhoto sendDocument sendAudio sendVideo sendAnimation sendVoice].include?(method) && args.length == 2
            raw_args = DSLParser.split_values(action, line)
            if !raw_args[0].strip.start_with?('"') && raw_args[1].strip.start_with?('"')
              raise SyntaxError.new(line, "media shortcut order is caption first, then media")
            end
          end
          validate_actions([{method: method, args: args}], line, context: true)
          Route.new(pattern: pattern, event: event, payload: payload, kind: :api,
                    value: {method: method, args: args}, line: line)
        end

        def method_for_pattern(pattern, line)
          if event = pattern.split(":", 2).first
            return "answerCallbackQuery" if event == "callback_query"
            return "answerInlineQuery" if event == "inline_query"
          end
          return "sendMessage" if pattern == "/reply"
          return "forwardMessage" if pattern == "/forward"
          return "copyMessage" if pattern == "/copy"
          return "sendMessage" if pattern == "/send"
          return @api_routes[pattern.delete_prefix("/")] if pattern.start_with?("/")
          nil
        end

        def normalize_album(items, line)
          raise SyntaxError.new(line, "album must contain 2-10 media entries") unless items.length.between?(2, 10)
          items.map do |item|
            if item.is_a?(String) && item.include?(":")
              type, media = item.split(":", 2)
              raise SyntaxError.new(line, "unsupported album media type") unless %w[photo video audio document].include?(type)
              {"type" => type, "media" => media}
            elsif item.is_a?(Hash)
              item.transform_keys(&:to_s)
            else
              raise SyntaxError.new(line, "album entries use type:media or JSON media objects")
            end
          end.tap do |entries|
            types = entries.map { |entry| entry["type"] }
            unless types.all? { |type| %w[photo video audio document].include?(type) }
              raise SyntaxError.new(line, "unsupported album media type")
            end
            if types.include?("audio") && types.uniq != ["audio"] || types.include?("document") && types.uniq != ["document"]
              raise SyntaxError.new(line, "audio and document albums may not mix with other types")
            end
          end
        end

        def normalize_send_args(args, line)
          text = args.first
          extras = args.drop(1)
          modifiers = extras.select { |value| value.is_a?(Symbol) }
          validate_modifier_groups!(modifiers, line)
          if extras.any? { |value| value == true || value == false } && modifiers.any? { |value| %i[mute silent quiet unmute notify].include?(value) }
            raise SyntaxError.new(line, "duplicate or conflicting notification modifier")
          end
          raise SyntaxError.new(line, "only one keyboard/reply-markup JSON value is supported") if extras.count { |value| value.is_a?(Array) || value.is_a?(Hash) } > 1
          [text, *extras]
        end

        def validate_modifier_groups!(modifiers, line)
          groups = modifiers.map do |modifier|
            case modifier.to_s.downcase
            when "html", "markdown", "markdownv2" then "parse_mode"
            when "mute", "silent", "quiet", "unmute", "notify" then "disable_notification"
            else modifier.to_s.downcase
            end
          end
          raise SyntaxError.new(line, "duplicate or conflicting modifier") if groups.uniq.length != groups.length
        end

        def split_send_suffix(suffix, line)
          words = DSLParser.split_values(suffix, line)
          words.map do |word|
            keyboard = parse_inline_keyboard_shorthand(word, line)
            if keyboard
              keyboard
            elsif MODIFIERS.include?(word.downcase)
              word.downcase.to_sym
            else
              DSLParser.parse_value(word, line)
            end
          end
        end

        def parse_inline_keyboard_shorthand(raw, line)
          return unless raw.start_with?("[") && raw.end_with?("]")

          entries = DSLParser.split_values(raw[1...-1], line)
          return if entries.empty?

          buttons = entries.map do |entry|
            separator = find_unquoted_separator(entry, ":")
            return unless separator

            label = parse_keyboard_component(entry[0...separator], line)
            callback = parse_keyboard_component(entry[(separator + 1)..], line)
            return unless label && callback

            {"text" => label, "callback_data" => callback}
          end
          {"inline_keyboard" => [buttons]}
        end

        def find_unquoted_separator(value, separator)
          quoted = false
          escaped = false
          value.each_char.with_index do |char, index|
            if quoted
              if escaped
                escaped = false
              elsif char == "\\"
                escaped = true
              elsif char == '"'
                quoted = false
              end
            elsif char == '"'
              quoted = true
            elsif char == separator
              return index
            end
          end
          nil
        end

        def parse_keyboard_component(value, line)
          text = value.strip
          return DSLParser.decode_quoted(text, line) if text.start_with?('"')
          return if text.empty? || text.match?(/\s/)

          text
        end

        def split_poll_suffix(suffix, line)
          DSLParser.split_values(suffix, line).map do |word|
            if %w[html markdown markdownv2 mute silent quiet unmute notify].include?(word.downcase)
              word.downcase.to_sym
            else
              DSLParser.parse_value(word, line)
            end
          end
        end

        def split_modifiers(text, line)
          text.strip.split(/\s+/).tap do |words|
            raise SyntaxError.new(line, "malformed modifier list") if words.any?(&:empty?)
          end
        end

        def modifier_value(word, line)
          raise SyntaxError.new(line, "unknown modifier #{word.inspect}") unless MODIFIERS.include?(word.downcase)
          word.downcase.to_sym
        end

        def scan_quoted_prefix(text, line)
          value = text.lstrip
          raise SyntaxError.new(line, "expected quoted text") unless value.start_with?('"')
          escaped = false
          closing = nil
          value.each_char.with_index do |char, index|
            next if index.zero?
            if escaped then escaped = false
            elsif char == "\\" then escaped = true
            elsif char == '"' then closing = index; break
            end
          end
          raise SyntaxError.new(line, "unterminated quoted string") unless closing
          quoted = DSLParser.decode_quoted(value[0..closing], line)
          [quoted, value[(closing + 1)..].to_s.strip]
        end

        def split_top_level(text, delimiter, line)
          parts = []
          start = 0
          stack = []
          quote = false
          escaped = false
          text.each_char.with_index do |char, index|
            if quote
              if escaped then escaped = false
              elsif char == "\\" then escaped = true
              elsif char == '"' then quote = false
              end
            elsif char == '"'
              quote = true
            elsif ["[", "{", "("].include?(char)
              stack << char
            elsif ["]", "}", ")"].include?(char)
              stack.pop
            elsif char == delimiter && stack.empty?
              parts << text[start...index].strip
              start = index + 1
            end
          end
          parts << text[start..].to_s.strip
          raise SyntaxError.new(line, "empty sequence segment") if parts.any?(&:empty?)
          parts
        end

        def validate_actions(actions, line, context: false)
          actions.each do |action|
            method = action[:method]
            entry = @catalog[method]
            raise SyntaxError.new(line, "unknown Telegram API method #{method}") unless entry
            args = action[:args]
            names = positional_names(method)
            if method == "sendMessage"
              required = []
              max = names.length
            else
            required = if %w[forwardMessage copyMessage].include?(method)
                         []
                       else
                         entry.fetch("required")
                       end
              max = names.length
            end
            if args.length > max
              raise SyntaxError.new(line, "too many positional arguments for #{method} (maximum #{max})")
            end
            supplied = infer_supplied_names(method, args, names)
            missing = required.reject { |name| supplied.include?(name) || (context && name == "chat_id") }
            if method == "editMessageText" && supplied.include?("inline_message_id")
              missing -= %w[chat_id message_id]
            end
            raise SyntaxError.new(line, "missing required argument(s) for #{method}: #{missing.join(', ')}") unless missing.empty?
            validate_positional_values(args, supplied, entry, line)
            if method == "answerInlineQuery" && args.first.is_a?(Array) && args.first.length > 50
              raise SyntaxError.new(line, "inline_query result list exceeds 50 items")
            end
            if method == "sendPoll" && args.length >= 2 && args[1].is_a?(Array) && !args[1].length.between?(2, 10)
              raise SyntaxError.new(line, "poll options must contain 2-10 items")
            end
            validate_modifier_groups!(args.drop(2).select { |value| value.is_a?(Symbol) }, line) if method == "sendPoll"
            if method == "sendMediaGroup" && args.first.is_a?(Array) && !args.first.length.between?(2, 10)
              raise SyntaxError.new(line, "album must contain 2-10 media entries")
            end
          end
        end

        def validate_positional_values(args, supplied, entry, line)
          supplied.each_with_index do |name, index|
            value = args[index]
            next if value.nil? || value.is_a?(Symbol) || placeholder_value?(value)
            rule = parameter_rule(entry, name)
            next unless rule
            validate_value_rule(name, value, rule, line)
          end
        end

        def parameter_rule(entry, name)
          metadata = entry.is_a?(Hash) ? (entry["parameter_rules"] || entry["constraints"] || entry["types"]) : nil
          raw = metadata.is_a?(Hash) ? (metadata[name] || metadata[name.to_sym]) : nil
          generated = if raw
                        normalize_rule(raw)
                      elsif entry.is_a?(Hash)
                        parameter = Array(entry["parameters"] || entry["params"]).find { |item| parameter_name(item) == name }
                        normalize_rule(parameter)
                      end
          fallback = @schema ? nil : PARAMETER_RULES[name]
          return fallback unless generated
          return generated unless fallback
          fallback.merge(generated) { |_key, old_value, new_value| new_value.nil? ? old_value : new_value }
        end

        def normalize_rule(raw)
          if raw.is_a?(Hash)
            type = raw[:type] || raw["type"] || raw[:types] || raw["types"]
            range = raw[:range] || raw["range"]
            type = if type.is_a?(Array)
                     type.length == 1 ? type.first : "any"
                   else
                     type
                   end
            type = type.to_s.split("|").first if type.is_a?(String) && type.include?("|")
            if type.is_a?(String)
              type = case type.downcase
                     when /\A(?:array|array of )/ then "array"
                     when /\A(?:integer|int)\z/ then "integer"
                     when /\A(?:number|float)\z/ then "number"
                     when /\Aboolean\z/ then "boolean"
                     when /\Astring\z/ then "string"
                     when /\A(?:object|[a-z_]+parameters|[a-z_]+markup)\z/ then "object"
                     else type
                     end
            end
            return {type: type, range: range}.compact if type || range
          end
          type = raw.is_a?(String) ? raw.to_sym : nil
          type ? {type: type} : nil
        end

        def placeholder_value?(value)
          value.is_a?(String) && value.match?(/\A\{[A-Za-z0-9_]+\}\z/)
        end

        def validate_value_rule(name, value, rule, line)
          type = (rule[:type] || rule["type"]).to_s
          valid = case type
                  when "integer", "int" then value.is_a?(Integer)
                  when "number", "float" then value.is_a?(Numeric) && value.to_f.finite?
                  when "boolean", "bool" then value == true || value == false
                  when "array" then value.is_a?(Array)
                  when "object" then value.is_a?(Hash)
                  when "string" then value.is_a?(String)
                  else true
                  end
          raise SyntaxError.new(line, "invalid type for #{name}: expected #{type}") unless valid
          range = rule[:range] || rule["range"]
          return unless range.is_a?(Array) && range.length == 2 && value.is_a?(Numeric)
          minimum, maximum = range
          if (minimum && value < minimum) || (maximum && value > maximum)
            bounds = maximum ? "#{minimum}..#{maximum}" : "at least #{minimum}"
            raise SyntaxError.new(line, "value for #{name} is out of range (#{bounds})")
          end
        end

        def positional_names(method)
          profile = {
            "sendMessage" => %w[text parse_mode disable_notification],
            "sendPhoto" => %w[photo caption], "sendDocument" => %w[document caption],
            "sendAudio" => %w[audio caption], "sendVideo" => %w[video caption],
            "sendAnimation" => %w[animation caption], "sendVoice" => %w[voice caption],
            "sendPoll" => %w[question options], "sendLocation" => %w[latitude longitude],
            "editMessageLiveLocation" => %w[latitude longitude],
            "editMessageText" => %w[text chat_id message_id],
            "editMessageCaption" => %w[caption chat_id message_id],
            "editMessageReplyMarkup" => %w[chat_id message_id reply_markup]
          }[method]&.dup || []
          entry = @catalog.fetch(method)
          entry.fetch("required").reject { |name| name == "chat_id" }.each { |name| profile << name unless profile.include?(name) }
          profile << "chat_id" if profile.empty? && entry.fetch("required").include?("chat_id")
          entry.fetch("parameters").each do |parameter|
            name = parameter_name(parameter)
            profile << name if name && name != "chat_id" && !profile.include?(name)
          end
          profile
        end

        def parameter_name(parameter)
          return parameter.to_s if parameter.is_a?(String) || parameter.is_a?(Symbol)
          return parameter["name"].to_s if parameter.is_a?(Hash) && parameter["name"]
          return parameter[:name].to_s if parameter.is_a?(Hash) && parameter[:name]
          nil
        end

        def infer_supplied_names(method, args, names)
          return ["callback_query_id", "text", "show_alert"] if method == "answerCallbackQuery"
          return ["inline_query_id", "results"] if method == "answerInlineQuery"
          return ["media"] if method == "sendMediaGroup" && args.empty? # /album with no values is invalid below
          if method == "sendMessage"
            result = ["text"]
            args.drop(1).each do |arg|
              name = case arg.to_s.downcase
                     when "html", "markdown", "markdownv2", "html" then "parse_mode"
                     when "mute", "silent", "quiet", "unmute", "notify" then "disable_notification"
                     else arg.is_a?(Hash) ? "reply_markup" : nil
                     end
              result << name if name
            end
            return result
          end
          if method == "sendPoll"
            result = names.first(2)
            args.drop(2).each do |arg|
              name = case arg.to_s.downcase
                     when "html", "markdown", "markdownv2" then "question_parse_mode"
                     when "mute", "silent", "quiet", "unmute", "notify" then "disable_notification"
                     end
              if name && names.include?(name)
                result << name
              else
                next_name = names.find { |candidate| !result.include?(candidate) }
                result << next_name if next_name
              end
            end
            return result
          end
          if %w[sendPhoto sendDocument sendAudio sendVideo sendAnimation sendVoice].include?(method) && args.length == 2
            return [names[0], "caption"]
          end
          if method == "editMessageText" && args.length == 2 && !args[1].to_s.match?(/\A-?\d+\z/) && !args[1].to_s.start_with?("@")
            return %w[text inline_message_id]
          end
          names.first(args.length)
        end

        def media_reference?(value)
          value.is_a?(String) && (value.match?(%r{\A(?:https?://|file\(|attach://|file_id:|/|\./|\.\./)}i) || value.match?(/\A[^:\/]+\.[A-Za-z0-9]{1,8}\z/))
        end

        def validate_references
          true
        end
      end

      class Runner
        def initialize(token:, permissions: [], config: nil, schema: nil)
          @token = token
          @permissions = Array(permissions).map(&:to_s)
          @config = config
          schema_url = @config&.fetch("api_schema_url", API_SCHEMA_URL) || API_SCHEMA_URL
          @schema = schema || LL::RB::Schema.fetch(schema_url)
          raise Error, "runtime API schema is empty" if @schema.empty?
          @catalog = @schema.parser_catalog
        end

        def run(program)
          previous_deployment = Thread.current[:ll_rb_deployment_config]
          Thread.current[:ll_rb_deployment_config] = @config if @config
          bot = Bot.new(token: @token, schema: @schema)
          program.routes.each do |route|
            case route.kind
            when :reply
              bot.route(route.pattern, reply: route.value[:text], event: route.event, payload: route.payload)
            when :send_reply
              install_action_handler(bot, route) do |ctx|
                params = {"chat_id" => ctx.chat_id, "text" => ctx.expand(route.value[:text])}
                parse_mode = route.value[:modifiers].find { |item| %w[html markdown markdownv2].include?(item.downcase) }
                params["parse_mode"] = {"html" => "HTML", "markdown" => "Markdown", "markdownv2" => "MarkdownV2"}[parse_mode.downcase] if parse_mode
                notification = route.value[:modifiers].map(&:downcase).find { |item| %w[mute silent quiet unmute notify].include?(item) }
                params["disable_notification"] = %w[mute silent quiet].include?(notification) if notification
                params["protect_content"] = true if route.value[:modifiers].any? { |item| item.downcase == "protect" }
                params["link_preview_options"] = {"is_disabled" => true} if route.value[:modifiers].any? { |item| item.downcase == "preview_off" }
                params["reply_markup"] = expand_values(route.value[:reply_markup], ctx) if route.value[:reply_markup]
                response = ctx.bot.api.call("sendMessage", params)
                if route.value[:modifiers].any? { |item| item.downcase == "pin" } && response.is_a?(Hash) && response["message_id"]
                  ctx.bot.api.call("pinChatMessage", {"chat_id" => ctx.chat_id, "message_id" => response["message_id"], "disable_notification" => params["disable_notification"]}.compact)
                end
              end
            when :api
              if route.pattern == "/send" && route.value[:method] == "sendMessage"
                install_action_handler(bot, route) do |ctx|
                  params = send_message_params(route.value[:args], ctx)
                  pin = params.delete("pin")
                  response = ctx.bot.api.call("sendMessage", params)
                  if pin && response.is_a?(Hash) && response["message_id"]
                    ctx.bot.api.call("pinChatMessage", {"chat_id" => ctx.chat_id, "message_id" => response["message_id"], "disable_notification" => params["disable_notification"]}.compact)
                  end
                end
              elsif route.pattern == "/reply"
                bot.route(route.pattern, *route.value[:args])
              elsif route.event
                bot.route(route.event, *route.value[:args], event: route.event, payload: route.payload)
              else
                bot.route(route.pattern, *route.value[:args])
                bot.instance_variable_get(:@routes).last[:event] = route.event if route.event
                bot.instance_variable_get(:@routes).last[:payload] = route.payload if route.event
              end
            when :sequence
              install_action_handler(bot, route) do |ctx|
                route.value.each do |action|
                  args = expand_values(action[:args], ctx)
                  if action[:method] == "sendMessage"
                    params = {"chat_id" => ctx.chat_id, "text" => args.first}.compact
                    args.drop(1).each do |modifier|
                      case modifier.to_s.downcase
                      when "html" then params["parse_mode"] = "HTML"
                      when "markdown" then params["parse_mode"] = "Markdown"
                      when "markdownv2" then params["parse_mode"] = "MarkdownV2"
                      when "mute", "silent", "quiet" then params["disable_notification"] = true
                      when "unmute", "notify" then params["disable_notification"] = false
                      when "protect" then params["protect_content"] = true
                      when "preview_off" then params["link_preview_options"] = {"is_disabled" => true}
                      end
                    end
                    ctx.bot.api.call("sendMessage", params)
                  elsif %w[sendPhoto sendVideo sendAudio sendDocument].include?(action[:method])
                    media_key = action[:method].sub("send", "").downcase
                    params = {"chat_id" => ctx.chat_id, media_key => args.last}.compact
                    params["caption"] = args.first if args.length == 2
                    ctx.bot.api.call(action[:method], params)
                  else
                    ctx.public_send(LL::RB.ruby_api_name(action[:method]), *args)
                  end
                end
              end
            end
          end
          bot
        ensure
          Thread.current[:ll_rb_deployment_config] = previous_deployment
        end

        private

        def install_action_handler(bot, route)
          handler = proc { |ctx| yield ctx }
          if route.event
            bot.route(route.pattern, event: route.event, payload: route.payload, &handler)
          else
            bot.route(route.pattern, &handler)
          end
        end

        def expand_values(value, context)
          case value
          when String then context.expand(value)
          when Array then value.map { |item| expand_values(item, context) }
          when Hash then value.each_with_object({}) { |(key, item), out| out[key] = expand_values(item, context) }
          else value
          end
        end

        def send_message_params(args, context)
          raise ArgumentError, "/send requires quoted text" if args.empty?
          params = {"chat_id" => context.chat_id, "text" => context.expand(args.first)}.compact
          ordered_names = %w[parse_mode disable_notification] + @catalog.fetch("sendMessage").fetch("parameters").reject do |name|
            %w[chat_id text parse_mode disable_notification].include?(name)
          end
          args.drop(1).each do |value|
            case value
            when Symbol
              case value.to_s.downcase
              when "html" then params["parse_mode"] = "HTML"
              when "markdown" then params["parse_mode"] = "Markdown"
              when "markdownv2" then params["parse_mode"] = "MarkdownV2"
              when "mute", "silent", "quiet" then params["disable_notification"] = true
              when "unmute", "notify" then params["disable_notification"] = false
              when "pin" then params["pin"] = true
              end
            when true, false
              params["disable_notification"] = value
            when Hash
              params["reply_markup"] = expand_values(value, context)
            when Array
              key = value.all? { |item| item.is_a?(Hash) } ? "entities" : "reply_markup"
              params[key] = expand_values(value, context)
            else
              key = ordered_names.find { |name| !params.key?(name) }
              raise ArgumentError, "too many /send positional values" unless key
              params[key] = expand_values(value, context)
            end
          end
          params
        end
      end

    end
  end
end
