using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Text.Json;

namespace FitaSh;

/// <summary>
/// A log line the app wrote as JSON, which becomes a log with its own level and fields
/// (<c>contract/log-lines.json</c>, version 2).
/// </summary>
internal static class LogLines
{
    internal const int MaxBytes = 65_536;

    // The names loggers give the message, the level and the time, in order.
    internal static readonly string[] MessageNames = ["message", "msg", "@m", "short_message"];
    internal static readonly string[] LevelNames = ["level", "severity", "lvl", "levelname", "loglevel", "@l", "log.level"];
    internal static readonly string[] TimeNames = ["timestamp", "time", "ts", "@t", "@timestamp"];

    internal static readonly Dictionary<string, string> Levels = new(StringComparer.OrdinalIgnoreCase)
    {
        ["debug"] = "debug",
        ["dbug"] = "debug",
        ["trace"] = "debug",
        ["verbose"] = "debug",
        ["silly"] = "debug",
        ["fine"] = "debug",
        ["finer"] = "debug",
        ["finest"] = "debug",
        ["info"] = "info",
        ["information"] = "info",
        ["informational"] = "info",
        ["notice"] = "info",
        ["http"] = "info",
        ["log"] = "info",
        ["config"] = "info",
        ["warn"] = "warn",
        ["warning"] = "warn",
        ["error"] = "error",
        ["eror"] = "error",
        ["err"] = "error",
        ["severe"] = "error",
        ["fatal"] = "error",
        ["panic"] = "error",
        ["dpanic"] = "error",
        ["crit"] = "error",
        ["critical"] = "error",
        ["alert"] = "error",
        ["emerg"] = "error",
        ["emergency"] = "error",
    };

    private static readonly HashSet<string> Envelope = [.. MessageNames, .. LevelNames, .. TimeNames];

    /// <summary>The log in the line, or <c>null</c> when the line is not a JSON object. The level is
    /// <c>null</c> when the line does not say it.</summary>
    public static (string Message, string? Level, Dictionary<string, object?> Fields)? Read(string line)
    {
        if (line.Length is 0 or > MaxBytes || !(line[0] == '{' || char.IsWhiteSpace(line[0]))) return null;
        var text = line.Trim();
        if (!text.StartsWith('{') || !text.EndsWith('}')) return null;
        var bytes = Encoding.UTF8.GetBytes(text);
        if (bytes.Length > MaxBytes) return null;
        try
        {
            if (Json.Parse(bytes) is not Dictionary<string, object?> record) return null;
            var message = MessageNames.Select(name => record.GetValueOrDefault(name) as string).FirstOrDefault(m => !string.IsNullOrEmpty(m));
            var level = LevelNames.Select(name => LevelOf(record.GetValueOrDefault(name))).FirstOrDefault(l => l is not null);
            foreach (var name in Envelope) record.Remove(name);
            return (message ?? text, level, record);
        }
        catch (JsonException)
        {
            // a sentence with braces
            return null;
        }
    }

    // The level by name, or by pino's number.
    private static string? LevelOf(object? raw) => raw switch
    {
        string name => Levels.GetValueOrDefault(name),
        long or double => Convert.ToDouble(raw, System.Globalization.CultureInfo.InvariantCulture) switch
        {
            >= 50 => "error",
            >= 40 => "warn",
            >= 30 => "info",
            _ => "debug",
        },
        _ => null,
    };
}
