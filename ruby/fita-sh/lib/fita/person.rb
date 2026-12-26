# frozen_string_literal: true

module Fita
  # Who the user is, as the app says it (`with_user`, `identify`), and the two things made of it: what decides a flag
  # (`context_of`) and what `identify` sends to be kept (`kept`). The properties only decide flags; the ones the app names
  # in `keep_properties` are also kept, because a free field can hold what nobody meant to store.
  module Person
    # what an app where nobody signed in writes by accident
    NOBODY = ["", "undefined", "null", "NaN"].freeze
    TEXTS = %w[email name company device].freeze

    module_function

    # A user's id as text, or `""` for nobody: `with_user(current_user&.id)` without a sign-in must not put every visitor
    # in one user. The object belongs to the app, and can be any object, even one that raises on `nil?`. One with no text
    # of its own (`#<User:0x…>`) is nobody: it would be a new user on every request.
    def id_text(id)
      text = NilClass === id ? "" : id.to_s
      return "" unless String === text

      text = Redact.utf8(text)
      NOBODY.include?(text.strip) || text.start_with?("#<") ? "" : text
    rescue *Guard::INTERNAL
      ""
    end

    # The traits the app gave, with text names, without what does not serve.
    def read(traits)
      return {} unless Hash === traits

      given = traits.transform_keys { |key| Redact.text_of(key) }
      out = {}
      TEXTS.each do |name|
        text = plain_text(given[name])
        out[name] = text unless text.empty?
      end
      properties = properties(given["properties"])
      out["properties"] = properties if properties
      out
    rescue *Guard::INTERNAL
      {}
    end

    # Adds to who the user already was what `identify` said: the new properties join the ones of `with_user`.
    def merge(user, known)
      properties = (user["properties"] || {}).merge(known["properties"] || {})
      user.merge!(known)
      user["properties"] = properties unless properties.empty?
    end

    # What a flag is decided with. `device` is the request's, for when the app did not say one.
    def context_of(user, device = nil)
      context = user ? user.slice("id", "email", "company", "properties", "device") : {}
      context.delete("properties") if context["properties"] && context["properties"].empty?
      context["device"] ||= device if device
      context
    end

    # The `traits` of the `identify` event: the properties, only those the app chose to keep.
    def kept(traits, keep)
      out = traits.slice("email", "company")
      properties = (traits["properties"] || {}).slice(*keep)
      out["properties"] = properties unless properties.empty?
      out
    end

    def plain_text(value)
      case value
      when String then Redact.utf8(value)
      when Symbol, Integer then value.to_s
      else ""
      end
    end

    # The properties that are a text, a number or a boolean; the others are left out.
    def properties(given)
      return nil unless Hash === given

      given.each_with_object({}) do |(name, value), out|
        clean =
          case value
          when String then Redact.utf8(value)
          when Symbol then value.to_s
          when true, false, Integer then value
          when Numeric then finite(value)
          end
        out[Redact.text_of(name)] = clean unless clean.nil?
      end
    end

    def finite(value)
      number = Float(value, exception: false)
      number if number&.finite?
    end
  end
end
