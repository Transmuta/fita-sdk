using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

namespace FitaSh;

/// <summary>
/// What each log, error and event carries, and the path of each one to the queue: <c>BeforeSend</c>, then
/// redaction.
/// </summary>
internal sealed class Items(Config c, Guard guard, People people, Lanes lanes)
{
    private static readonly int ErrorPriority = Levels.Of("error");

    // the exposure leaves a full queue before an event the app sent
    private const int ExposurePriority = 1;
    private const int EventPriority = 2;

    private readonly Burst _burst = new(c.Burst.Max, (long)c.Burst.Period.TotalMilliseconds);

    // the event each error became: the same object goes only once
    private readonly ConditionalWeakTable<Exception, string> _sent = [];

    // ----- logs -----

    /// <summary>A log from the app.</summary>
    public void Log(string level, string? message, object? fields)
    {
        if (Levels.Of(level) < c.MinLevel || !Admit(level, message ?? "", null)) return;
        SendLog(level, message ?? "", FieldsOf(fields), null);
    }

    /// <summary>A log that came from a logging library, with the message template, if it has one.</summary>
    public void FromLogger(string level, string message, IEnumerable<KeyValuePair<string, object?>>? fields, string? logger, Exception? error, string? template, bool quoteStrings)
    {
        // a line the app wrote as JSON has a level and fields of its own
        var line = LogLines.Read(message);
        level = line?.Level ?? level;
        if (Levels.Of(level) < c.MinLevel) return;
        var data = Redact.Fields(fields);
        if (line is { } own)
        {
            message = own.Message;
            foreach (var (name, value) in own.Fields) data[name] = value;
        }
        // the secret the library put in the message text, through a hole in the template, leaves it
        else if (template is not null)
        {
            message = Templates.Rewrite(template, data, c.Policy, quoteStrings, CultureInfo.CurrentCulture) ?? message;
        }
        message = DriverText.CleanCommand(WithoutStatementValues(message, data, c.Policy), data);
        DriverText.CleanFields(data, logger, c.Policy);
        if (!Admit(level, message, logger)) return;
        if (error is not null) data["error"] = Errors.Describe(error);
        SendLog(level, message, data, logger);
    }

    // Entity Framework and Npgsql log each statement, in a field and in the message, with the values the app wrote in
    // it by hand: the statement stays, without them (DriverText).
    private static string WithoutStatementValues(string message, Dictionary<string, object?> data, Policy policy)
    {
        foreach (var name in StatementFields)
        {
            if (data.GetValueOrDefault(name) is not string statement) continue;
            var clean = Redact.AroundSecrets(statement, policy, text => DriverText.Statement(text));
            if (clean == statement) continue;
            data[name] = clean;
            message = message.Replace(statement, clean, StringComparison.Ordinal);
            // Serilog writes a text in the message with its quotes escaped
            message = message.Replace(statement.Replace("\"", "\\\""), clean.Replace("\"", "\\\""), StringComparison.Ordinal);
        }
        return message;
    }

    private static readonly string[] StatementFields = ["commandText", "CommandText"];

    // An error in place of the fields has none to spread, and would be lost.
    private static Dictionary<string, object?> FieldsOf(object? fields) =>
        fields is Exception error ? new(StringComparer.Ordinal) { ["error"] = Errors.Describe(error) } : Redact.Fields(fields);

    // The step of the request, and whether the burst cap lets the log out.
    private bool Admit(string level, string message, string? logger)
    {
        if (c.Breadcrumbs) people.Around?.Trail.Log(level, message, logger, c.Policy);
        var keep = _burst.Admit(Environment.TickCount64, Levels.Of(level) >= Levels.Of("warn"), out var dropped);
        if (dropped > 0) SayDropped(dropped);
        return keep;
    }

    /// <summary>Says how many logs the burst cap dropped, on a <c>Flush</c>.</summary>
    public void SayDropped()
    {
        var dropped = _burst.Drain();
        if (dropped > 0) SayDropped(dropped);
    }

