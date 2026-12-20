using System;
using System.Threading.Tasks;

namespace FitaSh;

/// <summary>
/// The Fita SDK for .NET (https://fita.sh/docs/sdk): logs, errors, metrics, Analytics and Flags.
/// </summary>
/// <example>
/// <code>
/// Fita.Init(new FitaOptions { Service = "checkout" }); // the secret key comes from FITA_KEY
///
/// using (Fita.WithUser(order.CustomerId))
/// {
///     if (Fita.Flag("free-shipping", false)) ApplyFreeShipping(order);
///     Fita.Info("charged", new { order = order.Id });
/// }
/// </code>
/// </example>
/// <remarks>
/// Only the .NET library: installing it brings no third-party code. No call here throws: an internal error
/// becomes a warning on stderr, once a minute per topic. The <c>ILogger</c> bridge is in
/// <c>FitaSh.Extensions.Logging</c>, ASP.NET Core in <c>FitaSh.AspNetCore</c> and traces in
/// <c>FitaSh.Tracing</c>.
/// </remarks>
public static class Fita
{
    /// <summary>The SDK's version.</summary>
    public const string Version = "0.1.0";

    internal static readonly Client Client = new();

    // for the tests: the global client back again after Close
    internal static void Reopen() => Client.Reopen();

    /// <summary>Turns the SDK on. The environment variables (<c>FITA_KEY</c>, <c>FITA_HOST</c>,
    /// <c>FITA_SERVICE</c>, <c>FITA_ENV</c>, <c>FITA_RELEASE</c>, <c>FITA_LOG_LEVEL</c>, <c>FITA_ENABLED</c>)
    /// win over the code. Without a key, with the public API key or with an HTTP URL outside the machine
    /// itself, it stays off and warns once.</summary>
    /// <param name="options">The configuration; without it, everything comes from the environment.</param>
    public static void Init(FitaOptions? options = null) => Client.Init(options);

    /// <summary>Turns the SDK on, with the configuration set up in <paramref name="configure"/>.</summary>
    /// <param name="configure">Changes the configuration before turning on.</param>
    public static void Init(Action<FitaOptions> configure)
    {
        var options = new FitaOptions();
        try
        {
            configure?.Invoke(options);
        }
        catch (Exception error)
        {
            Client.Warn("init:configure", "the configuration of Fita.Init threw an error, and the SDK started without it: " + Errors.Message(error));
            options = new FitaOptions();
        }
        Client.Init(options);
    }

    /// <summary>A <c>debug</c> log.</summary>
    /// <param name="message">The message.</param>
    /// <param name="fields">The fields: a <see cref="Fields"/>, a dictionary or an anonymous object.</param>
    public static void Debug(string message, object? fields = null) => Client.Write("debug", message, fields);

    /// <summary>An <c>info</c> log.</summary>
    /// <param name="message">The message.</param>
    /// <param name="fields">The fields: a <see cref="Fields"/>, a dictionary or an anonymous object.</param>
    public static void Info(string message, object? fields = null) => Client.Write("info", message, fields);

    /// <summary>A <c>warn</c> log.</summary>
    /// <param name="message">The message.</param>
    /// <param name="fields">The fields: a <see cref="Fields"/>, a dictionary or an anonymous object.</param>
    public static void Warn(string message, object? fields = null) => Client.Write("warn", message, fields);

    /// <summary>An <c>error</c> log.</summary>
    /// <param name="message">The message.</param>
    /// <param name="fields">The fields: a <see cref="Fields"/>, a dictionary or an anonymous object.</param>
    public static void Error(string message, object? fields = null) => Client.Write("error", message, fields);

    /// <summary>Sends an error, with its chain of <c>InnerException</c> and the stack (file, line and
    /// function, never the value of a variable). Returns the event id (the same one Fita shows), or
    /// <c>null</c>.</summary>
    /// <param name="error">The error.</param>
    /// <param name="fields">The fields: a <see cref="Fields"/>, a dictionary or an anonymous object.</param>
    public static string? CaptureError(Exception? error, object? fields = null) => Client.CaptureError(error, fields);

    /// <summary>Says who the user is. Inside <see cref="WithUser"/> with the same user, the email and the
    /// company also apply to the flags.</summary>
    /// <param name="id">The user's id in the app.</param>
    /// <param name="email">The email (Fita shows it masked).</param>
    /// <param name="name">The name. It stays in the app: it is not sent to Fita, and flags do not read
    /// it.</param>
    /// <param name="company">The company.</param>
    public static void Identify(string id, string? email = null, string? name = null, string? company = null) =>
        Client.Identify(id, email, company);

