using System;
using System.Collections.Generic;
using System.Globalization;
using FitaSh.Internal;
using Serilog.Configuration;
using Serilog.Core;
using Serilog.Events;

namespace FitaSh.Serilog
{
    /// <summary>
    /// Fita's sink: each Serilog event also goes to Fita, with the message already built, the properties as
    /// fields (<c>"order {Order} confirmed"</c> carries the field <c>Order</c>), the <c>SourceContext</c> as
    /// <c>logger</c>, the error and, inside <c>Fita.WithUser</c>, the user and the variant of each flag.
    /// </summary>
    /// <remarks>
    /// The level is Serilog's and, after it, <c>FITA_LOG_LEVEL</c>. The SDK has to be on (<c>Fita.Init</c> or
    /// <c>builder.AddFita()</c>); before that, nothing goes out. Never throws: a defect in here does not
    /// reach the app's log.
    /// </remarks>
    public sealed class FitaSink : ILogEventSink
    {
        private const int MaxDepth = 8;

        /// <inheritdoc />
        public void Emit(LogEvent logEvent)
        {
            try
            {
                if (logEvent is null) return;
                var level = logEvent.Level switch
                {
                    LogEventLevel.Verbose or LogEventLevel.Debug => "debug",
                    LogEventLevel.Information => "info",
                    LogEventLevel.Warning => "warn",
                    _ => "error",
                };
                string? logger = null;
                var fields = new List<KeyValuePair<string, object?>>(logEvent.Properties.Count);
                foreach (var (name, value) in logEvent.Properties)
                {
                    if (name == "SourceContext" && value is ScalarValue { Value: string context })
                    {
                        logger = context;
                        continue;
                    }
                    fields.Add(new(name, Plain(value, 0)));
                }
                Bridge.Log(level, Message(logEvent), fields, logger, logEvent.Exception, logEvent.MessageTemplate.Text, quoteStrings: true);
            }
            catch (Exception)
            {
                // never takes the app's log down
            }
        }

        // The built message. Serilog throws when a value does not accept the format of the hole ({Id:xyz}):
        // that does not hide the log, and the message becomes the template.
        private static string Message(LogEvent logEvent)
        {
            try
            {
                return logEvent.RenderMessage(CultureInfo.InvariantCulture);
            }
            catch (Exception)
            {
                return logEvent.MessageTemplate.Text;
            }
        }

        // Serilog's value in redaction's model: a scalar as it came, a list as a list, a structure and a
        // dictionary as a dictionary.
        private static object? Plain(LogEventPropertyValue? value, int depth)
        {
            if (depth > MaxDepth) return "[depth]";
            switch (value)
            {
                case null:
                    return null;
                case ScalarValue scalar:
                    return scalar.Value;
                case SequenceValue sequence:
                    var list = new List<object?>();
                    foreach (var item in sequence.Elements) list.Add(Plain(item, depth + 1));
                    return list;
                case StructureValue structure:
                    var map = new Dictionary<string, object?>(StringComparer.Ordinal);
                    foreach (var property in structure.Properties) map[property.Name] = Plain(property.Value, depth + 1);
                    return map;
                case DictionaryValue dictionary:
                    var entries = new Dictionary<string, object?>(StringComparer.Ordinal);
                    foreach (var (key, item) in dictionary.Elements)
                    {
                        entries[Convert.ToString(key.Value, CultureInfo.InvariantCulture) ?? ""] = Plain(item, depth + 1);
                    }
                    return entries;
                default:
                    return value.ToString();
            }
        }
    }
}

namespace Serilog
{
    using FitaSh.Serilog;

    /// <summary>Turns Fita's sink on in the app's <c>LoggerConfiguration</c>.</summary>
    /// <example>
    /// <code>
    /// Log.Logger = new LoggerConfiguration().WriteTo.Console().WriteTo.Fita().CreateLogger();
    /// </code>
    /// </example>
    public static class FitaLoggerConfigurationExtensions
    {
        /// <summary><c>.WriteTo.Fita()</c>: what the app writes through Serilog also goes to Fita. From
        /// <c>appsettings.json</c> (<c>Serilog.Settings.Configuration</c>), <c>"Using":
        /// ["FitaSh.Serilog"]</c> and <c>"WriteTo": [{ "Name": "Fita" }]</c>. Turn the SDK on with
        /// <c>Fita.Init</c> or <c>builder.AddFita()</c>.</summary>
        /// <param name="writeTo">The <c>WriteTo</c> of <c>LoggerConfiguration</c>.</param>
        /// <param name="restrictedToMinimumLevel">The minimum level that goes to Fita.</param>
        public static LoggerConfiguration Fita(this LoggerSinkConfiguration writeTo, LogEventLevel restrictedToMinimumLevel = LevelAlias.Minimum)
        {
            ArgumentNullException.ThrowIfNull(writeTo);
            return writeTo.Sink(new FitaSink(), restrictedToMinimumLevel);
        }
    }
}
