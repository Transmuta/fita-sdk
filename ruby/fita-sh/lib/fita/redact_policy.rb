# frozen_string_literal: true

module Fita
  # The policy: what is hidden by name.
  module Redact
    # The names of credentials, which count anywhere in the field's name (`accesstoken`).
    CREDENTIALS = %w[senha password passwd secret token apikey privatekey credential authorization cookie csrf xsrf].freeze
    # The names of personal data, which count as a whole word of the name: `card_number` and `cardNumber`, and not
    # `discard`. The last three are the ones people write together.
    PERSONAL = /\A(?:cart(?:ao|oes)|cards?|cvvs?|cpfs?|cnpjs?|creditcards?|debitcards?|cardnumbers?)\z/
    # The names of a secret parameter in a text (`?code=…`), a longer list.
    SECRET_WORD = /token|key|senha|secret|password|passwd|code|signature|sig|auth/i

    TIME = /\A[0-9]+(?:\.[0-9]+)?(?:ms|[uµμn]?s)\z/

    # The redaction policy, from the `redact` option: what a name hides, and what cannot be a secret (`true`, `false` and
    # a count of tokens, `prompt_tokens: 812`). The app has the last word: `allow` lets an exact name through,
    # credentials included, and `fields` hides every value of a name.
    class Policy
      # how many names are remembered, and up to what length
      MAX_KNOWN = 1000
      MAX_KNOWN_NAME = 100

      # `patterns`: look for documents in text. `released`: the credentials' names in `allow`, which the SDK warns about.
      attr_reader :patterns, :released

      def initialize(added:, expressions:, allowed:, patterns:, released:)
        @added = added
        @expressions = expressions
        @allowed = allowed
        @patterns = patterns
        @released = released
        @known = {}
      end

      # Does the field with this name and this value go out hidden? Without the value, or with a text, the name decides.
      def secret_name?(name, value = nil)
        return decide(name, value) unless String === name && name.length <= MAX_KNOWN_NAME

        # an app repeats the same few names in every log: what each one says is worked out once
        hidden = @known[name]
        if hidden.nil?
          @known.clear if @known.size >= MAX_KNOWN
          @known[name] = hidden = decide(name, nil)
        end
        hidden && (String === value || NilClass === value || decide(name, value))
      end

      # The same for a parameter in a text, whose value comes as text.
      def secret_param?(name, value)
        return false unless SECRET_WORD.match?(name)

        chosen = chosen(name, Redact.normalize(name))
        return chosen unless chosen.nil?

        # Ecto's time to read the rows, whose name has `code` in it
        return false if name.casecmp?("decode") && TIME.match?(value)

        !harmless?(name, Redact.bare_value(value)) { |rest| SECRET_WORD.match?(rest) }
      end

      private

      def decide(name, value)
        n = Redact.normalize(name)
        chosen = chosen(name, n)
        return chosen unless chosen.nil?

        (Redact.credential?(n) || Redact.words(name).any?(PERSONAL)) &&
          !harmless?(name, value) { |rest| Redact.credential?(rest) }
      end

      # What the app chose, or `nil` when it said nothing about the name.
      def chosen(name, normalized)
        return false if @allowed.include?(normalized)

        true if @added.any? { |item| normalized.include?(item) } || @expressions.any? { |re| Redact.safe_match?(re, name) }
      end

      # A number only counts under `tokens`, in the plural, with nothing else of a credential in the name: any other may be
      # a secret (`reset_token: 482913`).
      def harmless?(name, value)
        return true if TrueClass === value || FalseClass === value
        return false unless Integer === value || Float === value

        all = Redact.words(name)
        rest = all.reject { |word| word == "tokens" }
        rest.size < all.size && !yield(rest.join)
      end
    end

    module_function

    # The name with only letters and digits, in lowercase: `X-Api-Key` and `apiKey` become `xapikey` and `apikey`.
    def normalize(name)
      name.to_s.downcase.gsub(/[^a-z0-9]/, "")
    end

    # The words of a name: `cardNumber`, `CPFCliente` and `user.card_2` have `card`, `cpf` and `card`.
    def words(name)
      name.to_s.gsub(/([a-z])([A-Z])/, '\1 \2').gsub(/([A-Z])([A-Z][a-z])/, '\1 \2').downcase.split(/[^a-z]+/)
    end

    def credential?(normalized)
      CREDENTIALS.any? { |item| normalized.include?(item) }
    end

    def safe_match?(pattern, value)
      pattern.match?(value)
    rescue StandardError
      false
    end

    # What a value written with no quotes is: `true` and `false` (`True`, in Python), a number, or the text itself. What
    # comes after it in a sentence or closes the object (`500,`, `500}`) is not part of it.
    def bare_value(text)
      value = text[/\A.*[^,;)}\]]/m] || ""
      return value.match?(/\At/i) if value.match?(/\A(?:true|false)\z/i)

      value.match?(/\A-?\d+(?:\.\d+)?\z/) ? value.to_f : text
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
      list = ->(name) { get.call(name).then { |given| given.is_a?(Array) ? given : [] } }
      names = ->(name) { list.call(name).grep(String).concat(list.call(name).grep(Symbol).map(&:to_s)) }

      allowed = {}
      released = []
      names.call(:allow).each do |name|
        n = normalize(name)
        next if n.empty?

        allowed[n] = true
        released << name if credential?(n)
      end
      Policy.new(added: names.call(:fields).map { |r| normalize(r) }.reject(&:empty?),
                 expressions: list.call(:fields).grep(Regexp), allowed: allowed,
                 patterns: get.call(:patterns) != false, released: released)
    end
  end
end
