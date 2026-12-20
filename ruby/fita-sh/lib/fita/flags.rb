# frozen_string_literal: true

require "digest"

module Fita
  # Evaluating a flag for a user, exactly as Fita does.
  #
  # The cases in `contract/flags.json` are computed by the API, and every SDK that decides on the server has to
  # reach the same answer. When you change any line here, run the contract.
  #
  # Bucketing is fixed: the user's bucket is the first 4 bytes of the SHA-256 of `"<flag>:<id>"`, modulo 10,000, and
  # the bucket for the split is the one of `"<flag>:split:<id>"`. Two things to watch when porting:
  #
  # - the order of the variants in the split is by UTF-8 bytes (Erlang's order), not by characters;
  # - rounding is Elixir's: halves go away from zero.
  module Flags
    module_function

    # The text as UTF-8, the way JS would do it: an invalid byte becomes U+FFFD.
    def utf8_bytes(value)
      Redact.utf8(value).b
    end

    def number?(value)
      value.is_a?(Integer) || value.is_a?(Float)
    end

    # JS's `String(n)`, which is what the API's `text/1` does with a number: 30.0 becomes "30".
    def js_number(value)
      return "0" if value.zero?
      return value.to_i.to_s if value == value.floor && value.abs < 1e21

      text = value.to_s
      sign = text.start_with?("-") ? "-" : ""
      text = text.delete_prefix("-")
      mantissa, exponent = text.split("e", 2)
      whole, fraction = mantissa.split(".", 2)
      fraction ||= ""
      digits = (whole + fraction).sub(/\A0+/, "")
      point = digits.length + exponent.to_i - fraction.length
      digits = digits.sub(/0+\z/, "")
      digits = "0" if digits.empty?
      k = digits.length
      n = point
      out =
        if n.between?(k, 21)
          digits + ("0" * (n - k))
        elsif n.positive? && n <= 21
          "#{digits[0, n]}.#{digits[n..]}"
        elsif n > -6 && n <= 0
          "0.#{"0" * -n}#{digits}"
        else
          e = n - 1
          "#{digits[0]}#{".#{digits[1..]}" if k > 1}e#{e >= 0 ? "+" : "-"}#{e.abs}"
        end
      sign + out
    end

    # A value as text, like the API's `text/1`: numbers and booleans become text; anything else, empty.
    def text(value)
      case value
      when String then value
      when true then "true"
      when false then "false"
      when Integer then value.to_s
      when Float then value.finite? ? js_number(value) : ""
      else ""
      end
    end

    # The bucket of `id` in the flag `key`, from 0 to 9999.
    def bucket(key, id)
      Digest::SHA256.digest(utf8_bytes("#{key}:#{id}")).unpack1("N") % 10_000
    end

    # Elixir's `round/1`: halves go away from zero.
    def round_away(n)
      a = n.abs
      f = a.floor
      r = a - f >= 0.5 ? f + 1 : f
      (n.negative? ? -r : r).to_i
    end

    # Does the user fall within the rule's fraction `percent`?
    def inside?(key, id, percent)
      # at 100 and above, everyone is in (with or without an id), as Fita decides
      return true if number?(percent) && percent >= 100
      return false if id == ""
      return false unless number?(percent) && percent.to_f.finite?

      bucket(key, id) < round_away(percent * 100)
    end

    # The user's variant in the split `shares` (`{variant => percentage}`), or `nil`.
    def split(key, id, shares)
      point = id == "" ? 0 : bucket("#{key}:split", id)
      entries = (shares.is_a?(Hash) ? shares : {}).filter_map do |name, pct|
        [name.to_s, pct] if number?(pct) && pct.positive?
      end
      entries.sort_by! { |name, _| utf8_bytes(name) }
      upto = 0
      entries.each do |variant, pct|
        upto += round_away(pct * 100)
        return variant if point < upto
      end
      nil
    end

    # Does the rule apply to the user in `context`? A condition with nothing to compare never applies.
    def matches?(who, context)
      return false unless who.is_a?(Hash)

      case who["kind"]
      when "everyone" then true
      when "people"
        return false unless who.key?("value")

        wanted = text(who["value"]).split(",").map(&:strip).reject(&:empty?)
        email = text(context["email"])
        wanted.include?(text(context["id"])) || (email != "" && wanted.include?(email))
      when "company"
        return false unless who.key?("value")

        company = text(who["value"])
        company != "" && text(context["company"]) == company
      when "property"
        return false unless who.key?("prop") && who.key?("op") && who.key?("value")

        properties = context["properties"]
        actual = properties.is_a?(Hash) ? text(properties[text(who["prop"])]) : ""
        who["op"] == "!=" ? actual != text(who["value"]) : actual == text(who["value"])
      when "device"
        who.key?("value") && text(context["device"]) == text(who["value"])
      when "cohort"
        return false unless who.key?("value")

        cohorts = context["cohorts"]
        listed = cohorts.is_a?(Array) ? cohorts : [cohorts].compact
        wanted = text(who["value"])
        listed.any? { |c| c.is_a?(String) && c == wanted }
      else false
      end
    end

    # The variant of the first rule that matches the user, or `nil`.
    def decide(flag, context)
      id = text(context["id"])
      key = text(flag["key"])
      rules = flag["rules"]
      (rules.is_a?(Array) ? rules : []).each do |rule|
        next unless rule.is_a?(Hash)

        who = rule["who"]
        next unless matches?(who.nil? ? {} : who, context) && inside?(key, id, rule["percent"])

        shares = rule["split"]
        variant = split(key, id, shares.nil? ? {} : shares)
        return variant unless variant.nil?
      end
      nil
    end

    # The variant and the value the user gets: `{"variant" => ..., "value" => ...}`.
    def evaluate(flag, context)
      fallback = flag["fallback"]
      variant =
        if flag["on"] == true
          decided = decide(flag, context)
          if decided.nil?
            rest = flag["rest"]
            rest.nil? ? fallback : rest
          else
            decided
          end
        else
          fallback
        end
      variants = flag["variants"].is_a?(Array) ? flag["variants"].grep(Hash) : []
      variant = fallback unless variants.any? { |v| v["key"] == variant }
      found = variants.find { |v| v["key"] == variant && !v["value"].nil? }
      value = found && found["value"]
      { "variant" => variant, "value" => value.nil? ? "" : value }
    end

    # Do this flag's rules need the cohort (which only the API knows)?
    def cites_cohort?(flag)
      flag["on"] == true && flag["rules"].is_a?(Array) &&
        flag["rules"].any? { |rule| rule.is_a?(Hash) && rule["who"].is_a?(Hash) && rule["who"]["kind"] == "cohort" }
    end

    # Does the flag have the shape `GET /v1/flags/rules` delivers?
    def flag_rules?(value)
      value.is_a?(Hash) && value["key"].is_a?(String) && value["fallback"].is_a?(String) &&
        [true, false].include?(value["on"]) && value["variants"].is_a?(Array) && value["rules"].is_a?(Array)
    end
  end
end
