# frozen_string_literal: true

module Fita
  # Which addresses the `traceparent` goes to in the app's outgoing calls (`trace_propagation_targets`). None by default:
  # the trace's id does not leak to another company's service. The call becomes a span all the same.
  #
  # Each target is an exact host (`api.example.com`, or with its port, `localhost:3001`), the subdomains of one
  # (`*.example.com`), the beginning of a URL (`https://api.example.com/v2`, which matches `/v2/orders`, but not `/v2x` or
  # `api.example.com.other.site`), a regular expression over the whole URL, or `*`, every address.
  module Targets
    WARNING = "trace_propagation_targets must be a list of hosts, *.domain, beginnings of a URL or regular expressions: " \
              "what is not one was left out."

    module_function

    # The option (a list) or the environment variable (separated by commas). The block receives the warning.
    def read(input)
      return [] if input.nil?

      list = input.is_a?(String) ? input.split(",") : input
      list = [nil] unless list.is_a?(Array)
      yield WARNING unless list.all? { |target| target.is_a?(String) || target.is_a?(Regexp) }
      list.filter_map do |target|
        case target
        when Regexp then target
        when String then target.strip.downcase.then { |text| text unless text.empty? }
        end
      end
    end

    # Does the `traceparent` go to this URL?
    def include?(url, targets)
      return false if targets.empty? || !url.is_a?(String)

      address = Address.parse(url)
      !address.nil? && targets.any? { |target| match?(target, url, address) }
    rescue *Guard::INTERNAL
      false
    end

    def match?(target, url, address)
      return Redact.safe_match?(target, url) if target.is_a?(Regexp)
      return true if target == "*"
      return address.hostname.end_with?(target[1..]) if target.start_with?("*.")
      return target == address.hostname || target == address.host unless target.include?("://")

      lower = url.downcase
      return false unless lower.start_with?(target)

      rest = lower[target.length]
      rest.nil? || target.end_with?("/") || "/?#".include?(rest)
    end
  end
end
