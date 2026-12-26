using System;
using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using FitaSh.Internal;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;

namespace FitaSh.Extensions.Logging;

/// <summary>
/// Fita's <c>ILoggerProvider</c>: each log from the app's <c>ILogger</c> also goes to Fita, with the name of
/// whoever wrote it (<c>logger</c>), the fields of the message (<c>"order {Order} confirmed"</c> carries the
/// field <c>Order</c>), those of <c>BeginScope</c>, the error and, inside <c>Fita.WithUser</c>, the user and
/// the variant of each flag.
/// </summary>
/// <remarks>
/// The level filter is the app's (<c>appsettings.json</c>, <c>AddFilter</c>) and, after it,
/// <c>FITA_LOG_LEVEL</c>. The SDK has to be on (<c>Fita.Init</c>); before that, nothing goes out.
/// </remarks>
[ProviderAlias("Fita")]
public sealed class FitaLoggerProvider : ILoggerProvider, ISupportExternalScope
{
    private const string HostCategory = "Microsoft.Extensions.Hosting.Internal.Host";
    private IExternalScopeProvider? _scopes;

    /// <inheritdoc />
    public ILogger CreateLogger(string categoryName) => new FitaLogger(categoryName, this);

    /// <inheritdoc />
    public void SetScopeProvider(IExternalScopeProvider scopeProvider) => _scopes = scopeProvider;

    /// <inheritdoc />
    public void Dispose()
    {
    }

    private sealed class FitaLogger(string category, FitaLoggerProvider provider) : ILogger
    {
        public IDisposable? BeginScope<TState>(TState state)
            where TState : notnull => provider._scopes?.Push(state);

        public bool IsEnabled(LogLevel logLevel) => logLevel != LogLevel.None;

        public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter)
        {
            try
            {
                var level = logLevel switch
                {
                    LogLevel.Trace or LogLevel.Debug => "debug",
                    LogLevel.Information => "info",
                    LogLevel.Warning => "warn",
                    LogLevel.Error or LogLevel.Critical => "error",
                    _ => null,
                };
                if (level is null || formatter is null) return;
                // the error that escapes from a BackgroundService: the host only writes it in its log
                if (exception is not null && category == HostCategory && eventId.Name is "BackgroundServiceFaulted") Bridge.CaptureUnhandled(exception, "background_service");
                var fields = new List<KeyValuePair<string, object?>>();
                provider._scopes?.ForEachScope(static (scope, list) => Collect(scope, list), fields);
                Collect(state, fields);
                if (eventId.Id != 0) fields.Add(new("event_id", eventId.Id));
                if (!string.IsNullOrEmpty(eventId.Name)) fields.Add(new("event_name", eventId.Name));
                var template = Template(state);
                Bridge.Log(level, Message(state, exception, formatter, template), fields, category, exception, template, quoteStrings: false);
            }
            catch (Exception)
            {
                // never takes the app's log down
            }
        }

        // The built message. An app object that throws in ToString does not hide the log: the template stays,
        // and the main package puts in the value of each hole.
        private static string Message<TState>(TState state, Exception? exception, Func<TState, Exception?, string> formatter, string? template)
        {
            try
            {
                return formatter(state, exception) ?? "";
            }
            catch (Exception)
            {
                return template ?? "";
            }
        }

        // The message template ("order {Order} confirmed"), which ILogger keeps in {OriginalFormat}.
        private static string? Template(object? state)
        {
            if (state is not IEnumerable<KeyValuePair<string, object?>> pairs) return null;
            foreach (var (key, value) in pairs)
            {
                if (key == "{OriginalFormat}") return value as string;
            }
            return null;
        }

        // The fields of the message or of a scope; a scope that throws when read keeps what it already gave.
        private static void Collect(object? state, List<KeyValuePair<string, object?>> fields)
        {
            if (state is not IEnumerable<KeyValuePair<string, object?>> pairs) return;
            try
            {
                foreach (var (key, value) in pairs)
                {
                    if (key != "{OriginalFormat}") fields.Add(new(key, value));
                }
            }
            catch (Exception)
            {
                // same here: the log goes without the rest of it
            }
        }
    }
}

/// <summary>Turns the bridge on in the app's <c>ILoggingBuilder</c>.</summary>
public static class FitaLoggingBuilderExtensions
{
    /// <summary><c>builder.Logging.AddFita()</c>: what the app writes through <c>ILogger</c> also goes to
    /// Fita. Turn the SDK on with <c>Fita.Init</c> (or use the <c>AddFita</c> of
    /// <c>FitaSh.AspNetCore</c>).</summary>
    /// <param name="builder">The app's <c>ILoggingBuilder</c>.</param>
    public static ILoggingBuilder AddFita(this ILoggingBuilder builder)
    {
        ArgumentNullException.ThrowIfNull(builder);
        foreach (var service in builder.Services)
        {
            if (service.ServiceType == typeof(ILoggerProvider) && service.ImplementationType == typeof(FitaLoggerProvider)) return builder;
        }
        builder.Services.Add(ServiceDescriptor.Singleton<ILoggerProvider, FitaLoggerProvider>());
        return builder;
    }

    /// <summary>Without dependency injection: <c>loggerFactory.AddFita()</c>.</summary>
    /// <param name="factory">The app's <c>ILoggerFactory</c>.</param>
    [SuppressMessage("Reliability", "CA2000", Justification = "The provider now belongs to the ILoggerFactory, which disposes of it.")]
    public static ILoggerFactory AddFita(this ILoggerFactory factory)
    {
        ArgumentNullException.ThrowIfNull(factory);
        factory.AddProvider(new FitaLoggerProvider());
        return factory;
    }
}
