using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.ExceptionServices;
using FitaSh.Internal;

namespace FitaSh;

/// <summary>
/// A Fita client. <c>Fita</c> exposes the calls of a single one; the tests create their own.
/// </summary>
/// <remarks>
/// <para>Turning on and off and the public calls live here; each part has its own file: the configuration
/// (<see cref="ConfigReader"/>), the user (<see cref="People"/>), what each item carries
/// (<see cref="Items"/>), the queues (<see cref="Lanes"/>), the flags (<see cref="FlagsClient"/>), the
/// metrics (<see cref="MetricsSender"/>) and the process hooks (<see cref="ProcessHooks"/>).</para>
/// <para>The rules that apply to everything here:</para>
/// <list type="bullet">
/// <item><b>it never takes the app down.</b> Every public call swallows its own error, and an internal error
/// becomes a warning on stderr, at most once a minute for each topic (<see cref="Guard"/>). With Fita
/// unreachable, the app carries on the same, and flags answer with the <c>fallback</c> or with the last rule
/// kept;</item>
/// <item><b>nothing goes out without going through redaction</b>, which runs after <c>BeforeSend</c>: not
/// even the app's code can send a password by accident;</item>
/// <item><b>the key only goes over HTTPS</b> and in the header, never in the URL.</item>
/// </list>
/// </remarks>
internal sealed class Client
{
    private static readonly TimeSpan DefaultReadyWait = TimeSpan.FromSeconds(1);

    /// <summary>The SDK, as the Sentry event and OTLP name it.</summary>
    internal static readonly IReadOnlyDictionary<string, object?> Sdk = new Dictionary<string, object?>
    {
        ["name"] = "fita-sh.dotnet",
        ["version"] = Fita.Version,
    };

    private readonly Guard _guard;
    private readonly ConfigReader _reader;
    private readonly TimeSpan _metricsInterval;
    private volatile bool _asked; // Init ran, even if it left the SDK off
    private readonly People _people = new();
    private readonly ExitBudget _exit = new();
    private readonly object _lifeLock = new(); // Init and Close, one at a time
    private volatile bool _closed;

    // From Init to Close.
    private volatile Config? _config;
    private volatile Items? _items;
    private volatile MetricsSender? _metrics;
    private ProcessHooks? _hooks;
    private SpanSink? _sink;
    private readonly List<IDisposable> _watching = []; // what listens to the app
    private volatile Heartbeats? _heartbeats;

    // From Init on: after Close, a Flush still empties the queues, and flags decide with the last rules.
    private volatile Lanes? _lanes;
    private volatile FlagsClient? _flags;

    /// <summary>A client that is off; <see cref="Init"/> is what turns it on.</summary>
    /// <param name="stderr">Where the warnings go; without it, the process's stderr.</param>
    /// <param name="environment">Reads an environment variable; without it, the process's.</param>
    /// <param name="metricsInterval">The metrics period; without it, one minute.</param>
    /// <param name="shortestFlagsInterval">Below this, the flags interval is raised; without it, one
    /// second.</param>
    public Client(TextWriter? stderr = null, Func<string, string?>? environment = null, TimeSpan? metricsInterval = null, TimeSpan? shortestFlagsInterval = null)
    {
        _guard = new Guard(stderr);
        _reader = new ConfigReader(environment ?? Environment.GetEnvironmentVariable, _guard, shortestFlagsInterval ?? ConfigReader.ShortestFlagsInterval);
        _metricsInterval = metricsInterval ?? Aggregator.Interval;
    }

    // ----- turning on and off -----

    public void Init(FitaOptions? options)
    {
        _asked = true;
        _guard.Run("init", () => Start(options ?? new FitaOptions()));
    }

    /// <summary>Warns once that a call came before <c>Init</c>, and what it gave Fita is lost.</summary>
    internal void Early(string call)
    {
        if (_asked) return;
        _asked = true;
        if (_reader.TurnedOff) return;
        _guard.Warn("early", "Fita." + call + " was used before Fita.Init: until it runs, nothing is sent and flags answer the fallback. Call Fita.Init first, when the app starts.");
    }