    /// <summary>An event of your own. The <c>revenue</c> property, in Brazilian reais, becomes
    /// revenue.</summary>
    /// <param name="name">The name of the event.</param>
    /// <param name="properties">The properties: a <see cref="Fields"/>, a dictionary or an anonymous
    /// object.</param>
    public static void Track(string name, object? properties = null) => Client.Track(name, properties);

    /// <summary>
    /// A number from the app: the size of the queue, the orders placed, how long the charge took. It adds up in
    /// the process and goes out every minute, one point per combination of <paramref name="labels"/>: calling it
    /// on every request is cheap, but what changes on each one (the order id) cannot be a label.
    /// </summary>
    /// <example>
    /// <code>
    /// Fita.Metric("queue.emails", queue.Count);
    /// Fita.Metric("orders", 1, new { gateway = "pix" }, MetricType.Counter);
    /// Fita.Metric("charge.duration", 0.84, type: MetricType.Histogram, unit: "s");
    /// </code>
    /// </example>
    /// <param name="name">The name of the metric.</param>
    /// <param name="value">The value.</param>
    /// <param name="labels">The labels (text, a number, true or false, or an enum): a <see cref="Fields"/>, a
    /// dictionary or an anonymous object.</param>
    /// <param name="type">The type: <see cref="MetricType.Gauge"/> (the default), <see cref="MetricType.Counter"/>
    /// or <see cref="MetricType.Histogram"/>.</param>
    /// <param name="unit">The unit, as in OpenTelemetry: <c>s</c>, <c>ms</c>, <c>By</c> (bytes), <c>1</c> (from 0 to 1).</param>
    public static void Metric(string name, double value, object? labels = null, MetricType? type = null, string? unit = null) =>
        Client.Metric(name, value, labels, type, unit);

    /// <summary>On or off. Answers right away, with the rules in memory; without them, the
    /// <paramref name="fallback"/>.</summary>
    /// <param name="name">The flag's key.</param>
    /// <param name="fallback">The answer without the rules.</param>
    public static bool Flag(string name, bool fallback) => Client.Flag(name, fallback);

    /// <summary>The variant (<c>variants</c>) or the configuration value (<c>config</c>). Without the rules,
    /// the <paramref name="fallback"/>.</summary>
    /// <param name="name">The flag's key.</param>
    /// <param name="fallback">The answer without the rules.</param>
    public static string Variant(string name, string fallback) => Client.Variant(name, fallback);

    /// <summary>
    /// <c>using (Fita.WithUser(id)) { … }</c>: the flags, logs, errors and events inside it (and in the tasks
    /// that start there) carry the user <paramref name="id"/> and the variant of each flag consulted.
    /// </summary>
    /// <param name="id">The user's id in the app.</param>
    public static IDisposable WithUser(string id) => Client.WithUser(id);

    /// <summary>Waits for the flag rules for up to <paramref name="timeout"/> (1 s). Never throws:
    /// <c>true</c> if they arrived.</summary>
    /// <param name="timeout">The timeout.</param>
    public static bool Ready(TimeSpan? timeout = null) => Client.Ready(timeout);

    /// <summary>Sends what is in the queue and waits for up to <paramref name="timeout"/> (2 s). <c>true</c>
    /// if it sent everything.</summary>
    /// <param name="timeout">The timeout.</param>
    public static bool Flush(TimeSpan? timeout = null) => Client.Flush(timeout);

    /// <summary><see cref="Flush"/> without blocking the caller (at the end of a serverless function, for
    /// example).</summary>
    /// <param name="timeout">The timeout.</param>
    public static Task<bool> FlushAsync(TimeSpan? timeout = null)
    {
        try
        {
            return Task.Factory.StartNew(() => Client.Flush(timeout), default, TaskCreationOptions.DenyChildAttach, TaskScheduler.Default);
        }
        catch (Exception)
        {
            return Task.FromResult(false);
        }
    }

    /// <summary><see cref="Flush"/> and turn off: after it, nothing else goes to Fita, and flags answer with
    /// the last rules.</summary>
    /// <param name="timeout">The timeout of the sending.</param>
    public static bool Close(TimeSpan? timeout = null) => Client.Close(timeout);
}
