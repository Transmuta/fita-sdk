using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Threading;

namespace FitaSh.Internal;

/// <summary>
/// Where the main package meets the Fita packages that come separately (the traces, the <c>ILogger</c> bridge
/// and ASP.NET Core). Not for the app: it changes without notice between versions.
/// </summary>
/// <remarks>
/// The main package does not know OpenTelemetry: when traces are on, <c>FitaSh.Tracing</c> sets
/// <see cref="Tracing"/> here (the SDK's own requests outside tracing, and the spans that were waiting for
/// <c>Init</c>), and the client sets <see cref="Sink"/> (the queue, the redaction and which service this is).
/// The active span, and the user and the flag on the span, come from <c>System.Diagnostics.Activity</c>,
/// which belongs to .NET itself.
/// </remarks>
[EditorBrowsable(EditorBrowsableState.Never)]
public static class Bridge
{
    private static ITracingBridge? _tracing;
    private static Client Sdk => Fita.Client;
    private static ISpanSink? _sink;

    /// <summary>The tracing that is on, or <c>null</c>.</summary>
    public static ITracingBridge? Tracing
    {
        get => Volatile.Read(ref _tracing);
        set => Volatile.Write(ref _tracing, value);
    }

    /// <summary>Replaces the tracing only if it is still <paramref name="expected"/>.</summary>
    public static void ReplaceTracing(ITracingBridge? expected, ITracingBridge? value) =>
        Interlocked.CompareExchange(ref _tracing, value, expected);

    /// <summary>The span queue, after <c>Init</c>; before it, <c>null</c>.</summary>
    public static ISpanSink? Sink
    {
        get => Volatile.Read(ref _sink);
        internal set => Volatile.Write(ref _sink, value);
    }

    internal static void DropSink(ISpanSink sink) => Interlocked.CompareExchange(ref _sink, null, sink);

    /// <summary>The SDK's JSON (compact, with accents and emoji in UTF-8), for the model that redaction
    /// returns.</summary>
    public static string WriteJson(object? value) => Json.Write(value);

    /// <summary>What <paramref name="read"/> leaves of the query of a span, with each secret in it (a token, the value of a
    /// secret name) seen whole and as <c>?</c>.</summary>
    public static string AroundSecrets(string query, Func<string, string> read)
    {
        ArgumentNullException.ThrowIfNull(query);
        ArgumentNullException.ThrowIfNull(read);
        return Redact.AroundSecrets(query, Errors.Policy, read, "?");
    }

    /// <summary>The SDK's version.</summary>
    public static string Version => Fita.Version;

    /// <summary>A log that came from the app's log (<c>ILogger</c>), with the name of whoever wrote it, the
    /// fields and the error, if there is one. Never throws.</summary>
    public static void Log(string level, string message, IEnumerable<KeyValuePair<string, object?>>? fields, string? logger, Exception? error) =>
        Sdk.FromLogger(level, message, fields, logger, error);

    /// <summary>A log from a structured logging library, with the message template (<c>"order {Order}
    /// confirmed"</c>): a hole that carries a secret or an object is built again with the redacted value, and
    /// the rest of the message stays as the library built it. Never throws.</summary>
    /// <param name="level">The level: <c>debug</c>, <c>info</c>, <c>warn</c> or <c>error</c>.</param>
    /// <param name="message">The message the library built.</param>
    /// <param name="fields">The fields, with the value of each hole by its name.</param>
    /// <param name="logger">The name of whoever wrote it.</param>
    /// <param name="error">The error, if there is one.</param>
    /// <param name="template">The message template.</param>
    /// <param name="quoteStrings">Whether the library puts text between quotes (Serilog and NLog do).</param>
    public static void Log(string level, string message, IEnumerable<KeyValuePair<string, object?>>? fields, string? logger, Exception? error, string? template, bool quoteStrings) =>
        Sdk.FromLogger(level, message, fields, logger, error, template, quoteStrings);

    /// <summary>An error nobody handled and that a Fita package caught (the ASP.NET Core middleware). Returns
    /// the event id, or <c>null</c>. Never throws.</summary>
    public static string? CaptureUnhandled(Exception error, string mechanism) => Sdk.CaptureUnhandled(error, mechanism);

    /// <summary>The same as <see cref="CaptureUnhandled(Exception, string)"/>, for the error that broke a
    /// request.</summary>
    /// <param name="error">The error.</param>
    /// <param name="mechanism">What caught it.</param>
    /// <param name="method">The method of the request.</param>
    /// <param name="route">The route template, <b>never the address</b>; without one, <c>null</c>.</param>
    public static string? CaptureUnhandled(Exception error, string mechanism, string? method, string? route) =>
        Sdk.CaptureUnhandled(error, mechanism, method, route);

