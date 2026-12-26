using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Diagnostics.CodeAnalysis;
using System.Text.RegularExpressions;

namespace FitaSh;

/// <summary>
/// The configuration of <c>Fita.Init</c>. The environment variables (<c>FITA_KEY</c>, <c>FITA_HOST</c>,
/// <c>FITA_REGION</c>, <c>FITA_SERVICE</c>, <c>FITA_ENV</c>, <c>FITA_RELEASE</c>, <c>FITA_LOG_LEVEL</c>,
/// <c>FITA_SAMPLE_RATE</c>, <c>FITA_METRICS</c>, <c>FITA_TRACE_PROPAGATION_TARGETS</c>,
/// <c>FITA_TRACE_ROUTINE</c>, <c>FITA_IGNORE_STATIC_ASSETS</c> and <c>FITA_ENABLED</c>) win over what comes
/// here; <c>FITA_IGNORE_PATHS</c> adds to it. In ASP.NET
/// Core, <c>builder.AddFita()</c> also reads the <c>Fita</c> section of <c>appsettings.json</c>.
/// </summary>
public sealed class FitaOptions
{
    /// <summary>The project's secret key (<c>fita_br_sec_…</c>). Better left in <c>FITA_KEY</c>. Write-only:
    /// since it cannot be read, the options in a log (Serilog's <c>{@options}</c>, <c>JsonSerializer</c>) do
    /// not show the key.</summary>
    [SuppressMessage("Design", "CA1044", Justification = "On purpose: whatever reads the properties must not get the key, and Serilog reads even one with an internal getter.")]
    [DebuggerBrowsable(DebuggerBrowsableState.Never)]
    public string? Key
    {
        set => _key = value;
    }

    [DebuggerBrowsable(DebuggerBrowsableState.Never)]
    private string? _key;

    internal string? RevealKey() => _key;

    /// <summary>The ingest URL. Without it, that of the key's region. HTTPS only (HTTP only on the machine
    /// itself).</summary>
    public string? Host { get; set; }

    /// <summary>The region of the data: <c>br</c>, <c>us</c> or <c>de</c>. Almost never needed: the key
    /// already says the region (<c>fita_br_…</c>), and if the two disagree, the key's applies (data stays in
    /// its region).</summary>
    public string? Region { get; set; }

    /// <summary>The name of the service (<c>checkout</c>, <c>api</c>…). Without it, <c>OTEL_SERVICE_NAME</c>,
    /// the name of the app's entry assembly and, last, <c>dotnet</c>.</summary>
    public string? Service { get; set; }

    /// <summary>The environment. Without it, <c>production</c>. In <c>development</c>, nothing is sent: what
    /// would go out is written to stderr.</summary>
    public string? Env { get; set; }

    /// <summary>The app's version (the commit). Without it, the provider's (<c>GITHUB_SHA</c>,
    /// <c>K_REVISION</c>…).</summary>
    public string? Release { get; set; }

    /// <summary>The minimum level of the logs: <c>debug</c>, <c>info</c>, <c>warn</c> or <c>error</c>.
    /// Without it, <c>info</c> in production and <c>debug</c> outside it.</summary>
    public string? LogLevel { get; set; }

    /// <summary><c>false</c> turns the whole SDK off (the calls carry on doing nothing).</summary>
    public bool? Enabled { get; set; }

    /// <summary>Sends the unhandled error (<c>AppDomain.UnhandledException</c>) and waits up to 2 s for it to
    /// be sent. The process ends as it would without the SDK.</summary>
    public bool CaptureUnhandled { get; set; } = true;

    /// <summary>At the end of the process and on <c>SIGTERM</c>, waits up to 2 s for what is in the queue to
    /// be sent.</summary>
    public bool FlushOnExit { get; set; } = true;

    /// <summary>What else to hide, and what to let through.</summary>
    public RedactOptions Redact { get; set; } = new();

    /// <summary>Sees and changes each item before it is sent; <c>null</c> drops the item. Redaction runs
    /// after it: a password does not get out from here either.</summary>
    public Func<FitaItem, FitaItem?>? BeforeSend { get; set; }

    /// <summary>The fraction of the requests that become traces (<c>0.1</c> = 10%), with
    /// <c>FitaSh.Tracing</c>. A request with an error always becomes a whole trace. It wins over the option
    /// of <c>FitaSh.Tracing</c>, and <c>FITA_SAMPLE_RATE</c> wins over both.</summary>
    public double? SampleRate { get; set; }

    /// <summary>The metrics: <c>all</c> (the default) sends the ones from <c>Fita.Metric</c>, the process
    /// ones (memory, CPU, GC, thread pool) and, with <c>FitaSh.AspNetCore</c>, the duration of the requests;
    /// <c>app</c>, only the ones from <c>Fita.Metric</c>; <c>off</c>, none. <c>FITA_METRICS</c> wins over
    /// this. One point per series goes out every minute, and they count towards the GB of your
    /// plan.</summary>
    public string? Metrics { get; set; }

    /// <summary>The batch: the SDK gathers items and sends them together when the interval is up, when it has
    /// the maximum number of items or when it reaches the maximum number of bytes, whichever comes first.</summary>
    public BatchOptions Batch { get; set; } = new();

    /// <summary>In the framework packages (<c>FitaSh.AspNetCore</c>): the logged-in user
    /// (<c>HttpContext.User</c>) becomes the request's <c>WithUser</c> automatically, only by the id (the
    /// <c>NameIdentifier</c> or the <c>sub</c>), never the name or the email. On by default; a
    /// <c>WithUser</c> in the code wins over it.</summary>
    public bool AutoUser { get; set; } = true;

