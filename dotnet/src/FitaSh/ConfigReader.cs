using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Reflection;

namespace FitaSh;

/// <summary>
/// Puts together what the app passed to <c>Fita.Init</c> and the <c>FITA_*</c> variables, which win, and
/// checks everything: what is outside the limits becomes the limit, with a warning; without a usable key and
/// URL, the SDK stays off.
/// </summary>
/// <param name="environment">Reads an environment variable; the tests put in their own.</param>
/// <param name="guard">The warnings.</param>
/// <param name="shortestFlagsInterval">Below this, the flags interval is raised; the tests lower it.</param>
internal sealed class ConfigReader(Func<string, string?> environment, Guard guard, TimeSpan shortestFlagsInterval)
{
    /// <summary>The shortest interval of the flag rules.</summary>
    public static readonly TimeSpan ShortestFlagsInterval = TimeSpan.FromSeconds(1);

    private static readonly TimeSpan LongestFlagsInterval = TimeSpan.FromHours(1);

    private const int DefaultBuffer = 10 * 1024 * 1024;
    private static readonly TimeSpan DefaultFlagsInterval = TimeSpan.FromSeconds(30);
    private static readonly string[] Regions = ["br", "us", "de"];

    // where the process is a function that freezes between calls, and each instance has its own machine name
    private static readonly string[] Serverless = ["AWS_LAMBDA_FUNCTION_NAME", "VERCEL", "K_SERVICE", "FUNCTIONS_WORKER_RUNTIME", "NETLIFY"];

    // where each provider leaves the commit of what is live
    private static readonly string[] ReleaseVars =
        ["RENDER_GIT_COMMIT", "RAILWAY_GIT_COMMIT_SHA", "HEROKU_SLUG_COMMIT", "SOURCE_VERSION", "VERCEL_GIT_COMMIT_SHA", "GITHUB_SHA", "CI_COMMIT_SHA", "K_REVISION"];

    /// <summary><c>FITA_ENABLED=false</c>.</summary>
    public bool TurnedOff => string.Equals(Env("FITA_ENABLED"), "false", StringComparison.OrdinalIgnoreCase);

    /// <summary>The configuration, or <c>null</c> when the SDK stays off (the warning, if there is one, has
    /// already gone out).</summary>
    public Config? Read(FitaOptions o)
    {
        if (o.Enabled == false || TurnedOff) return null;
        if (ReadKey(o) is not { } key) return null;
        CheckRegion(Env("FITA_REGION") ?? Given(o.Region), key);
        if (ReadHost(o, key) is not { } host) return null;
        var env = Env("FITA_ENV") ?? Given(o.Env)?.Trim() ?? "production";
        var c = new Config(
            key,
            host,
            Service: Env("FITA_SERVICE") ?? Given(o.Service)?.Trim() ?? Env("OTEL_SERVICE_NAME") ?? EntryName() ?? "dotnet",
            env,
            Release: Env("FITA_RELEASE") ?? Given(o.Release) ?? ReleaseVars.Select(Env).FirstOrDefault(v => v is not null),
            MinLevel: ReadLevel(o, env),
            DryRun: env == "development",
            o.BeforeSend,
            ReadPolicy(o),
            FlagsInterval: ReadFlagsInterval(o.FlagsInterval),
            ServerName: MachineName(),
            Serverless: Serverless.Any(name => Env(name) is not null),
            SampleRate: ReadSampleRate(Env("FITA_SAMPLE_RATE"), o.SampleRate),
            Batch: ReadBatch(o.Batch),
            BufferBytes: o.BufferBytes is { } size && size > 0 ? size : DefaultBuffer,
            Metrics: Aggregator.Mode(o.Metrics, Env("FITA_METRICS"), key.Kind == "public", m => guard.Warn("init:metrics", m)),
            o.AutoUser,
            Burst: ReadBurst(o.Burst),
            new IgnoredErrors(o.IgnoreErrors ?? [], o.IgnoreErrorPatterns ?? []),
            o.Breadcrumbs,
            FullPaths: o.BreadcrumbFullPaths,
            KeepProperties: [.. (o.KeepProperties ?? []).Where(name => !string.IsNullOrWhiteSpace(name)).Select(name => name.Trim())],
            IgnorePaths: Routine.Paths((o.IgnorePaths ?? []).Concat(List("FITA_IGNORE_PATHS") ?? []), Switch("FITA_TRACE_ROUTINE") ?? o.TraceRoutine),
            IgnoreStaticAssets: Switch("FITA_IGNORE_STATIC_ASSETS") ?? o.IgnoreStaticAssets,
            Targets: List("FITA_TRACE_PROPAGATION_TARGETS") is { } targets ? new Targets(targets, []) : new Targets(o.TracePropagationTargets ?? [], o.TracePropagationPatterns ?? []));
        if (c.Release is null && !c.DryRun)
        {
            guard.Warn("init:release", "no release: set FITA_RELEASE to this deploy's commit (or Release in Fita.Init), so that Fita can tell which deploy an error started in. https://fita.sh/docs/sdk#release");
        }
        return c;
    }

