using System;
using System.Collections.Generic;
using System.Linq;

namespace FitaSh;

/// <summary>
/// A client's metrics, from the aggregator to the queue: every minute, on <c>Flush</c> and at the end, it
/// closes the period and sends one point per series.
/// </summary>
internal sealed class MetricsSender
{
    private const int PointsPerItem = 500;
    private readonly Config _config;
    private readonly Guard _guard;
    private readonly Lane _lane;
    private readonly TimeSpan _interval;
    private readonly Aggregator _metrics;
    private readonly RuntimeMetrics? _runtime;
    private readonly Repeating _periods;
    private readonly object _lock = new();
    private DateTimeOffset _periodStart = DateTimeOffset.UtcNow;
    private bool _lastRead;

    public MetricsSender(Config c, Guard guard, Lane lane, TimeSpan interval)
    {
        _config = c;
        _guard = guard;
        _lane = lane;
        _interval = interval;
        _periods = new Repeating("fita-metrics", () =>
        {
            guard.Run("metrics", () => Send(true));
            return interval;
        });
        _metrics = new Aggregator(c.Policy, guard.Warn);
        MeasuresRequests = c.Metrics == MetricsMode.All;
        // in a function, the process freezes between calls, and its numbers say nothing
        if (c.Metrics != MetricsMode.All || c.Serverless) return;
        try
        {
            _runtime = new RuntimeMetrics(_metrics);
        }
        catch (Exception error)
        {
            guard.Warn("internal:metrics", "the process metrics did not start, the app carries on: " + error.Message);
        }
    }

    /// <summary>Whether the request ones are on.</summary>
    public bool MeasuresRequests { get; }

    /// <summary>Starts sending by itself, on a background thread.</summary>
    public void Start() => _periods.Start(_interval);

    /// <summary>Stops sending by itself.</summary>
    public void Stop() => _periods.Stop();

    /// <summary>One <c>Fita.Metric</c> call.</summary>
    public void Record(string? name, double value, object? labels, MetricType? type, string? unit) =>
        _guard.Run("metric", () => _metrics.Record(name, value, labels, type, unit));

    /// <summary>A request the app received, measured by a framework package.</summary>
    public void Request(string? method, string? route, int? status, TimeSpan took)
    {
        if (!MeasuresRequests) return;
        _guard.Run("metrics", () => _metrics.Record("http.server.request.duration", took.TotalSeconds, Aggregator.RequestLabels(method, route, status), MetricType.Histogram, "s"));
    }

    /// <summary>Closes the period for a <c>Flush</c>, without reading the process's numbers: in a function
    /// that calls it on every request, they would go out on each one.</summary>
    public void Flush() => Send(false);

    /// <summary>Closes the last period, on <c>Close</c> or at the end of the process, with the process's
    /// numbers, only once.</summary>
    public void Last()
    {
        bool first;
        lock (_lock)
        {
            first = !_lastRead;
            _lastRead = true;
        }
        Send(first);
    }

    private void Send(bool runtime)
    {
        lock (_lock)
        {
            if (runtime) _runtime?.Read();
            var points = _metrics.Drain();
            var start = _periodStart;
            _periodStart = DateTimeOffset.UtcNow;
            if (points.Count == 0) return;
            if (_config.DryRun)
            {
                _guard.Print("(development, not sent) " + points.Count + " metrics");
                return;
            }
            KeyValuePair<string, string?>[] resource =
            [
                new("service.name", _config.Service),
                new("deployment.environment.name", _config.Env),
                new("service.version", _config.Release),
                // each instance of a function has its own machine name, and each one would be a series
                new("host.name", _config.Serverless ? null : _config.ServerName),
            ];
            foreach (var part in points.Chunk(PointsPerItem)) _lane.Push(MetricsOtlp.Write(part, resource, start, _periodStart), 1);
        }
    }
}
