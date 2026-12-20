using System;
using System.Collections.Generic;
using FitaSh.Internal;
using NLog;
using NLog.Targets;

namespace FitaSh.NLog;

/// <summary>
/// Fita's target: each NLog log also goes to Fita, with the message already built, the properties of the
/// event and of the scope as fields (<c>"order {Order} confirmed"</c> carries the field <c>Order</c>), the
/// name of the logger, the error and, inside <c>Fita.WithUser</c>, the user and the variant of each flag.
/// </summary>
/// <remarks>
/// In code, <c>config.AddRuleForAllLevels(new FitaTarget())</c>. In <c>nlog.config</c>,
/// <c>&lt;extensions&gt;&lt;add assembly="FitaSh.NLog" /&gt;&lt;/extensions&gt;</c> and a target with
/// <c>type="Fita"</c>. The level is that of NLog's rules and, after it, <c>FITA_LOG_LEVEL</c>. The SDK has to
/// be on (<c>Fita.Init</c> or <c>builder.AddFita()</c>); before that, nothing goes out. Never throws.
/// </remarks>
[Target("Fita")]
public sealed class FitaTarget : TargetWithContext
{
    // NLog 5 puts the text of a hole between quotes; 6 does not.
    private static readonly bool QuoteStrings = typeof(LogEventInfo).Assembly.GetName().Version?.Major < 6;

    /// <summary>A new target, with the properties of the event and of the scope.</summary>
    public FitaTarget()
    {
        Name = "fita";
        IncludeEventProperties = true;
        IncludeScopeProperties = true;
    }

    /// <inheritdoc />
    protected override void Write(LogEventInfo logEvent)
    {
        try
        {
            if (logEvent is null) return;
            var level = logEvent.Level.Ordinal switch
            {
                0 or 1 => "debug",
                2 => "info",
                3 => "warn",
                4 or 5 => "error",
                _ => null,
            };
            if (level is null) return;
            var fields = new List<KeyValuePair<string, object?>>();
            foreach (var (key, value) in GetAllProperties(logEvent))
            {
                if (key is not null) fields.Add(new(key, value));
            }
            // the template: only named holes match a field (the {0} of string.Format does not become a field)
            Bridge.Log(level, logEvent.FormattedMessage ?? "", fields, logEvent.LoggerName, logEvent.Exception, logEvent.Message, QuoteStrings);
        }
        catch (Exception)
        {
            // never takes the app's log down
        }
    }
}