    // Separated by commas, or null without the variable.
    private string[]? List(string name) => Env(name)?.Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries);

    // true or false, or null for the code to decide.
    private bool? Switch(string name)
    {
        switch (Env(name)?.ToLowerInvariant())
        {
            case null:
                return null;
            case "true" or "1" or "on" or "yes":
                return true;
            case "false" or "0" or "off" or "no":
                return false;
            default:
                guard.Warn("init:" + name, name + " is neither true nor false: it is ignored.");
                return null;
        }
    }

    // Too often would only be more requests to Fita; too rarely, a flag turned off that stays on.
    private TimeSpan ReadFlagsInterval(TimeSpan? given)
    {
        if (given is not { } interval) return DefaultFlagsInterval;
        if (interval >= shortestFlagsInterval && interval <= LongestFlagsInterval) return interval;
        var used = interval < shortestFlagsInterval ? shortestFlagsInterval : LongestFlagsInterval;
        guard.Warn("init:flags_interval", "FlagsInterval goes from 1 s to 1 h: using " + used.ToString("c", CultureInfo.InvariantCulture) + ".");
        return used;
    }

    private (int Max, TimeSpan Period) ReadBurst(BurstOptions? o)
    {
        var d = (Max: 10_000, Period: TimeSpan.FromSeconds(5));
        if (o is null) return d;
        var (max, period) = (o.Max ?? d.Max, o.Period ?? d.Period);
        if (max >= 0 && period > TimeSpan.Zero) return (max, period);
        guard.Warn("init:burst", "Burst takes a maximum of 0 (no cap) or more and a period longer than zero: using 10000 logs every 5 s.");
        return d;
    }

    private static string? Given(string? option) => string.IsNullOrWhiteSpace(option) ? null : option;

    private string? Env(string name)
    {
        try
        {
            return Given(environment(name))?.Trim();
        }
        catch (Exception)
        {
            return null;
        }
    }

    private Key? ReadKey(FitaOptions o)
    {
        var key = Keys.Parse(Env("FITA_KEY") ?? o.RevealKey(), out var problem);
        if (key is null)
        {
            guard.Warn("init:key", problem + ": the SDK stays off. Set FITA_KEY to the project's secret key.");
        }
        else if (key.Kind == "public")
        {
            guard.Warn("init:public", "on the server, use the secret key (fita_…_sec_…): the public key can only send events and read flags, so logs and errors will be rejected.");
        }
        return key;
    }

    // The region in the option only checks the key's: the data stays in its region, and the key is what
    // decides.
    private void CheckRegion(string? region, Key key)
    {
        if (region is null) return;
        var r = region.Trim().ToLowerInvariant();
        if (Array.IndexOf(Regions, r) < 0)
        {
            guard.Warn("init:region", "region \"" + region.Trim() + "\" does not exist (br, us or de): using the key's, " + key.Region + ".");
        }
        else if (r != key.Region)
        {
            guard.Warn("init:region", "region " + r + " is not the key's (" + key.Region + "): using the key's (data stays in its region).");
        }
    }

    private string? ReadHost(FitaOptions o, Key key)
    {
        var raw = Env("FITA_HOST") ?? Given(o.Host);
        var host = raw is not null ? Keys.SafeHost(raw) : Keys.RegionHost(key.Region);
        if (host is null)
        {
            guard.Warn("init:host", "the host must use HTTPS (HTTP only for localhost): the key cannot cross the network unencrypted. The SDK stays off.");
        }
        return host;
    }

    private int ReadLevel(FitaOptions o, string env)
    {
        var fallback = env == "production" ? "info" : "debug";
        var level = (Env("FITA_LOG_LEVEL") ?? Given(o.LogLevel) ?? fallback).Trim().ToLowerInvariant();
        if (Levels.Of(level) >= 0) return Levels.Of(level);
        guard.Warn("init:log_level", "log level \"" + level + "\" does not exist (debug, info, warn or error): using the default, " + fallback + ".");
        return Levels.Of(fallback);
    }

    private Policy ReadPolicy(FitaOptions o)
    {
        var policy = new Policy(o.Redact);
        if (policy.Released.Count > 0)
        {
            guard.Warn("init:allow", "Redact.Allow lets " + string.Join(", ", policy.Released) + " through: the value goes to Fita in the clear.");
        }
        return policy;
    }

    private static string MachineName()
    {
        try
        {
            return Environment.MachineName;
        }
        catch (Exception)
        {
            return "";
        }
    }

    // The app's name, when nothing says what the service is: that of the entry assembly (the project that
    // runs).
    private static string? EntryName()
    {
        try
        {
            var name = Given(Assembly.GetEntryAssembly()?.GetName().Name)?.Trim();
            // testhost is what runs the app's tests, not the app
            return name?.StartsWith("testhost", StringComparison.OrdinalIgnoreCase) == true ? null : name;
        }
        catch (Exception)
        {
            return null;
        }
    }

    private double? ReadSampleRate(string? fromEnvironment, double? fromCode)
    {
        var rate = fromCode;
        if (fromEnvironment is not null)
        {
            if (double.TryParse(fromEnvironment, NumberStyles.Float, CultureInfo.InvariantCulture, out var parsed)) rate = parsed;
            else guard.Warn("init:sample_rate", "FITA_SAMPLE_RATE \"" + fromEnvironment + "\" is not a number between 0 and 1: it is ignored.");
        }
        if (rate is not { } r) return null;
        if (double.IsFinite(r) && r >= 0 && r <= 1) return r;
        var limited = double.IsNaN(r) ? 1.0 : Math.Clamp(r, 0.0, 1.0);
        guard.Warn("init:sample_rate", "SampleRate goes from 0 to 1: using " + limited.ToString(CultureInfo.InvariantCulture) + ".");
        return limited;
    }

    // The batch within the limits: the interval between 0.1 s and 60 s, and the maximums never above the
    // default.
    private Batching ReadBatch(BatchOptions? o)
    {
        var d = Batching.Default;
        if (o is null) return d;
        var problems = new List<string>();
        T Limit<T>(T? given, T fallback, T min, T max, string problem)
            where T : struct, IComparable<T>
        {
            if (given is not { } value) return fallback;
            if (value.CompareTo(min) >= 0 && value.CompareTo(max) <= 0) return value;
            problems.Add(problem);
            return value.CompareTo(min) < 0 ? min : max;
        }
        var batch = new Batching(
            Limit(o.Interval, d.Interval, TimeSpan.FromMilliseconds(100), TimeSpan.FromSeconds(60), "the interval goes from 0.1 s to 60 s"),
            Limit(o.MaxItems, d.MaxItems, 1, d.MaxItems, "the maximum number of items goes from 1 to " + d.MaxItems),
            Limit(o.MaxBytes, d.MaxBytes, 1024, d.MaxBytes, "the maximum number of bytes goes from 1 KB to 1 MB"));
        if (problems.Count > 0) guard.Warn("init:batch", "Batch is outside the limits (" + string.Join("; ", problems) + "): using the limit.");
        return batch;
    }
}