    private void Start(FitaOptions o)
    {
        lock (_lifeLock)
        {
            if (_config is not null || _closed)
            {
                _guard.Warn("init:twice", "Fita.Init was called again; the first configuration stays.");
                return;
            }
            if (_reader.Read(o) is not { } c) return;
            var lanes = new Lanes(c, _guard);
            var items = new Items(c, _guard, _people, lanes);
            _lanes = lanes;
            _items = items;
            _flags = new FlagsClient(c, _guard, _people, items.Exposure);
            _config = c;
            Errors.Policy = c.Policy;
            _sink = new SpanSink(c, lanes.Traces, _guard);
            Bridge.Sink = _sink;
            _hooks = new ProcessHooks((error, mechanism) => CaptureUnhandled(error, mechanism), AtExit);
            if (o.CaptureUnhandled) _hooks.CaptureUnhandled();
            if (o.FlushOnExit) _hooks.FlushOnExit();
            _heartbeats = new Heartbeats(c, _guard, lanes.Errors);
            if (c.Breadcrumbs) _watching.Add(new HttpSteps(_people, c.Host, c.FullPaths));
            AppDomain.CurrentDomain.FirstChanceException += OnThrow;
            _flags.Start();
            if (c.Metrics != MetricsMode.Off)
            {
                _metrics = new MetricsSender(c, _guard, lanes.Metrics, _metricsInterval);
                _metrics.Start();
            }
        }
    }

    private void OnThrow(object? sender, FirstChanceExceptionEventArgs e) => _people.Throwing(e.Exception);

    public bool Ready(TimeSpan? timeout)
    {
        try
        {
            return _flags?.Ready(timeout ?? DefaultReadyWait) ?? false;
        }
        catch (Exception)
        {
            return false;
        }
    }

    public bool Flush(TimeSpan? timeout) => Flush(timeout, false);

    public bool Close(TimeSpan? timeout)
    {
        try
        {
            if (_closed) return true;
            var done = Flush(timeout, true);
            lock (_lifeLock)
            {
                _closed = true;
                _metrics?.Stop();
                _metrics = null;
                _lanes?.Close();
                _flags?.Close();
                _hooks?.Remove();
                AppDomain.CurrentDomain.FirstChanceException -= OnThrow;
                foreach (var one in _watching) one.Dispose();
                _watching.Clear();
                _heartbeats = null;
                if (_sink is not null) Bridge.DropSink(_sink);
                _items = null;
                _config = null;
            }
            return done;
        }
        catch (Exception)
        {
            return false;
        }
    }

    private bool Flush(TimeSpan? timeout, bool last) => _guard.Run("flush", false, () => FlushAll(timeout ?? ExitBudget.Whole, last));

    // last: the process (or the SDK) is ending, and its numbers go for the last time
    private bool FlushAll(TimeSpan timeout, bool last)
    {
        var started = Time.Now;
        var deadline = Time.In(timeout);
        _items?.SayDropped();
        try
        {
            if (last) _metrics?.Last();
            else _metrics?.Flush();
        }
        catch (Exception error)
        {
            _guard.Warn("internal:metrics", "internal error in metrics, the app carries on: " + Errors.Message(error));
        }
        // the spans that were waiting for Init go into the queue first
        try
        {
            Bridge.Tracing?.Flush();
        }
        catch (Exception)
        {
            // a tracing defect never reaches the app
        }
        var ok = _lanes?.Flush(deadline) ?? true;
        _exit.Waited(ok, Time.Now - started);
        return ok;
    }

    // ----- the end of the process -----

    private void AtExit()
    {
        if (_config is not null) _guard.Run("exit", () => FlushAll(_exit.Left(), true));
    }

    /// <summary>How much longer the end of the process waits.</summary>
    internal TimeSpan ExitLeft() => _exit.Left();

    /// <summary>The app's host takes care of <c>SIGTERM</c> (it finishes the requests and stops the
    /// services): its shutdown is what waits for the sending, and the SDK does not hold the signal before
    /// it.</summary>
    internal void HostEndsTheProcess() => _hooks?.ReleaseSigterm();

    /// <summary>The host's shutdown: sends what is left, with what remains of the wait at the end of the
    /// process.</summary>
    internal bool FlushBeforeExit() => _guard.Run("exit", false, () => FlushAll(_exit.Left(), false));

    // ----- logs and errors -----

    public void Write(string level, string? message, object? fields) =>
        _guard.Run(level, () => _items?.Log(level, message, fields));

