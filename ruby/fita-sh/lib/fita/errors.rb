# frozen_string_literal: true

require "json"
require "rbconfig"

module Fita
  # The error in the Sentry format, which Fita's ingest reads (`POST /api/<n>/envelope/`).
  #
  # Using their protocol, rather than one of our own, is what lets the same server accept both the Sentry SDKs and
  # Fita's without two entry points.
  #
  # The stack goes from the oldest frame to the newest, and the last one is where it broke. The chain of causes
  # (`Exception#cause`, which Ruby fills in by itself when an error is raised inside a `rescue`) goes from the
  # deepest cause to the error the app saw, which comes last. No local variables and no source code: only file, line
  # and function, which is what Ruby's stack keeps. The message is `message`, not `detailed_message`, where
  # `error_highlight` puts the line of code.
  module Errors
    MAX_FRAMES = 50
    MAX_CAUSES = 5
    REPORTED = :@__fita_reported
    # "app.rb:10:in 'Order#charge'" (3.4) or "app.rb:10:in `charge'" (up to 3.3)
    BACKTRACE_LINE = /\A(.+?):(\d+)(?::in [`'](.*)')?\z/

    module_function

    # The folders of Ruby and of the gems: a frame that lives in one of them is not the app's.
    def library_roots
      roots = [RbConfig::CONFIG["rubylibdir"], RbConfig::CONFIG["rubyarchdir"]]
      roots.concat(Gem.path.map { |p| File.join(p, "gems") }) if defined?(::Gem) && Gem.respond_to?(:path)
      roots.compact.map { |r| File.expand_path(r) }.uniq.freeze
    rescue StandardError
      [].freeze
    end

    LIBRARY_ROOTS = library_roots

    # Does the file belong to the app? Fita highlights these frames.
    def in_app?(path)
      return false if path.start_with?("<") || path.start_with?("internal:")
      return false if path.include?("/gems/") || path.include?("/vendor/bundle/")

      LIBRARY_ROOTS.none? { |root| path.start_with?("#{root}/") }
    end

    # One stack frame, in the Sentry format.
    def frame(path, lineno, label)
      entry = { "filename" => path, "function" => label || "?", "lineno" => lineno, "in_app" => in_app?(path) }
      entry["abs_path"] = File.expand_path(path) unless path.start_with?("<", "internal:")
      entry
    rescue StandardError
      entry
    end

    # The stack frames, from oldest to newest, at most the 50 closest to the error.
    def frames(error)
      locations = error.backtrace_locations
      out =
        if locations
          locations.first(MAX_FRAMES).map { |l| frame(Redact.utf8(l.path.to_s), l.lineno, l.label && Redact.utf8(l.label)) }
        else
          (error.backtrace || []).first(MAX_FRAMES).filter_map do |line|
            m = BACKTRACE_LINE.match(Redact.utf8(line))
            frame(m[1], m[2].to_i, m[3]) if m
          end
        end
      out.reverse
    rescue StandardError
      []
    end

    # Does the error bring down the process or the request? The app's `exit` and signals are not errors.
    def crash?(error)
      Exception === error && !(SystemExit === error || SignalException === error)
    end

    # Has the error already gone to Fita? The mark stays on the error itself, for whoever sees it again further up.
    # The event's id, or `nil`.
    def reported_id(error)
      error.instance_variable_get(REPORTED) if Exception === error
    end

    def mark_reported(error, id)
      error.instance_variable_set(REPORTED, id) if Exception === error
    rescue *Guard::INTERNAL
      nil # an error frozen by the app stays without the mark
    end

    # The error's message, without what `ErrorDetails` leaves out of it. The app may have redefined `message`: if it breaks,
    # the class goes instead.
    def message_of(error)
      ErrorDetails.without_rows(Redact.utf8(error.message), error)
    rescue *Guard::INTERNAL
      "<#{Redact.class_name(error)}>"
    end

    # The error's class, or `Error` when it has no name.
    def type_of(error)
      name = error.class.name
      name.nil? || name.empty? ? "Error" : name
    rescue StandardError
      "Error"
    end

    # The stack as text, the way Ruby writes it, but without the line of code that `error_highlight` adds to the
    # message.
    def stack_text(error)
      message = message_of(error)
      lines = [message.empty? ? type_of(error) : "#{type_of(error)}: #{message}"]
      frames(error).reverse_each { |f| lines << "\tfrom #{f["filename"]}:#{f["lineno"]}:in '#{f["function"]}'" }
      lines.join("\n")
    end

    # The error as a log's field: what it is, its details, what caused it and the errors inside.
    def field(error)
      out = { "name" => type_of(error), "message" => message_of(error), "stack" => stack_text(error) }
      out.merge!(ErrorDetails.own(error))
      cause = cause_of(error)
      inner = ErrorDetails.inner(error)
      out["cause"] = cause if cause
      out["errors"] = inner unless inner.empty?
      out
    end

    # One link of the chain, in the Sentry format.
    def one(error, policy)
      if Exception === error
        value = { "type" => type_of(error), "value" => message_of(error) }
        value["value"] = inner_messages(error) if value["value"].empty?
        stack = frames(error)
        value["stacktrace"] = { "frames" => stack } unless stack.empty?
        return value
      end
      # `capture_error("text")` and the like: no stack, with the value as the message
      message =
        if String === error
          Redact.utf8(error)
        else
          begin
            dumps(Redact.redact(error, policy))
          rescue StandardError
            Redact.text_of(error)
          end
        end
      { "type" => "Error", "value" => message }
    end

    # The messages inside an error that gathers several and has none of its own.
    def inner_messages(error)
      ErrorDetails.inner(error).map { |inner| message_of(inner) }.uniq.reject(&:empty?).first(3).join("; ")
    end

    # The error's chain, from the deepest cause up to the error, in Sentry's `exception.values` format. The errors inside
    # one that gathers several come right before it.
    def exception_values(error, policy = Redact.make_policy)
      return [{ "type" => "Error", "value" => "No error was given (nil)" }] if NilClass === error

      chain = []
      seen = {}.compare_by_identity
      current = error
      MAX_CAUSES.times do
        break if NilClass === current || seen.key?(current) || chain.size >= ErrorDetails::MAX_ERRORS

        seen[current] = true
        chain << one(current, policy)
        (Exception === current ? ErrorDetails.inner(current) : []).each do |inner|
          next if seen.key?(inner) || chain.size >= ErrorDetails::MAX_ERRORS

          seen[inner] = true
          chain << one(inner, policy)
        end
        current = cause_of(current)
      end
      chain.reverse
    end

    def cause_of(error)
      Exception === error ? error.cause : nil
    rescue *Guard::INTERNAL
      nil # the app may have redefined `cause`: the error goes without it
    end

    # An event id: 32 hexadecimal digits, as Sentry requires.
    def event_id
      Random.urandom(16).unpack1("H*")
    end

    # Compact JSON, like `JSON.stringify`: no spaces, with accents and emoji in UTF-8. Text with a byte that is not
    # UTF-8, in a place that does not go through redaction (the name of a span), goes out with U+FFFD: Fita would
    # reject the request, and the generator raises. Only what fails pays for the copy.
    def dumps(value)
      JSON.generate(value)
    rescue JSON::GeneratorError, EncodingError
      JSON.generate(valid(value))
    end

    # A copy of the value with every text in valid UTF-8.
    def valid(value)
      case value
      when String then Redact.utf8(value)
      when Hash then value.to_h { |k, v| [k.is_a?(String) ? Redact.utf8(k) : k, valid(v)] }
      when Array then value.map { |v| valid(v) }
      else value
      end
    end

    # The Sentry envelope with one event: header, item header and the event, one per line. `length` is the size of
    # the event in UTF-8 bytes.
    def envelope(event, sdk)
      body = dumps(event)
      header = dumps({ "event_id" => event["event_id"], "sent_at" => Redact.time_text(Time.now), "sdk" => sdk })
      item = dumps({ "type" => "event", "length" => body.bytesize })
      "#{header}\n#{item}\n#{body}\n"
    end
  end
end
