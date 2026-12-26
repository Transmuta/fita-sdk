# frozen_string_literal: true

module Fita
  # The requests that become neither a trace nor a point of `http.server.request.duration`: the routine nobody is behind
  # (the orchestrator's health probe, every few seconds in every pod, and the scrape of the metrics) and the GET of a
  # static file.
  class Routine
    DEFAULT_PATHS = %w[/health /healthz /ready /readyz /livez /metrics].freeze
    STATIC_EXTENSION = /\.(?:ico|png|jpg|jpeg|gif|svg|css|js|woff|woff2|ttf|eot|webp|avif)\z/
    METADATA = %w[/robots.txt /sitemap.xml /manifest.json /browserconfig.xml].freeze
    BUILD_FOLDERS = %w[/_app/immutable/ /_next/static/ /_nuxt/].freeze
    # SvelteKit's version, which the page asks for to know a new deploy is out
    BUILD_FILES = %w[/_app/version.json].freeze

    class << self
      # The list of `FITA_IGNORE_PATHS`: separated by commas, empty pieces dropped.
      def read_list(value) = value.to_s.split(",").map(&:strip).reject(&:empty?)

      # The list in force: the default one plus the app's, or none when the app keeps the routine (`trace_routine`).
      def paths(extra, keep_routine)
        return [] if keep_routine

        (DEFAULT_PATHS + extra.map { |path| normalize(path.strip) }).uniq
      end

      # Is the path one of the list, or under one of them?
      def ignored?(path, list)
        return false if list.empty? || !path.is_a?(String)

        bare = normalize(routed(path[/\A[^?#]*/]))
        list.any? { |ignored| bare == ignored || bare.start_with?("#{ignored}/") }
      end

      # Is it a GET to a static file or to a framework's build?
      def static?(method, path)
        return false unless method.is_a?(String) && method.casecmp?("GET") && path.is_a?(String)

        bare = path[/\A[^?#]*/]
        STATIC_EXTENSION.match?(bare) || METADATA.include?(bare) || BUILD_FILES.include?(bare) ||
          bare.start_with?(*BUILD_FOLDERS)
      end

      private

      # With the leading slash and without the trailing one.
      def normalize(path)
        path = "/#{path}" unless path.start_with?("/")
        path = path.sub(%r{(?<!/)/+\z}, "")
        path.empty? ? "/" : path
      end

      # The path as the server routes it: `.` and `..` resolved (escaped too) and the %-escapes decoded. Without it,
      # `/healthz/../admin` would pass for the probe, and the request to /admin would go untraced.
      def routed(path)
        return path unless path.match?(/[.%]/)

        kept = []
        segments = path.split("/", -1)
        segments.each_with_index do |segment, i|
          case segment.gsub(/%2e/i, ".")
          when "." then kept << "" if i == segments.size - 1
          when ".."
            kept.pop if kept.size > 1
            kept << "" if i == segments.size - 1
          else kept << segment
          end
        end
        resolved = kept.join("/")
        decoded = resolved.gsub(/%([0-9a-f]{2})/i) { Regexp.last_match(1).hex.chr }.dup.force_encoding(Encoding::UTF_8)
        decoded.valid_encoding? ? decoded : resolved
      rescue *Guard::INTERNAL
        path
      end
    end

    # `paths` is the list in force, and `static`, whether static files are left out.
    def initialize(paths, static)
      @paths = paths
      @static = static
    end

    # Is the request left out? Never raises.
    def ignored?(method, path)
      path = Redact.utf8(path) if path.is_a?(String)
      Routine.ignored?(path, @paths) || (@static && Routine.static?(method, path))
    rescue *Guard::INTERNAL
      false
    end
  end
end
