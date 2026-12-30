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
    private readonly record struct Step(DateTimeOffset At, string Text, string? Level = null, string? Method = null, int? Status = null, bool Query = false);

    private readonly Step[] _steps = new Step[Max];
    private int _count;

    /// <summary>A log the app wrote, without its fields. The logger says when it is a query's.</summary>
    // the text gets into one line only if there is an error: a log does not pay for it
    public void Log(string level, string message, string? logger, Policy policy)
    {
        var query = DriverText.IsQueryLogger(logger);
        // a long one is not kept: what ends a value may be far from the piece that goes
        var text = message.Length <= MaxText * 4 ? message : Clean(Utf16.Cut(message, Redact.MaxString), query, policy);
        Add(new(DateTimeOffset.UtcNow, text, Level: level == "warn" ? "warning" : level, Query: query));
    }

    // before the cut, which could leave half a password, and with the lines, by which a driver's are known
    private static string Clean(string text, bool query, Policy policy) => Short(Redact.AroundSecrets(text, policy, it => DriverText.Clean(it, new(false, query))));

    /// <summary>An HTTP call the app made, with the address already clean (<see cref="Address"/>).</summary>
    public void Call(string method, string url, int? status) => Add(new(DateTimeOffset.UtcNow, url, Method: method, Status: status));

    private void Add(Step step)
    {
        lock (_steps) _steps[_count++ % Max] = step;
    }

    /// <summary>The steps in Sentry's format, the oldest first.</summary>
    public List<object?> Values(Policy policy)
    {
        lock (_steps)
        {
            return [.. Enumerable.Range(Math.Max(0, _count - Max), Math.Min(_count, Max)).Select(i => Value(_steps[i % Max], policy))];
        }
    }

    private static Dictionary<string, object?> Value(Step step, Policy policy)
    {
        var value = new Dictionary<string, object?> { ["timestamp"] = Time.Unix(step.At), ["category"] = step.Level is null ? "http" : "log" };
        if (step.Level is not null)
        {
            value["level"] = step.Level;
            value["message"] = Clean(step.Text, step.Query, policy);
            return value;
        }
        var data = new Dictionary<string, object?> { ["method"] = step.Method, ["url"] = step.Text };
        if (step.Status is { } status) data["status_code"] = (long)status;
        value["type"] = "http";
        value["data"] = data;
        return value;
    }

    private static readonly char[] AsciiSpaces = [' ', '\t', '\n', '\v', '\f', '\r'];

    /// <summary>The text in one line, up to 300 characters. An unusual space stays: it may be part of a secret, and a plain
    /// one would end it before the redaction.</summary>
    internal static string Short(string text)
    {
        var line = string.Join(' ', text.Split(AsciiSpaces, StringSplitOptions.RemoveEmptyEntries));
        return line.Length > MaxText ? Utf16.Cut(line, MaxText - 1) + "…" : line;
    }
}
