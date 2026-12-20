# frozen_string_literal: true

# Reads the points that arrived at `/v1/metrics`, without the OTLP nesting.
module MetricsPoints
  DURATION = "http.server.request.duration"

  module_function

  def labels_of(items) = items.to_h { |a| [a["key"], a["value"]["stringValue"]] }

  def points(ingest, name = nil)
    all = ingest.at("/v1/metrics").flat_map { |r| r.json["resourceMetrics"] }.flat_map do |rm|
      rm["scopeMetrics"].flat_map do |sm|
        sm["metrics"].flat_map do |m|
          kind = (%w[gauge sum histogram] & m.keys).first
          m[kind]["dataPoints"].map do |p|
            m[kind].merge(p, "name" => m["name"], "kind" => kind, "unit" => m["unit"].to_s, "scope" => sm["scope"],
                             "labels" => labels_of(p["attributes"]),
                             "resource" => labels_of(rm["resource"]["attributes"]))
          end
        end
      end
    end
    name ? all.select { |p| p["name"] == name } : all
  end

  # The measured requests: `[method, route, status, how many]`.
  def durations(ingest)
    points(ingest, DURATION).map do |p|
      p["labels"].values_at("http.request.method", "http.route", "http.response.status_code") + [p["count"]]
    end.sort_by(&:to_s)
  end
end
