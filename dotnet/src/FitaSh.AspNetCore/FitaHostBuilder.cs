using System;
using System.Collections.Generic;
using System.Globalization;
using System.Text.RegularExpressions;
using FitaSh.AspNetCore;
using FitaSh.Internal;
using Microsoft.AspNetCore.Hosting;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;

namespace FitaSh;

/// <summary>Fita in ASP.NET Core in one step.</summary>
/// <example>
/// <code>
/// using FitaSh;
///
/// var builder = WebApplication.CreateBuilder(args);
/// builder.AddFita(o => o.Service = "checkout"); // the key comes from Fita:Key in appsettings or from FITA_KEY
/// var app = builder.Build();
/// </code>
/// </example>
public static class FitaHostBuilderExtensions
{
    /// <summary>
    /// Turns the SDK on and fits it into the app: what the app writes through <c>ILogger</c> goes to Fita, an
    /// error that escapes from a request too (the middleware goes in by itself at the start of the pipeline,
    /// without <c>app.UseFita()</c>), the logged-in user (<c>HttpContext.User</c>) becomes the request's
    /// user, and, when the host stops, the SDK waits up to 2 s for the sending.
    /// </summary>
    /// <remarks>
    /// The configuration comes, from what wins to what loses: the <c>FITA_*</c> variables,
    /// <paramref name="configure"/>, the <c>Fita</c> section of the app's configuration
    /// (<c>appsettings.json</c>, <c>Fita__Key</c>…) and, for the environment, the host's (<c>Development</c>
    /// becomes <c>development</c>, which writes to the console and does not send).
    /// </remarks>
    /// <param name="builder">The app's builder (<c>WebApplication.CreateBuilder</c>).</param>
    /// <param name="configure">Changes the configuration before turning on.</param>
    public static TBuilder AddFita<TBuilder>(this TBuilder builder, Action<FitaOptions>? configure = null)
        where TBuilder : IHostApplicationBuilder
    {
        ArgumentNullException.ThrowIfNull(builder);
        foreach (var service in builder.Services)
        {
            if (service.ServiceType == typeof(FitaStartupFilter))
            {
                Bridge.Warn("init:twice", "builder.AddFita() was called again; the first one stays.");
                return builder;
            }
        }
        Fita.Init(options =>
        {
            FitaConfiguration.Read(builder.Configuration.GetSection("Fita"), options);
            if (string.IsNullOrWhiteSpace(options.Env) && builder.Environment?.EnvironmentName is { Length: > 0 } name)
                options.Env = name.ToLowerInvariant();
            configure?.Invoke(options);
        });
        FitaAspNetCoreExtensions.AddServices(builder.Services);
        builder.Services.AddSingleton<FitaStartupFilter>();
        builder.Services.Insert(0, ServiceDescriptor.Transient<IStartupFilter>(sp => sp.GetRequiredService<FitaStartupFilter>()));
        return builder;
    }
}

/// <summary>The <c>Fita</c> section of the app's configuration, read without reflection (it works in AOT). A
/// value that cannot be read is left out, with a warning.</summary>
internal static class FitaConfiguration
{
    public static void Read(IConfiguration section, FitaOptions o)
    {
        string? Text(string key) => section[key] is { } v && !string.IsNullOrWhiteSpace(v) ? v.Trim() : null;

        void Bool(string key, Action<bool> set)
        {
            if (Text(key) is not { } v) return;
            if (bool.TryParse(v, out var b)) set(b);
            else Warn(key, v, "true or false");
        }

        void Int(string key, Action<int> set)
        {
            if (Text(key) is not { } v) return;
            if (int.TryParse(v, NumberStyles.Integer, CultureInfo.InvariantCulture, out var n)) set(n);
            else Warn(key, v, "an integer");
        }

        void Time(string key, Action<TimeSpan> set)
        {
            if (Text(key) is not { } v) return;
            if (TimeSpan.TryParse(v, CultureInfo.InvariantCulture, out var t)) set(t);
            else Warn(key, v, "a time like 00:00:01");
        }

        void Texts(string key, IList<string> list)
        {
            foreach (var one in section.GetSection(key).GetChildren())
            {
                if (one.Value?.Trim() is { Length: > 0 } text) list.Add(text);
            }
        }

        void Patterns(string key, IList<Regex> list)
        {
            var texts = new List<string>();
            Texts(key, texts);
            foreach (var pattern in texts)
            {
                try
                {
                    list.Add(new Regex(pattern, RegexOptions.CultureInvariant, TimeSpan.FromMilliseconds(50)));
                }
                catch (ArgumentException)
                {
                    Warn(key, pattern, "a regular expression");
                }
            }
        }

        if (Text("Key") is { } key) o.Key = key;
        o.Host = Text("Host") ?? o.Host;
        o.Region = Text("Region") ?? o.Region;
        o.Service = Text("Service") ?? o.Service;
        o.Env = Text("Env") ?? o.Env;
        o.Release = Text("Release") ?? o.Release;
        o.LogLevel = Text("LogLevel") ?? o.LogLevel;
        o.Metrics = Text("Metrics") ?? o.Metrics;
        Bool("Enabled", v => o.Enabled = v);
        Bool("CaptureUnhandled", v => o.CaptureUnhandled = v);
        Bool("FlushOnExit", v => o.FlushOnExit = v);
        Bool("AutoUser", v => o.AutoUser = v);
        if (Text("SampleRate") is { } rate)
        {
            if (double.TryParse(rate, NumberStyles.Float, CultureInfo.InvariantCulture, out var r)) o.SampleRate = r;
            else Warn("SampleRate", rate, "a number between 0 and 1, with a decimal point");
        }
        Time("Batch:Interval", v => o.Batch.Interval = v);
        Int("Batch:MaxItems", v => o.Batch.MaxItems = v);
        Int("Batch:MaxBytes", v => o.Batch.MaxBytes = v);
        Int("BufferBytes", v => o.BufferBytes = v);
        Time("FlagsInterval", v => o.FlagsInterval = v);
        Int("Burst:Max", v => o.Burst.Max = v);
        Time("Burst:Period", v => o.Burst.Period = v);
        Bool("Breadcrumbs", v => o.Breadcrumbs = v);
        Bool("BreadcrumbFullPaths", v => o.BreadcrumbFullPaths = v);
        Bool("TraceRoutine", v => o.TraceRoutine = v);
        Bool("IgnoreStaticAssets", v => o.IgnoreStaticAssets = v);
        Bool("Redact:Patterns", v => o.Redact.Patterns = v);
        Texts("Redact:Fields", o.Redact.Fields);
        Texts("Redact:Allow", o.Redact.Allow);
        Texts("IgnoreErrors", o.IgnoreErrors);
        Texts("KeepProperties", o.KeepProperties);
        Texts("IgnorePaths", o.IgnorePaths);
        Texts("TracePropagationTargets", o.TracePropagationTargets);
        Patterns("Redact:FieldPatterns", o.Redact.FieldPatterns);
        Patterns("IgnoreErrorPatterns", o.IgnoreErrorPatterns);
        Patterns("TracePropagationPatterns", o.TracePropagationPatterns);
    }

    private static void Warn(string key, string value, string expected) =>
        Bridge.Warn("config:" + key, "Fita:" + key + " = \"" + value + "\" is not " + expected + ": it is ignored.");
}
