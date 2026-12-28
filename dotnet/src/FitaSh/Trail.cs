using System;
using System.Collections.Generic;
using System.Linq;

namespace FitaSh;

/// <summary>
/// The last steps of a request before an error, which go along with it (<c>contract/breadcrumbs.json</c>):
/// the logs the app wrote and the HTTP calls it made. One per request, never per process, which would put one
/// user's steps on another user's error; the request's parallel tasks share it.
/// </summary>
internal sealed class Trail
{
    private const int Max = 50;
    private const int MaxText = 300;

    // a log has the level; a call, the method
    private readonly record struct Step(DateTimeOffset At, string Text, string? Level = null, string? Method = null, int? Status = null);

    private readonly Step[] _steps = new Step[Max];
    private int _count;

    /// <summary>A log the app wrote, without its fields.</summary>
    // the text gets into one line only if there is an error: a log does not pay for it
    public void Log(string level, string message) => Add(new(DateTimeOffset.UtcNow, Utf16.Cut(message, MaxText * 4), Level: level == "warn" ? "warning" : level));

    /// <summary>An HTTP call the app made, with the address already clean (<see cref="Address"/>).</summary>
    public void Call(string method, string url, int? status) => Add(new(DateTimeOffset.UtcNow, url, Method: method, Status: status));

    private void Add(Step step)
    {
        lock (_steps) _steps[_count++ % Max] = step;
    }

    /// <summary>The steps in Sentry's format, the oldest first.</summary>
    public List<object?> Values()
    {
        lock (_steps)
        {
            return [.. Enumerable.Range(Math.Max(0, _count - Max), Math.Min(_count, Max)).Select(i => Value(_steps[i % Max]))];
        }
    }

    private static Dictionary<string, object?> Value(Step step)
    {
        var value = new Dictionary<string, object?> { ["timestamp"] = Time.Unix(step.At), ["category"] = step.Level is null ? "http" : "log" };
        if (step.Level is not null)
        {
            value["level"] = step.Level;
            // before the cut, which could leave half a password, and with the lines, by which a driver's are known
            value["message"] = Short(DriverText.Clean(step.Text));
            return value;
        }
        var data = new Dictionary<string, object?> { ["method"] = step.Method, ["url"] = step.Text };
        if (step.Status is { } status) data["status_code"] = (long)status;
        value["type"] = "http";
        value["data"] = data;
        return value;
    }

    /// <summary>The text in one line, up to 300 characters.</summary>
    internal static string Short(string text)
    {
        var line = string.Join(' ', text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
        return line.Length > MaxText ? Utf16.Cut(line, MaxText - 1) + "…" : line;
    }
}