    private void SayDropped(int dropped)
    {
        var message = Burst.Message(dropped);
        guard.Warn("burst", message + " (the Burst option). The ones over it do not reach Fita.");
        Queue("warn", message, new(StringComparer.Ordinal) { ["fita.dropped"] = (long)dropped }, null);
    }

    private void SendLog(string level, string message, Dictionary<string, object?> data, string? logger)
    {
        if (people.Around?.Fields is { } around)
        {
            foreach (var (name, value) in around) data.TryAdd(name, value);
        }
        Queue(level, message, data, logger);
    }

    // What the SDK sets wins over an app field with the same name.
    private void Queue(string level, string message, Dictionary<string, object?> data, string? logger)
    {
        data["service"] = c.Service;
        data["env"] = c.Env;
        if (c.Release is not null) data["release"] = c.Release;
        if (people.Current() is { } person)
        {
            data["user_id"] = person.Id;
            person.AddFlagsTo(data);
        }
        if (ActiveSpan.Ids() is { } span)
        {
            data["trace_id"] = span.TraceId;
            data["span_id"] = span.SpanId;
        }
        data["dt"] = Time.Iso(DateTimeOffset.UtcNow);
        data["level"] = level;
        data["message"] = message;
        if (!string.IsNullOrEmpty(logger)) data["logger"] = logger;
        Send(lanes.Logs, "log", data, Levels.Of(level), Json.Bytes);
    }

    // ----- errors -----

