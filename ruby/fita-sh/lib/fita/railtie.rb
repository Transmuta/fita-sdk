# frozen_string_literal: true

module Fita
  # Rails without configuration: after the app's initializer (`Fita.init(key: ENV["FITA_KEY"], service: "api")`), the
  # Railtie puts `Fita::Rack` at the top of the stack (with the duration of requests and the automatic user from Warden,
  # Devise and `Current.user`), hooks `Rails.logger` and semantic_logger (unless init said `logger: false`) and the jobs
  # (ActiveJob, Sidekiq, GoodJob), and subscribes to `Rails.error`, which brings the error Rails handled
  # (`Rails.error.handle`, the 500 page) and the one it reports. Without `Fita.init`, or with the SDK off (no `FITA_KEY`,
  # `FITA_ENABLED=false`), it does nothing.
  #
  # This file only loads when Rails is already loaded: the gem does not ask for Rails.
  class Railtie < ::Rails::Railtie
    # What Rails reports (Rails 7 on): an error that has already gone to Fita (the app sent it, or `Fita::Rack` saw it
    # go up) does not go again.
    class ErrorSubscriber
      # What Rails itself puts in the context (the controller, the request, the job) does not go as a field: their
      # `inspect` would take along what must not leave.
      RAILS_KEYS = %i[controller request job].freeze
      PLAIN = [String, Symbol, Numeric, TrueClass, FalseClass, NilClass, Time].freeze

      def initialize(client)
        @client = client
      end

      def report(error, handled:, severity: nil, context: {}, source: nil)
        context = {} unless context.is_a?(Hash)
        fields = {}
        context.each do |key, value|
          next if RAILS_KEYS.include?(key.to_s.to_sym) || !plain?(value, 0)

          fields[key] = value
        end
        fields["rails.severity"] = severity.to_s if severity
        fields["rails.source"] = source.to_s if source
        job = context[:job]
        if Jobs.current.nil? && job.respond_to?(:job_id) && job.respond_to?(:queue_name)
          # an error from a job that Rails saw before Fita: it carries the job's name
          Jobs.run(@client, name: job.class.name, id: job.job_id, queue: job.queue_name, mechanism: "active_job",
                            trace: false) do
            @client.capture_unhandled(error, mechanism: "rails", handled: handled, fields: fields)
          end
        else
          @client.capture_unhandled(error, mechanism: "rails", handled: handled, fields: fields)
        end
      rescue *Guard::INTERNAL
        nil
      end

      private

      def plain?(value, depth)
        return false if depth > 3

        case value
        when Hash then value.all? { |k, v| plain?(k, depth + 1) && plain?(v, depth + 1) }
        when Array then value.all? { |v| plain?(v, depth + 1) }
        when *PLAIN then true
        else false
        end
      end
    end

    # After the app's initializers, where Fita.init is, and before the middleware stack is built.
    initializer "fita.rails", after: :load_config_initializers do |app|
      Railtie.setup(app)
    end

    # Hooks Fita into the app. `false` without `Fita.init`, and the app stays as it was.
    def self.setup(app, client = Fita.client)
      return false unless client.started?

      app.config.middleware.unshift(Fita::Rack)
      client.attach_logger
      client.hook_libraries
      ::Rails.error.subscribe(ErrorSubscriber.new(client)) if ::Rails.respond_to?(:error) && ::Rails.error.respond_to?(:subscribe)
      true
    rescue *Guard::INTERNAL
      false
    end
  end
end
