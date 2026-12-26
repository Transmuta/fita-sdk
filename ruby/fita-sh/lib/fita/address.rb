# frozen_string_literal: true

module Fita
  # The address of an outgoing request: read without raising, and without what can be a secret in it.
  #
  # The query and the fragment (where tokens, emails and searches live) and the user and password of the address go away.
  # The path keeps its words and plain numbers, but not what can be a secret: on a webhook or bot host the whole path is
  # hidden, and elsewhere each segment that looks like a token, a key, an email or an id.
  Address = Struct.new(:scheme, :hostname, :port, :path) do
    # The host with the port, when it is not the scheme's own.
    def host = port ? "#{hostname}:#{port}" : hostname

    def origin = "#{scheme}://#{host}"
  end

  # Reading and cleaning.
  class Address
    PATTERN = %r{\A([a-z][a-z0-9+.-]*):(?://([^/?#\\]*)([^?#]*))?}i
    PORTS = { "http" => "80", "https" => "443" }.freeze
    AUTHORITY = /\A(\[[0-9a-f:.]+\]|[^\s:\[\]]+)(?::(\d*))?\z/i
    # the hosts that carry the secret in the path; `*.` takes the subdomains
    SECRET_HOSTS = %w[
      hooks.slack.com discord.com discordapp.com api.telegram.org webhook.office.com *.webhook.office.com outlook.office.com
    ].freeze
    MIN_MIXED = 16
    MIN_ANY = 32

    class << self
      # The `Address` of an absolute HTTP URL, or `nil`.
      def parse(url)
        scheme, authority, path = PATTERN.match(Redact.utf8(url))&.captures
        scheme = scheme&.downcase
        return nil unless PORTS.key?(scheme) && authority

        hostname, port = AUTHORITY.match(authority.rpartition("@").last)&.captures
        return nil unless hostname

        port = nil if port == "" || port == PORTS[scheme]
        new(scheme, hostname.downcase, port, path.empty? ? "/" : path)
      end

      # The URL as a step or a span carries it. Another scheme keeps only its name; what cannot be read, nothing.
      # `full_paths` keeps the path whole.
      def clean(url, full_paths: false)
        address = parse(url)
        return address.origin + clean_path(address.path, address.hostname, full_paths: full_paths) if address

        scheme = PATTERN.match(Redact.utf8(url)) && Regexp.last_match(1).downcase
        scheme && !PORTS.key?(scheme) ? "#{scheme}:" : ""
      end

      def clean_path(path, hostname, full_paths: false)
        return path if full_paths
        return path == "/" ? path : "/#{Redact::REDACTED}" if secret_host?(hostname.to_s.downcase)

        path.split("/", -1).map { |segment| secret_segment?(segment) ? Redact::REDACTED : segment }.join("/")
      end

      private

      def secret_host?(hostname)
        SECRET_HOSTS.any? { |host| host.start_with?("*.") ? hostname.end_with?(host[1..]) : hostname == host }
      end

      def secret_segment?(segment)
        segment.length >= MIN_ANY || segment.match?(/[@:]|%40/) ||
          (segment.length >= MIN_MIXED && segment.match?(/[0-9]/) && segment.match?(/[A-Za-z]/))
      end
    end
  end
end