    /// <summary>A request the app received, until <c>Dispose</c>: its own steps for an error, the device its
    /// flags are decided for and its route template, read when an event asks for it. Never throws.</summary>
    /// <param name="userAgent">The request's <c>User-Agent</c>.</param>
    /// <param name="route">Reads the route template.</param>
    public static IDisposable OpenRequest(string? userAgent, Func<string?>? route) => Sdk.Request(userAgent, route);

    /// <summary>The property that marks a span <see cref="Ignores"/> leaves out.</summary>
    public const string IgnoredSpan = "fita.ignored";

    /// <summary>Whether a request is one that becomes neither a trace nor a metric: the health probe, the scrape
    /// of the metrics or a static file. Never throws.</summary>
    public static bool Ignores(string? method, string? path) => Sink?.Ignores(method, path) ?? false;

    /// <summary>A warning on stderr, once a minute per topic, like the SDK's. Never throws.</summary>
    public static void Warn(string topic, string message) => Sdk.Warn(topic, message);

    /// <summary>The user the framework reports, in this flow: <paramref name="resolve"/> is read at the time
    /// of each log, error or flag, and a <c>WithUser</c> in the code wins over it. <c>Dispose</c> is the end
    /// of the request: after it, <paramref name="resolve"/> is no longer called. Never throws.</summary>
    public static IDisposable UseAmbientUser(Func<string?> resolve) => Sdk.UseAmbient(resolve);

    /// <summary>The app's host takes care of <c>SIGTERM</c>: the SDK lets go of the signal, and what waits
    /// for the sending is the host's shutdown, through <see cref="FlushBeforeExit"/>. Never throws.</summary>
    public static void HostEndsTheProcess() => Sdk.HostEndsTheProcess();

    /// <summary>Sends what is left on the host's shutdown, with what remains of the 2 s at the end of the
    /// process. Never throws.</summary>
    public static bool FlushBeforeExit() => Sdk.FlushBeforeExit();

    /// <summary>Whether the request metrics are on (the SDK on, with <c>Metrics</c> set to
    /// <c>all</c>).</summary>
    public static bool MeasuresRequests => Sdk.MeasuresRequests;

    /// <summary>A request the app received, for <c>http.server.request.duration</c>. Never throws.</summary>
    /// <param name="method">The method.</param>
    /// <param name="route">The route template (<c>/orders/{id}</c>), <b>never the URL</b>; without one,
    /// <c>null</c>.</param>
    /// <param name="status">The status; <c>null</c> if the caller gave up before the response.</param>
    /// <param name="took">How long it took, until the response finished going out.</param>
    public static void Request(string? method, string? route, int? status, TimeSpan took) => Sdk.Request(method, route, status, took);

    /// <summary>Whether the automatic user is on (the SDK on, with <c>AutoUser</c>).</summary>
    public static bool AutoUser => Sdk.AutoUser;
}

/// <summary>Tracing, as the main package sees it.</summary>
[EditorBrowsable(EditorBrowsableState.Never)]
public interface ITracingBridge
{
    /// <summary>Starts a piece of code outside tracing (the SDK's own requests); it ends on
    /// <c>Dispose</c>.</summary>
    IDisposable? Suppress();

    /// <summary>Delivers the spans that were waiting for <c>Init</c>.</summary>
    void Flush();
}

/// <summary>The span queue, as tracing sees it.</summary>
[EditorBrowsable(EditorBrowsableState.Never)]
public interface ISpanSink
{
    /// <summary>One <c>resourceSpans</c> in JSON, for the trace queue.</summary>
    void SendSpans(byte[] resourceSpans);

    /// <summary>The attributes, already redacted (the same redaction as the logs).</summary>
    Dictionary<string, object?> Clean(Dictionary<string, object?> attributes);

    /// <summary>The service.</summary>
    string Service { get; }

    /// <summary>The environment.</summary>
    string Env { get; }

    /// <summary>The app's version, or <c>null</c>.</summary>
    string? Release { get; }

    /// <summary>The fraction of the traces from <c>Fita.Init</c> (or from <c>FITA_SAMPLE_RATE</c>), or
    /// <c>null</c>.</summary>
    double? SampleRate { get; }

    /// <summary>A warning on stderr, once a minute per topic.</summary>
    void Warn(string topic, string message);

    /// <summary>Whether a request becomes neither a trace nor a metric.</summary>
    bool Ignores(string? method, string? path) => false;

    /// <summary>Whether the <c>traceparent</c> goes in a call to this address.</summary>
    bool Propagates(Uri? url) => false;

    /// <summary>The attributes of a call the app makes, without what can be a secret in the path of its
    /// address.</summary>
    Dictionary<string, object?> CleanCall(Dictionary<string, object?> attributes) => attributes;
}