    /// <summary>An error, with the chain and the stack. Returns the event id: that of the first time, for one
    /// already sent, or <c>null</c> for one the app chose to ignore.</summary>
    /// <param name="error">The error.</param>
    /// <param name="fields">The app's fields.</param>
    /// <param name="handled">Whether the app handled it.</param>
    /// <param name="mechanism">What caught it.</param>
    /// <param name="method">The method of the request it broke.</param>
    /// <param name="route">The route template of that request, never the address.</param>
    public string? Error(Exception? error, object? fields, bool handled, string mechanism, string? method = null, string? route = null)
    {
        var id = Errors.EventId();
        if (error is not null)
        {
            if (c.IgnoreErrors.Has(Errors.TypeName(error), Errors.Message(error))) return null;
            // one the app handled and threw again comes back as unhandled
            var before = _sent.GetValue(error, _ => id);
            if (before != id) return before;
        }
        var (person, around, activity) = error is null ? (people.Current(), people.Around, ActiveSpan.Current()) : people.Of(error);
        var values = Errors.ExceptionValues(error);
        values[^1]["mechanism"] = new Dictionary<string, object?> { ["type"] = mechanism, ["handled"] = handled };
        var tags = new Dictionary<string, object?> { ["service"] = c.Service };
        var contexts = new Dictionary<string, object?>
        {
            ["runtime"] = new Dictionary<string, object?> { ["name"] = ".NET", ["version"] = Environment.Version.ToString() },
            ["os"] = new Dictionary<string, object?> { ["name"] = OsName() },
        };
        if (ActiveSpan.Ids(activity) is { } span) contexts["trace"] = new Dictionary<string, object?> { ["trace_id"] = span.TraceId, ["span_id"] = span.SpanId };
        var evt = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["event_id"] = id,
            ["timestamp"] = Time.Unix(DateTimeOffset.UtcNow),
            ["platform"] = "csharp",
            ["level"] = "error",
            ["environment"] = c.Env,
            ["server_name"] = c.ServerName,
            ["exception"] = new Dictionary<string, object?> { ["values"] = values.Cast<object?>().ToList() },
            ["tags"] = tags,
            ["extra"] = Extra(error, fields, around),
            ["contexts"] = contexts,
            ["sdk"] = Client.Sdk,
        };
        if (c.Release is not null) evt["release"] = c.Release;
        if (c.Breadcrumbs && around?.Trail.Values(c.Policy) is { Count: > 0 } steps) evt["breadcrumbs"] = new Dictionary<string, object?> { ["values"] = steps };
        if (method is not null || route is not null)
        {
            var request = new Dictionary<string, object?>();
            if (method is not null) request["method"] = Utf16.Cut(method, 16);
            if (route is not null) request["url"] = Utf16.Cut(route, 2000);
            evt["request"] = request;
        }
        if (person is not null)
        {
            person.AddFlagsTo(tags);
            var user = new Dictionary<string, object?> { ["id"] = person.Id };
            if (person.Person.Email is { } email) user["email"] = email;
            evt["user"] = user;
        }
        if (error is not null) ActiveSpan.RecordError(activity, error);
        Send(lanes.Errors, "error", evt, ErrorPriority, clean =>
        {
            // the id the app received is the one that goes, even if BeforeSend touches it
            clean["event_id"] = id;
            return Errors.Envelope(clean, Client.Sdk);
        });
        return id;
    }

    // What the app said around it, then what the error says of itself, then what the app says of the error.
    private static Dictionary<string, object?> Extra(Exception? error, object? fields, Surroundings? around)
    {
        var extra = around?.Fields is { } outer ? new Dictionary<string, object?>(outer, StringComparer.Ordinal) : new(StringComparer.Ordinal);
        if (error is not null)
        {
            foreach (var (name, value) in ErrorDetails.Of(error)) extra["error." + name] = value;
        }
        foreach (var (name, value) in FieldsOf(fields)) extra[name] = value;
        return extra;
    }

    private static string OsName()
    {
        if (OperatingSystem.IsLinux()) return "linux";
        if (OperatingSystem.IsWindows()) return "windows";
        if (OperatingSystem.IsMacOS()) return "macos";
        return RuntimeInformation.OSDescription;
    }

    // ----- events -----

    /// <summary>Who the user is.</summary>
    public void Identify(string id, Person person) =>
        SendEvent(new(StringComparer.Ordinal) { ["type"] = "identify", ["traits"] = person.Kept(c.KeepProperties) }, id, EventPriority);

    /// <summary>An event from the app. Its page is the route template of the request, never the
    /// address.</summary>
    public void Track(string name, object? properties)
    {
        var data = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["type"] = "event",
            ["name"] = Utf16.Cut(name, 200),
            ["properties"] = Redact.Fields(properties),
        };
        if (people.Around?.Route?.Template is { Length: > 0 } route) data["path"] = route;
        SendEvent(data, people.Current()?.Id, EventPriority);
    }

    /// <summary>The user saw the variant of a flag.</summary>
    public void Exposure(string flag, string variant, string id) => SendEvent(
        new(StringComparer.Ordinal) { ["type"] = "exposure", ["flag"] = flag, ["variant"] = variant },
        id,
        ExposurePriority);

    // In server-side Analytics, the device is the user (or "server", without one), and the visit, the server.
    private void SendEvent(Dictionary<string, object?> data, string? person, int priority)
    {
        if (person is not null) data["person_id"] = Utf16.Cut(person, 128);
        data["visitor_id"] = person is null ? "server" : Utf16.Cut(person, 64);
        data["session_id"] = "server";
        data["env"] = c.Env;
        data["dt"] = Time.Iso(DateTimeOffset.UtcNow);
        Send(lanes.Events, "event", data, priority, Json.Bytes);
    }

    // ----- the path to the queue -----

    private void Send(Lane lane, string type, Dictionary<string, object?> data, int priority, Func<Dictionary<string, object?>, byte[]> toBytes)
    {
        if (Prepare(type, data) is not { } ready) return;
        if (c.DryRun) guard.Print("(development, not sent) " + type + " " + Json.Write(ready));
        else lane.Push(toBytes(ready), priority);
    }

    // The item after BeforeSend and redaction, or null when the app drops it.
    private Dictionary<string, object?>? Prepare(string type, Dictionary<string, object?> data)
    {
        IDictionary<string, object?>? current = data;
        if (c.BeforeSend is not null)
        {
            try
            {
                current = c.BeforeSend(new FitaItem(type, data))?.Data;
            }
            catch (Exception error)
            {
                guard.Warn("before_send", "BeforeSend threw an error, and the item was sent without it: " + Errors.Message(error));
            }
        }
        return current is null ? null : Redact.CleanItem(type, current, c.Policy) as Dictionary<string, object?>;
    }
}