    /// <summary>The app's log that a bridge brought (<c>ILogger</c>, Serilog, NLog).</summary>
    internal void FromLogger(string level, string message, IEnumerable<KeyValuePair<string, object?>>? fields, string? logger, Exception? error, string? template = null, bool quoteStrings = false) =>
        _guard.Run("logger", () => _items?.FromLogger(level, message, fields, logger, error, template, quoteStrings));

    public string? CaptureError(Exception? error, object? fields) =>
        _guard.Run("capture_error", (string?)null, () => _items?.Error(error, fields, true, "generic"));

    internal string? CaptureUnhandled(Exception error, string mechanism, string? method = null, string? route = null) =>
        _guard.Run("uncaught", (string?)null, () => _items?.Error(error, null, false, mechanism, method, route));

    /// <summary>A warning on stderr, once a minute per topic.</summary>
    internal void Warn(string topic, string message) => _guard.Warn(topic, message);

    // ----- the user and Analytics -----

    public void Identify(string? id, Traits? traits) => _guard.Run("identify", () =>
    {
        if (Person.IdOf(id) is not { } someone)
        {
            _guard.Warn("identify", "Identify needs the user's id: nothing was sent.");
            return;
        }
        var person = Person.Of(traits);
        if (_people.Current() is { } current && current.Id == someone) current.Identify(person);
        _items?.Identify(someone, person);
    });

    public void Track(string? name, object? properties) => _guard.Run("track", () =>
    {
        if (!string.IsNullOrEmpty(name)) _items?.Track(name, properties);
    });

    public IDisposable WithUser(string? id, Traits? traits = null) => _people.With(id, _guard.Run("with_user", Person.Unknown, () => Person.Of(traits)));

    public IDisposable WithFields(object? fields) => _people.WithFields(fields);

    /// <summary>A request the app received (or the call of a function), until <c>Dispose</c>: its own steps, the
    /// device it came from and its route.</summary>
    internal IDisposable Request(string? userAgent, Func<string?>? route) => _people.Request(Device.Of(userAgent), route);

    /// <summary>The framework's user in this flow (and in the tasks that start in it), until
    /// <c>Dispose</c>.</summary>
    internal IDisposable UseAmbient(Func<string?> resolve) => _people.UseAmbient(resolve);

    internal bool AutoUser => _config is { AutoUser: true };

    // ----- flags -----

    public bool Flag(string name, bool fallback) =>
        _guard.Run("flag", fallback, () => _flags?.Decide(name) is { } d ? d.Decision.Variant == "on" : fallback);

    public string Variant(string name, string fallback) => _guard.Run("variant", fallback, () =>
        _flags?.Decide(name) is { } d ? (d.Kind == "config" ? d.Decision.Value : d.Decision.Variant) : fallback);

    public IReadOnlyDictionary<string, FlagDecision> Flags(bool browser) =>
        _guard.Run("flags", [], () => _flags?.DecideAll(browser) ?? []);

    // ----- heartbeats -----

    public void Heartbeat(string? slug, HeartbeatStatus status, TimeSpan? duration) =>
        _guard.Run("heartbeat", () => _heartbeats?.Send(slug, status, duration));

    // ----- metrics -----

    public void Metric(string? name, double value, object? labels, MetricType? type, string? unit) =>
        _metrics?.Record(name, value, labels, type, unit);

    internal bool MeasuresRequests => _metrics is { MeasuresRequests: true };

    /// <summary>A request the app received, measured by a framework package.</summary>
    internal void Request(string? method, string? route, int? status, TimeSpan took) => _metrics?.Request(method, route, status, took);

    // ----- for the tests -----

    /// <summary>How many items are waiting to be sent.</summary>
    internal int Pending => _lanes?.Size ?? 0;

    /// <summary>The configuration, from <c>Init</c> to <c>Close</c>.</summary>
    internal Config? Current => _config;

    /// <summary>The global client back again, after <c>Close</c>.</summary>
    internal void Reopen()
    {
        lock (_lifeLock)
        {
            if (!_closed) return;
            _closed = false;
            _asked = false;
            _lanes = null;
            _flags = null;
        }
        _exit.Waited(true, 0);
        _guard.Forget();
    }
}
