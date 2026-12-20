# frozen_string_literal: true

require "uri"

module Fita
  # The project's key and the ingest address (https://fita.sh/docs/sdk, "Configuration").
  #
  # The key tells the region and the kind: `fita_<region>_sec_…` (secret, server only) and `fita_<region>_pub_…`
  # (public, for browsers and phones). The public API's key (`fita_<region>_api_…`) does not send data, and is
  # rejected here so it does not end up in the wrong place.
  #
  # The address is the region's (`https://in-br.fita.sh`) or the `host` from the configuration, which can only be
  # HTTPS. HTTP is accepted only for the machine itself (`localhost`, `127.0.0.1`, `[::1]`), in development: the key
  # goes in every request, and cannot cross the network unencrypted.
  module Keys
    # A text that does not show up in dumps: `inspect` (and with it `p`, `pp` and the message of `NoMethodError`),
    # `to_s`, YAML and Marshal do not show it. Only `reveal` returns it, at the moment of sending.
    class Secret
      def initialize(value)
        # in a function, not in an attribute: whoever walks the objects does not reach the text
        @reveal = -> { value }
      end

      def reveal = @reveal.call

      def inspect = "[redacted]"
      alias to_s inspect

      def ==(other) = other.is_a?(Secret) && other.reveal == reveal

      def marshal_dump
        raise TypeError, "a Fita key cannot be serialized"
      end
    end

    Key = Struct.new(:value, :region, :kind, keyword_init: true)

    KEY = /\Afita_([a-z]{2})_(sec|pub)_[A-Za-z0-9_-]{8,200}\z/
    API_KEY = /\Afita_[a-z]{2}_api_/
    HOSTNAME = /\A[a-z0-9.-]+\z/
    LOCAL = %w[localhost 127.0.0.1 ::1].freeze
    DEFAULT_PORTS = { "http" => 80, "https" => 443 }.freeze

    module_function

    # The parsed key, or the reason (a text) why it cannot be used.
    def parse_key(raw)
      return "no key" unless raw.is_a?(String) && !raw.strip.empty?

      value = raw.strip
      return "the public API key does not send data: use the project's ingest key" if API_KEY.match?(value)

      m = KEY.match(value)
      return "the key is not in Fita's format (fita_br_sec_… or fita_br_pub_…)" unless m

      Key.new(value: Secret.new(value), region: m[1], kind: m[2] == "sec" ? "secret" : "public")
    end

    # The ingest address, without a trailing slash, or `nil` if it is not safe.
    def safe_host(raw)
      return nil unless raw.is_a?(String)

      text = raw.strip
      return nil if text.empty? || text.match?(/[[:space:]]|[\x00-\x1f]/)

      url = URI.parse(text)
      scheme = url.scheme.to_s.downcase
      host = url.hostname.to_s.downcase
      return nil if url.userinfo || url.query || url.fragment || host.empty? || url.opaque

      local = LOCAL.include?(host)
      return nil unless scheme == "https" || (scheme == "http" && local)

      netloc =
        if host.include?(":")
          return nil unless host == "::1"

          "[::1]"
        else
          return nil unless HOSTNAME.match?(host)

          host
        end
      netloc = "#{netloc}:#{url.port}" if url.port && url.port != DEFAULT_PORTS[scheme]
      "#{scheme}://#{netloc}#{url.path}".sub(%r{/+\z}, "")
    rescue URI::Error, ArgumentError
      nil
    end

    # The address for the key's region.
    def region_host(region)
      "https://in-#{region}.fita.sh"
    end
  end
end
