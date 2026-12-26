using System;
using System.Collections.Generic;

namespace FitaSh;

/// <summary>The configuration already read, checked and within the limits (<see cref="ConfigReader"/>). It
/// does not change after <c>Fita.Init</c>.</summary>
/// <param name="Key">The project's key.</param>
/// <param name="Host">The ingest URL, without a trailing slash.</param>
/// <param name="Service">The service.</param>
/// <param name="Env">The environment.</param>
/// <param name="Release">The app's version, or <c>null</c>.</param>
/// <param name="MinLevel">The minimum level of the logs, in the order of <see cref="Levels"/>.</param>
/// <param name="DryRun">In <c>development</c>: shows on stderr what would go out, and does not send
/// it.</param>
/// <param name="BeforeSend">What the app changes in each item before it is sent.</param>
/// <param name="Policy">The redaction.</param>
/// <param name="FlagsInterval">How often the flag rules are fetched.</param>
/// <param name="ServerName">The name of the machine.</param>
/// <param name="Serverless">The process is a function, which freezes between calls.</param>
/// <param name="SampleRate">The fraction of the traces, or <c>null</c>.</param>
/// <param name="Batch">The batch.</param>
/// <param name="BufferBytes">The limit of the log queue; the others have a quarter of it.</param>
/// <param name="Metrics">The metrics that are on.</param>
/// <param name="AutoUser">The logged-in user becomes the request's user automatically.</param>
/// <param name="Burst">How many logs go out in each period, and the period; 0 for no cap.</param>
/// <param name="IgnoreErrors">The errors that are not sent.</param>
/// <param name="Breadcrumbs">The last steps go with an error.</param>
/// <param name="FullPaths">The address of a call keeps its whole path.</param>
/// <param name="KeepProperties">The user's properties kept in Fita.</param>
/// <param name="IgnorePaths">The paths that become neither a trace nor a metric.</param>
/// <param name="IgnoreStaticAssets">The static files become neither.</param>
/// <param name="Targets">Who gets the <c>traceparent</c>.</param>
internal sealed record Config(
    Key Key,
    string Host,
    string Service,
    string Env,
    string? Release,
    int MinLevel,
    bool DryRun,
    Func<FitaItem, FitaItem?>? BeforeSend,
    Policy Policy,
    TimeSpan FlagsInterval,
    string ServerName,
    bool Serverless,
    double? SampleRate,
    Batching Batch,
    int BufferBytes,
    MetricsMode Metrics,
    bool AutoUser,
    (int Max, TimeSpan Period) Burst,
    IgnoredErrors IgnoreErrors,
    bool Breadcrumbs,
    bool FullPaths,
    IReadOnlyCollection<string> KeepProperties,
    string[] IgnorePaths,
    bool IgnoreStaticAssets,
    Targets Targets);

/// <summary>The batch, already within the limits.</summary>
/// <param name="Interval">How often it goes out.</param>
/// <param name="MaxItems">With how many items it goes out before that.</param>
/// <param name="MaxBytes">With how many bytes it goes out before that.</param>
internal sealed record Batching(TimeSpan Interval, int MaxItems, int MaxBytes)
{
    /// <summary>The default, which is also the limit.</summary>
    public static readonly Batching Default = new(TimeSpan.FromSeconds(1), 500, 1024 * 1024);
}

/// <summary>The log levels, from the first to leave a full queue (0) to the last (3).</summary>
internal static class Levels
{
    /// <summary>The order of the level, or -1 if it does not exist.</summary>
    public static int Of(string level) => level switch
    {
        "debug" => 0,
        "info" => 1,
        "warn" or "warning" => 2,
        "error" => 3,
        _ => -1,
    };
}
