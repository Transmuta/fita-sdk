# frozen_string_literal: true

# The Fita SDK for Ruby (https://fita.sh/docs/sdk): logs, errors, metrics, analytics and feature flags.
#
#   require "fita"
#
#   Fita.init(service: "checkout") # the secret key comes from FITA_KEY
#
#   Fita.with_user(order.customer_id) do
#     apply_free_shipping(order) if Fita.flag("free-shipping", false)
#     Fita.info("charged", order: order.id)
#   end
#
# Standard library only: installing it brings in no third-party code. Traces live in the `fita-sh-tracing` gem
# (`Fita::Tracing`).

require_relative "fita/version"
require_relative "fita/guard"
require_relative "fita/latch"
require_relative "fita/fiber_local"
require_relative "fita/keys"
require_relative "fita/redact"
require_relative "fita/flags"
require_relative "fita/errors"
require_relative "fita/transport"
require_relative "fita/metrics"
require_relative "fita/runtime"
require_relative "fita/requests"
require_relative "fita/bridge"
require_relative "fita/service"
require_relative "fita/config"
require_relative "fita/endpoint"
require_relative "fita/lanes"
require_relative "fita/sink"
require_relative "fita/flag_rules"
require_relative "fita/meter"
require_relative "fita/scope"
require_relative "fita/fork_hook"
require_relative "fita/logger_hook"
require_relative "fita/jobs"
require_relative "fita/people"
require_relative "fita/client"
require_relative "fita/rack"

# The SDK's functions, the same as `Fita::Client`'s, on a single client for the whole app.
module Fita
  @client = Client.new

  PUBLIC = %i[
    init debug info warn error capture_error identify track metric flag variant with_user ready flush close
  ].freeze

  class << self
    # The client behind the module's functions. The tests create their own (`Fita::Client.new`).
    attr_reader :client

    PUBLIC.each do |name|
      define_method(name) { |*args, **kw, &block| @client.public_send(name, *args, **kw, &block) }
    end
  end
end

# In Rails, the Railtie hooks the rest by itself. Without Rails, none of it loads.
require_relative "fita/railtie" if defined?(Rails::Railtie)
