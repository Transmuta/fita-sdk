# frozen_string_literal: true

module Fita
  # What never leaves the app (https://fita.sh/docs/sdk, "What never leaves the app").
  #
  # Every log, error, event and span goes through here before entering the queue. Two layers:
  #
  # - **always hidden**, with no option to turn it off: password, secret, token, API key, private key, credential,
  #   `authorization`, cookie and CSRF, by field name; and, in any text, `Bearer …`, a JWT, the value of a URL parameter
  #   with a secret's name (`?token=…`) and the hidden-name field of an object the app turned into text
  #   (`"login #{body}"`, a JSON, an `inspect`);
  # - **hidden by default, your choice**: CPF, CNPJ, card and CVV, by field name and by format in any text (a card number
  #   that passes Luhn, a CPF or CNPJ with the right check digits). `allow` lets an exact name through, and
  #   `patterns: false` turns off the search by format.
  #
  # Field names go through the same text search, and are compared ignoring case, `-` and `_` (`accessToken`, `X-Api-Key`,
  # `user_password`). Size has limits too: text up to 32,768 characters, 10 levels, 200 fields per object and 100 items
  # per list. In a log, the 200 are the app's fields: the SDK's own are never cut. The rules are the ones in
  # `contract/redact.json`.
  module Redact
    REDACTED = "[redacted]"

    # The names that never leave: no option removes one of them.
    ALWAYS = %w[senha password passwd secret token apikey privatekey credential authorization cookie csrf xsrf].freeze
    # The names hidden by default, which you can release with `allow`.
    BY_DEFAULT = %w[cartao card cvv cpf cnpj].freeze

    MAX_STRING = 32 * 1024
    MAX_DEPTH = 10
    MAX_KEYS = 200
    MAX_ITEMS = 100
    MAX_SECRETS = 50

    # Runs of 11 to 19 digits, with a dot, dash, slash or space between them, that touch neither an ASCII letter nor a
    # digit on either side: the release's SHA, a UUID and a hexadecimal id are not documents. The cost: a CPF glued to
    # letters ("CPF52998224725") is not found in text (a field with a sensitive name is still hidden by its name).
    DIGIT_RUN = %r{(\A|[^0-9A-Za-z])([0-9](?:[ ./-]?[0-9]){10,18})(?![0-9A-Za-z])}
    # A URL parameter: after ?, &, ; or a space, or at the start of the text. The start matters: OpenTelemetry records the
    # query without the ? (url.query = "token=…&id=7"), and a log writes "token=abc". The expression matches only the name
    # and the equals sign, and the secret word is searched for in the name, in `hide_params`: with the word inside the
    # expression, a URL with "key" repeated and no equals sign would make the search backtrack at every letter. The second
    # group is what the object search has already redacted, and stays: the quoted value, or the whole `[redacted]`.
    PARAM = /(?:\A|[?&;[:space:]])([a-z0-9_-]*+)=(?=(\\*+["']|(?-i:\[redacted\])(?=[,}\])"'[:space:]&#]|\z))?)/i
    SECRET_WORD = /token|key|senha|secret|password|passwd|code|signature|sig|auth/i
    PARAM_END = /[&#[:space:]"']/
    # `Bearer <token>`: 8 or more token characters. Something short with only letters is a word ("Bearer authentication
    # failed"), and stays.
    BEARER = %r{(\A|[^a-z0-9])(bearer[ \t]++)([a-z0-9._~+/=-]{8,}+)}i
    WORD = /\A[a-z]{1,19}\.?\z/i
    # A JWT on its own. What comes before it cannot be from its alphabet: otherwise, a repeated "eyJ" would restart the
    # search every three letters.
    JWT = /(\A|[^A-Za-z0-9_-])eyJ[A-Za-z0-9_-]++\.eyJ[A-Za-z0-9_-]++\.[A-Za-z0-9_-]*+/

    # The object inside a text, by the `objects_about` rule of the contract: the name, what closes it (the quote, with the
    # backslashes of a JSON inside another, or the `]` of print_r), and the separator, which does not count when followed
    # by another one (`Token::create`, `token == x`). With `(?<!…)`, the search only starts at the beginning of a name, and
    # never backtracks.
    NAMED = /(?<![A-Za-z0-9_-])([A-Za-z0-9_-]++)(?:(\\*+["'])|(\]))?+ *+(=>|:|=(?!>))(?![:=])( *+)(?=(\\*+["'])?)/
    # what opens, what closes and the quote, inside which brackets do not count. The `(?<!…)` reads each run of backslashes
    # only once
    NESTED = /([{\[])|([}\]])|(?<!\\)\\*+["']/
    # where the unquoted value ends: after `[name] =>`, at the end of the line; with a quoted name or a colon with no space
    # after it, also at a space; in the others, at the `)`
    LINE_END = /[\r\n]/
    WORD_END = /[,}\] \r\n]/
    ITEM_END = /[,}\])\r\n]/
    # what comes before a field's name
    OPENING = "{[(,".bytes.freeze
    SPACE = " ".ord
    BACKSLASH = "\\".ord

    # What the SDK itself puts in a log. Not an app field, so the field limit neither counts nor cuts it.
    LOG_OWN = %w[dt level message service env release user_id trace_id span_id logger].freeze

    MISSING = Object.new.freeze

    # The redaction policy: which names are secrets, whether to look for documents in text, and what `allow` tried to
    # release and could not.
    class Policy
      attr_reader :patterns, :refused

      def initialize(added:, expressions:, allowed:, patterns:, refused:)
        @added = added
        @expressions = expressions
        @allowed = allowed
        @patterns = patterns
        @refused = refused
      end

      # Does the field with this name go out hidden?
      def secret_name?(name)
        n = Redact.normalize(name)
        return true if Redact.always?(n)
        return false if @allowed.include?(n)

        BY_DEFAULT.any? { |item| n.include?(item) } ||
          @added.any? { |item| n.include?(item) } ||
          @expressions.any? { |re| Redact.safe_match?(re, name) }
      end
    end

    module_function

    # The name with only letters and digits, in lowercase: `X-Api-Key` and `apiKey` become `xapikey` and `apikey`.
    def normalize(name)
      name.to_s.downcase.gsub(/[^a-z0-9]/, "")
    end

    def always?(normalized)
      ALWAYS.any? { |item| normalized.include?(item) }
    end

    def safe_match?(pattern, value)
      pattern.match?(value)
    rescue StandardError
      false
    end

    # The policy from the `redact` option: a list of fields, or the hash `{fields: [...], allow: [...], patterns: bool}`.
    # A field is a text (the name contains it) or an expression (`Regexp`).
    def make_policy(option = nil)
      o =
        case option
        when Array then { fields: option }
        when Hash then option
        else {}
        end
      get = ->(name) { o.key?(name) ? o[name] : o[name.to_s] }
      extra = get.call(:fields)
      extra = [] unless extra.is_a?(Array)
      added = extra.grep(String).map { |r| normalize(r) }.reject(&:empty?)
      expressions = extra.grep(Regexp)

      allowed = {}
      refused = []
      allow = get.call(:allow)
      (allow.is_a?(Array) ? allow : []).each do |name|
        next unless name.is_a?(String) || name.is_a?(Symbol)

        n = normalize(name)
        next if n.empty?

        if always?(n)
          refused << name.to_s
        else
          allowed[n] = true
        end
      end
      Policy.new(added: added, expressions: expressions, allowed: allowed, patterns: get.call(:patterns) != false,
                 refused: refused)
    end

    # The card's check digit.
    def luhn?(digits)
      total = 0
      digits.reverse.each_char.with_index do |ch, i|
        d = ch.ord - 48
        if i.odd?
          d *= 2
          d -= 9 if d > 9
        end
        total += d
      end
      (total % 10).zero?
    end

    # The two check digits of a CPF. A repeated one (111.111.111-11) passes the arithmetic, and is not a CPF.
    def cpf?(d)
      return false if d == d[0] * 11

      check = lambda do |size|
        total = (0...size).sum { |i| (d[i].ord - 48) * (size + 1 - i) }
        r = (total * 10) % 11
        (r == 10 ? 0 : r) == d[size].ord - 48
      end
      check.call(9) && check.call(10)
    end

    CNPJ_WEIGHTS = {
      12 => [5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2].freeze,
      13 => [6, 5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2].freeze
    }.freeze

    # The two check digits of a CNPJ.
    def cnpj?(d)
      return false if d == d[0] * 14

      check = lambda do |size|
        weights = CNPJ_WEIGHTS.fetch(size)
        total = (0...size).sum { |i| (d[i].ord - 48) * weights[i] }
        r = total % 11
        (r < 2 ? 0 : 11 - r) == d[size].ord - 48
      end
      check.call(12) && check.call(13)
    end

    # The run of digits hidden, if it is a document or a card, or `whole`, as it came.
    def document(before, run, whole)
      digits = run.delete("^0-9")
      n = digits.length
      secret =
        (n == 11 && cpf?(digits)) ||
        (n == 14 && cnpj?(digits)) ||
        # all-equal digits (a zeroed UUID) pass Luhn, and are not a card
        (n.between?(13, 19) && digits.chars.uniq.size > 1 && luhn?(digits))
      secret ? before + REDACTED : whole
    end

    # The text with the value of every parameter that has a secret's name hidden. Positions are in bytes: in characters,
    # each one would cost a whole pass over text with accents.
    def hide_params(text)
      out = nil
      start = position = 0
      while (position = text.byteindex(PARAM, position))
        found = Regexp.last_match
        position = found.byteoffset(0)[1]
        next if found[2] || !SECRET_WORD.match?(found[1])

        out = (out || +"") << text.byteslice(start, position - start) << REDACTED
        # the separator of the next one is not part of the value
        start = position = text.byteindex(PARAM_END, position) || text.bytesize
      end
      out ? out << text.byteslice(start, text.bytesize - start) : text
    end

    # The text without the values of the hidden-name fields of an object that became text: a JSON, an `inspect`, another
    # language's dump. In a single pass, which skips what it has already hidden. Positions are in bytes, as in
    # `hide_params`.
    def hide_objects(text, policy)
      out = nil
      last = position = 0
      while (start = text.byteindex(NAMED, position))
        found = Regexp.last_match
        position = found.byteoffset(0)[1]
        next unless field?(text, found, start, position) && policy.secret_name?(found[1])

        mark = found[6]
        finish = value_end(text, position, found)
        next if finish == position

        out = (out || +"") << text.byteslice(last, position - last) << mark.to_s << REDACTED
        out << mark if mark && finish
        # what does not close (text that was cut) is hidden to the end
        last = position = finish || text.bytesize
      end
      out ? out << text.byteslice(last, text.bytesize - last) : text
    end

    # Is the name found a field's? With nothing to say so, it is prose: "the token: expired yesterday".
    def field?(text, found, start, position)
      _, _, closing, bracket, separator, spaces, mark = found.to_a
      before = start.positive? ? text.getbyte(start - 1) : nil
      return before == "[".ord && separator == "=>" if bracket
      return before == closing.getbyte(-1) if closing
      return true if mark || OPENING.include?(before)
      return true if before == SPACE && start > 1 && OPENING.include?(text.getbyte(start - 2))

      glued?(text, separator, spaces, position)
    end

    # `name:value`, the way Go writes a map. With a space after it, it may be prose, and `token://` is a URL.
    def glued?(text, separator, spaces, position)
      separator == ":" && spaces.empty? && text.byteslice(position, 2) != "//"
    end

    # Where the value that starts at `position` ends, or `nil` if it does not close (the text was cut).
    def value_end(text, position, found)
      _, _, closing, bracket, separator, spaces, mark = found.to_a
      return quoted_end(text, position + mark.bytesize, mark) if mark
      return nested_end(text, position) if [123, 91].include?(text.getbyte(position)) # { and [

      stop =
        if bracket then LINE_END
        elsif closing || glued?(text, separator, spaces, position) then WORD_END
        else ITEM_END
        end
      finish = text.byteindex(stop, position) || text.bytesize
      # trailing spaces are not part of the value: `Login { Senha = s3 }`
      finish -= 1 while finish > position && text.getbyte(finish - 1) == SPACE
      finish
    end

    # The end of the quoted text that starts at `position`: after the same quote preceded by the same backslashes.
    def quoted_end(text, position, mark)
      while (found = text.byteindex(mark[-1], position))
        slashes = found
        slashes -= 1 while slashes > position && text.getbyte(slashes - 1) == BACKSLASH
        return found + 1 if found - slashes == mark.bytesize - 1

        position = found + 1
      end
    end

    # The end of the list or object that opens at `position`.
    def nested_end(text, position)
      depth = 0
      while position && text.byteindex(NESTED, position)
        found = Regexp.last_match
        position = found.byteoffset(0)[1]
        if found[1]
          depth += 1
        elsif found[2]
          depth -= 1
          return position if depth.zero?
        else
          position = quoted_end(text, position, found[0])
        end
      end
    end

    # The text without credentials (`Bearer`, the JWT, an object's field and a parameter with a secret's name), always, and
    # without cards, CPF and CNPJ when `patterns` is on. Order matters: a document replaced in the middle of a JWT would
    # break it apart, and in `authorization=Bearer abc` the field and the parameter only go up to the space.
    def redact_text(value, policy)
      out = utf8(value)
      out = "#{out[0, MAX_STRING]}…" if out.length > MAX_STRING
      if out.match?(/bearer/i)
        out = out.gsub(BEARER) do |all|
          m = Regexp.last_match
          WORD.match?(m[3]) ? all : "#{m[1]}#{m[2]}#{REDACTED}"
        end
      end
      out = out.gsub(JWT) { "#{Regexp.last_match(1)}#{REDACTED}" } if out.include?("eyJ")
      out = hide_objects(out, policy) if out.match?(/[:=]/)
      if policy.patterns && out.match?(/[0-9]/)
        out = out.gsub(DIGIT_RUN) { |all| document(Regexp.last_match(1), Regexp.last_match(2), all) }
      end
      out.include?("=") ? hide_params(out) : out
    end

    # The text in valid UTF-8: JSON would reject anything else. A byte that is not UTF-8 becomes U+FFFD.
    def utf8(value)
      s = value.to_s
      if s.encoding == Encoding::UTF_8
        s.valid_encoding? ? s : s.scrub("�")
      elsif [Encoding::BINARY, Encoding::US_ASCII].include?(s.encoding)
        s.dup.force_encoding(Encoding::UTF_8).scrub("�")
      else
        s.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: "�")
      end
    rescue StandardError
      ""
    end

    # The text of one of the app's objects, or `<Class>` when its `to_s` breaks.
    def text_of(value)
      utf8(value.to_s)
    rescue *Guard::INTERNAL
      "<#{class_name(value)}>"
    end

    # The text of what the app passed as the message. Hashes and lists stay as Ruby writes them, with the hidden-name values
    # already replaced: as text, a name with a space and a value with a comma can no longer be found.
    def message_text(value, policy)
      return value if String === value

      text_of(hide_fields(value, 0, policy, {}.compare_by_identity))
    rescue *Guard::INTERNAL
      text_of(value)
    end

    def hide_fields(value, depth, policy, open)
      return value unless Hash === value || Array === value
      return "[…]" if depth >= MAX_DEPTH
      return "[circular]" if open.key?(value)

      open[value] = true
      clean =
        if Array === value
          value.map { |item| hide_fields(item, depth + 1, policy, open) }
        else
          value.to_h do |name, item|
            secret = policy.secret_name?(String === name ? name : text_of(name))
            [name, secret ? REDACTED : hide_fields(item, depth + 1, policy, open)]
          end
        end
      open.delete(value)
      clean
    end

    # The name of the class, without calling anything on the object: it may have redefined `class`, or not even have it.
    def class_name(value)
      Kernel.instance_method(:class).bind_call(value).name || "object"
    rescue StandardError
      "object"
    end

    # The date and time as Fita reads them: in UTC, with milliseconds.
    def time_text(t)
      t.getutc.strftime("%Y-%m-%dT%H:%M:%S.%LZ")
    end

    # The ids the SDK itself sets (the trace's and the error event's) go through untouched, if they have the exact shape of
    # an id: 32 or 16 lowercase hexadecimal digits. With any other shape (whatever the app or before_send put there),
    # redaction applies as usual.
    TRACE_ID = /\A[0-9a-f]{32}\z/
    SPAN_ID = /\A[0-9a-f]{16}\z/
    IDS = {
      "log" => { %w[trace_id] => TRACE_ID, %w[span_id] => SPAN_ID },
      "error" => { %w[event_id] => TRACE_ID, %w[contexts trace trace_id] => TRACE_ID,
                   %w[contexts trace span_id] => SPAN_ID }
    }.freeze

    # The data of an item (`type`: "log", "error", "event"…) redacted, with the SDK's ids untouched.
    def redact_item(type, data, policy)
      log = type.to_s == "log"
      clean = log ? walk_entries(within_ceiling(data), 0, policy, {}.compare_by_identity) : redact(data, policy)
      if log && clean.is_a?(Hash) && clean["message"].is_a?(String)
        clean["message"] = scrub_message(clean["message"], data, policy)
      end
      (IDS[type.to_s] || {}).each do |path, shape|
        value = dig_string(data, path)
        next unless value && shape.match?(value)

        parent = path.size == 1 ? clean : clean.dig(*path[0..-2])
        parent[path.last] = value if parent.is_a?(Hash) && parent.key?(path.last)
      end
      clean
    rescue StandardError
      clean
    end

    # The log with the app's first `MAX_KEYS` fields, and with all of the SDK's.
    def within_ceiling(data)
      return data if data.size <= MAX_KEYS

      left = MAX_KEYS
      data.select do |name, _|
        name = name.to_s
        LOG_OWN.include?(name) || name.start_with?("flag.") || (left -= 1) >= 0
      end
    end

    # A message built with the value of a field that has a sensitive name (`"login #{senha}"` with the field `senha`,
    # semantic_logger's payload, a Hash with `message` in `Logger`): the part that came from the field also goes out as
    # `[redacted]`, just like the field. A short value (up to 3 characters) is only replaced when it does not touch a letter
    # or a digit, so as not to chop up the whole message.
    def scrub_message(message, data, policy)
      values = []
      collect_secrets(data, policy, values, 0, false)
      values.uniq.sort_by { |v| -v.length }.each do |v|
        message =
          if v.length >= 4
            message.gsub(v, REDACTED)
          else
            message.gsub(/(?<![[:alnum:]])#{Regexp.escape(v)}(?![[:alnum:]])/, REDACTED)
          end
      end
      message
    rescue StandardError
      message
    end

    # Gathers in `out` the values that are under a secret's name.
    def collect_secrets(value, policy, out, depth, secret)
      return if depth > MAX_DEPTH || out.size >= MAX_SECRETS

      case value
      when Hash
        value.first(MAX_KEYS).each do |k, v|
          key = k.is_a?(String) ? k : text_of(k)
          next if depth.zero? && key == "message"

          collect_secrets(v, policy, out, depth + 1, secret || policy.secret_name?(key))
        end
      when Array then value.first(MAX_ITEMS).each { |v| collect_secrets(v, policy, out, depth + 1, secret) }
      when String, Symbol, Integer, Float
        text = value.to_s
        out << text if secret && !text.empty? && text.length <= MAX_STRING
      end
    end

    def dig_string(data, path)
      value = path.reduce(data) { |node, key| node.is_a?(Hash) ? node[key] : nil }
      value.is_a?(String) ? value : nil
    end

    # A copy of the value that can become JSON, already without what cannot leave. Never raises: what cannot be read (a
    # `to_s` that raises, a cycle, an odd type) becomes text or disappears.
    def redact(value, policy)
      seen = {}.compare_by_identity
      result = walk(value, 0, policy, seen)
      result.equal?(MISSING) ? nil : result
    end

    # The redacted value, or `MISSING` for what disappears. What cannot be read becomes `[unreadable]`, only in its place.
    def walk(v, depth, policy, seen)
      case v
      when nil, true, false, Integer then return v
      when Float then return v.finite? ? v : v.to_s
      when String then return redact_text(v, policy)
      when Symbol then return redact_text(v.to_s, policy)
      when Proc, Method, UnboundMethod then return MISSING
      end
      return "[…]" if depth >= MAX_DEPTH
      return "[circular]" if seen.key?(v)

      seen[v] = true
      begin
        walk_object(v, depth, policy, seen)
      rescue *Guard::INTERNAL
        "[unreadable]"
      ensure
        seen.delete(v)
      end
    end

    def walk_object(v, depth, policy, seen)
      case v
      when Time then time_text(v)
      when Exception
        walk({ "name" => class_name(v), "message" => Errors.message_of(v), "stack" => Errors.stack_text(v) }, depth,
             policy, seen)
      when Array then walk_list(v.first(MAX_ITEMS), depth, policy, seen)
      when Hash then walk_entries(v.first(MAX_KEYS), depth, policy, seen)
      when Struct then walk_entries(v.to_h.first(MAX_KEYS), depth, policy, seen)
      else
        if defined?(::Date) && ::Date === v
          v.iso8601
        elsif defined?(::Set) && ::Set === v
          walk_list(v.first(MAX_ITEMS), depth, policy, seen)
        elsif defined?(::Data) && ::Data === v && v.respond_to?(:to_h)
          walk_entries(v.to_h.first(MAX_KEYS), depth, policy, seen)
        else
          redact_text(text_of(v), policy)
        end
      end
    end

    def walk_list(items, depth, policy, seen)
      items.map do |item|
        clean = walk(item, depth + 1, policy, seen)
        clean.equal?(MISSING) ? nil : clean
      end
    end

    def walk_entries(entries, depth, policy, seen)
      out = {}
      entries.each do |k, val|
        key = k.is_a?(String) ? utf8(k) : text_of(k)
        clean = policy.secret_name?(key) ? REDACTED : walk(val, depth + 1, policy, seen)
        # the name is the app's text as much as the value is
        out[redact_text(key, policy)] = clean unless clean.equal?(MISSING)
      end
      out
    end
  end
end