    /// <summary>The limit of the queue, in bytes (10 MB). When full, <c>debug</c> leaves first, and errors
    /// last.</summary>
    public int? BufferBytes { get; set; }

    /// <summary>How often the flag rules are fetched (30 s), between 1 s and 1 h.</summary>
    public TimeSpan? FlagsInterval { get; set; }

    /// <summary>The cap on logs: a loop that logs without stopping does not spend the plan's GB. What goes over
    /// it is dropped, and a <c>warn</c> log says how many.</summary>
    public BurstOptions Burst { get; set; } = new();

    /// <summary>Errors that are not sent: a text that appears in the message or in <c>Type: message</c>, with
    /// the same case.</summary>
    public IList<string> IgnoreErrors { get; set; } = new List<string>();

    /// <summary>Errors that are not sent, by a regular expression over the message or
    /// <c>Type: message</c>.</summary>
    public IList<Regex> IgnoreErrorPatterns { get; set; } = new List<Regex>();

    /// <summary>The last steps of the request go with an error: its logs and the calls it made through
    /// <c>HttpClient</c>. On by default.</summary>
    public bool Breadcrumbs { get; set; } = true;

    /// <summary>Keeps the whole path of the address of each call, in the steps and in the spans. Without this,
    /// the parts that look like a token, a key, an email or an id are hidden.</summary>
    public bool BreadcrumbFullPaths { get; set; }

    /// <summary>The user's properties that are also kept in Fita. The others only decide the
    /// flags.</summary>
    public IList<string> KeepProperties { get; set; } = new List<string>();

    /// <summary>More paths that become neither a trace nor a request metric, besides <c>/health</c>,
    /// <c>/healthz</c>, <c>/ready</c>, <c>/readyz</c>, <c>/livez</c> and <c>/metrics</c>.</summary>
    public IList<string> IgnorePaths { get; set; } = new List<string>();

    /// <summary><c>true</c> traces and measures those paths too.</summary>
    public bool TraceRoutine { get; set; }

    /// <summary>A <c>GET</c> to a static file becomes neither a trace nor a request metric. On by
    /// default.</summary>
    public bool IgnoreStaticAssets { get; set; } = true;

    /// <summary>Who gets the <c>traceparent</c> in the app's HTTP calls, with <c>AddFitaTracing</c>: hosts
    /// (<c>api.example.com</c>, <c>localhost:3001</c>), <c>*.example.com</c>, beginnings of a URL or
    /// <c>*</c>. None by default: name your own services, so that the trace continues in them.</summary>
    public IList<string> TracePropagationTargets { get; set; } = new List<string>();

    /// <summary>The same as <see cref="TracePropagationTargets"/>, by a regular expression over the whole
    /// URL.</summary>
    public IList<Regex> TracePropagationPatterns { get; set; } = new List<Regex>();
}

/// <summary>The sending batch. The defaults are the limits: 1 s, 500 items and 1 MB. A value outside the
/// range becomes the nearest limit, with a warning.</summary>
public sealed class BatchOptions
{
    /// <summary>How often the batch goes out (1 s), between 0.1 s and 60 s.</summary>
    public TimeSpan? Interval { get; set; }

    /// <summary>The maximum number of items in a batch (500), between 1 and 500.</summary>
    public int? MaxItems { get; set; }

    /// <summary>The maximum number of bytes in a batch (1 MB), between 1 KB and 1 MB.</summary>
    public int? MaxBytes { get; set; }
}

/// <summary>The cap on logs. Those at <c>warn</c> and above count apart, so that a flood of <c>info</c> does
/// not take them out.</summary>
public sealed class BurstOptions
{
    /// <summary>How many logs go out in a period (10,000); <c>0</c> turns the cap off.</summary>
    public int? Max { get; set; }

    /// <summary>The period (5 s).</summary>
    public TimeSpan? Period { get; set; }
}

/// <summary>
/// Redaction (https://fita.sh/docs/sdk, "What never leaves the app"). Passwords, tokens, keys,
/// <c>authorization</c>, cookies, CPF, CNPJ and card numbers become <c>[redacted]</c>.
/// </summary>
public sealed class RedactOptions
{
    /// <summary>More fields to hide: the name contains the text (ignoring case, hyphens and
    /// underscores).</summary>
    public IList<string> Fields { get; set; } = new List<string>();

    /// <summary>More fields to hide, by a regular expression on the name.</summary>
    public IList<Regex> FieldPatterns { get; set; } = new List<Regex>();

    /// <summary>Exact names that may go out (<c>token_count</c>, <c>cpf</c>). With the name of a credential, its
    /// value goes out in the clear, and the SDK warns.</summary>
    public IList<string> Allow { get; set; } = new List<string>();

    /// <summary><c>false</c> turns off the search for card, CPF and CNPJ numbers in text. A secret in a URL
    /// (<c>?token=…</c>) stays hidden.</summary>
    public bool Patterns { get; set; } = true;
}

/// <summary>An item on its way to Fita, as <see cref="FitaOptions.BeforeSend"/> sees it.</summary>
/// <param name="Type"><c>log</c>, <c>error</c> or <c>event</c>.</param>
/// <param name="Data">What will be sent.</param>
public sealed record FitaItem(string Type, IDictionary<string, object?> Data);

/// <summary>The fields of a log, error or event: <c>new Fields { ["order"] = 88231 }</c>. An anonymous object
/// (<c>new { order = 88231 }</c>) also works.</summary>
public sealed class Fields : Dictionary<string, object?>
{
    /// <summary>An empty set of fields.</summary>
    public Fields()
        : base(StringComparer.Ordinal)
    {
    }
}
