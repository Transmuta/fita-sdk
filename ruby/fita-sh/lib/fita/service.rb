# frozen_string_literal: true

module Fita
  # The service name, when the app does not say it (https://fita.sh/docs/sdk, "Configuration").
  #
  # The order: `service` in the code or `FITA_SERVICE`, OpenTelemetry's `OTEL_SERVICE_NAME`, the app's name and only then
  # `ruby`. The app's name is the Rails one (`Shop::Application` becomes `shop`) or, outside Rails, the `name` in the
  # `.gemspec` of the folder the app runs in or of the main script's folder. The `.gemspec` is only read as text, never
  # executed; if anything looks odd, the next one in line decides the name.
  module Service
    NAME = /\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z/
    GEMSPEC_NAME = /^\s*[a-z_]+\.name\s*=\s*(["'])([^"'\n]+)\1/
    MAX_BYTES = 64 * 1024

    module_function

    # The app's name, or `nil`.
    def discover
      rails_name || gemspec_name
    rescue StandardError
      nil
    end

    def valid(name)
      name.is_a?(String) && NAME.match?(name) ? name : nil
    end

    # The name of the Rails application.
    def rails_name
      return nil unless defined?(::Rails::Application) && ::Rails.respond_to?(:application)

      app = ::Rails.application
      return nil if app.nil?

      name =
        if app.respond_to?(:name) # Rails 7.1 on: "my-app"
          app.name
        else
          app.class.name.to_s.sub(/::Application\z/, "").gsub("::", "-").gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
        end
      valid(name.to_s)
    end

    # The `name` in the folder's only `.gemspec`.
    def gemspec_name
      dirs = [Dir.pwd]
      main = $PROGRAM_NAME
      dirs << File.dirname(File.expand_path(main)) if main.is_a?(String) && !main.empty? && File.file?(main)
      dirs.uniq.each do |dir|
        specs = Dir.glob(File.join(dir, "*.gemspec"))
        next unless specs.size == 1 && File.size(specs.first) <= MAX_BYTES

        name = valid(File.read(specs.first, MAX_BYTES, encoding: "UTF-8")[GEMSPEC_NAME, 2])
        return name if name
      end
      nil
    rescue StandardError
      nil
    end
  end
end
