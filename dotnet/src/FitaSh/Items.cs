using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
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

    // ----- logs -----

    /// <summary>A log from the app.</summary>
    public void Log(string level, string? message, object? fields)
    {
        if (Levels.Of(level) >= c.MinLevel) SendLog(level, message, Redact.Fields(fields), null);
    }

    /// <summary>A log that came from a logging library, with the message template, if it has one.</summary>
    public void FromLogger(string level, string message, IEnumerable<KeyValuePair<string, object?>>? fields, string? logger, Exception? error, string? template, bool quoteStrings)
    {
        if (Levels.Of(level) < c.MinLevel) return;
        var data = Redact.Fields(fields);
        // the secret the library put in the message text, through a hole in the template, leaves it
        if (template is not null) message = Templates.Rewrite(template, data, c.Policy, quoteStrings, CultureInfo.CurrentCulture) ?? message;
        if (error is not null) data["error"] = Errors.Describe(error);
        SendLog(level, message, data, logger);
    }

    // What the SDK sets wins over an app field with the same name.
    private void SendLog(string level, string? message, Dictionary<string, object?> data, string? logger)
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
        data["message"] = message ?? "";
        if (!string.IsNullOrEmpty(logger)) data["logger"] = logger;
        Send(lanes.Logs, "log", data, Levels.Of(level), Json.Bytes);
    }

    // ----- errors -----

    /// <summary>An error, with the chain and the stack. Returns the event id.</summary>
    /// <param name="error">The error.</param>
    /// <param name="fields">The app's fields.</param>
    /// <param name="handled">Whether the app handled it.</param>
    /// <param name="mechanism">What caught it.</param>
    public string Error(Exception error, object? fields, bool handled, string mechanism)
    {
        var id = Errors.EventId();
        var values = Errors.ExceptionValues(error);
        values[^1]["mechanism"] = new Dictionary<string, object?> { ["type"] = mechanism, ["handled"] = handled };
        var tags = new Dictionary<string, object?> { ["service"] = c.Service };
        var contexts = new Dictionary<string, object?>
        {
            ["runtime"] = new Dictionary<string, object?> { ["name"] = ".NET", ["version"] = Environment.Version.ToString() },
            ["os"] = new Dictionary<string, object?> { ["name"] = OsName() },
        };
        if (ActiveSpan.Ids() is { } span) contexts["trace"] = new Dictionary<string, object?> { ["trace_id"] = span.TraceId, ["span_id"] = span.SpanId };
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
            ["extra"] = Redact.Fields(fields),
            ["contexts"] = contexts,
            ["sdk"] = Client.Sdk,
        };
        if (c.Release is not null) evt["release"] = c.Release;
        if (people.Current() is { } person)
        {
            person.AddFlagsTo(tags);
            var user = new Dictionary<string, object?> { ["id"] = person.Id };
            if (person.Email is { } email) user["email"] = email;
            evt["user"] = user;
        }
        ActiveSpan.RecordError(error);
        Send(lanes.Errors, "error", evt, ErrorPriority, clean =>
        {
            // the id the app received is the one that goes, even if BeforeSend touches it
            clean["event_id"] = id;
            return Errors.Envelope(clean, Client.Sdk);
        });
        return id;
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
    public void Identify(string id, string? email, string? company)
    {
        var traits = new Dictionary<string, object?>(StringComparer.Ordinal);
        if (email is not null) traits["email"] = email;
        if (company is not null) traits["company"] = company;
        SendEvent(new(StringComparer.Ordinal) { ["type"] = "identify", ["traits"] = traits }, id, EventPriority);
    }

    /// <summary>An event from the app.</summary>
    public void Track(string name, object? properties) => SendEvent(
        new(StringComparer.Ordinal)
        {
            ["type"] = "event",
            ["name"] = Utf16.Cut(name, 200),
            ["properties"] = Redact.Fields(properties),
        },
        people.Current()?.Id,
        EventPriority);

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
