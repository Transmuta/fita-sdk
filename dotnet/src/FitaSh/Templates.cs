using System;
using System.Collections;
using System.Collections.Generic;
using System.Text;

namespace FitaSh;

/// <summary>
/// The message of a structured log (<c>ILogger</c>, Serilog, NLog) with the value of each hole in the
/// template already redacted. The library builds the message with the raw values: <c>"login {Password}"</c>
/// would go out with the password in the text, and <c>"{@Customer}"</c> with every property of the object.
/// When a hole carries a secret name, a text that redaction changed or an object, the message is built again
/// from the template; otherwise, the library's stays, the same as the console's.
/// </summary>
internal static class Templates
{
    // A piece of the template: the text as it came and, if it is a hole, its name and format.
    private readonly record struct Part(string Text, string? Hole, string? Format);

    /// <summary>The message built again, or <c>null</c> when the library's is already safe.</summary>
    public static string? Rewrite(string? template, IEnumerable<KeyValuePair<string, object?>> fields, Policy policy, bool quoteStrings, IFormatProvider culture)
    {
        if (string.IsNullOrEmpty(template) || template.IndexOf('{', StringComparison.Ordinal) < 0) return null;
        var parts = Parse(template);
        var values = new Dictionary<string, object?>(StringComparer.Ordinal);
        foreach (var (key, value) in fields)
        {
            // ILogger keeps the @ and the $ in the field's name ("@Order"); Serilog and NLog do not
            if (key is not null) values[key.TrimStart('@', '$')] = value;
        }
        var holes = new Dictionary<string, object?>(StringComparer.Ordinal);
        foreach (var part in parts)
        {
            if (part.Hole is { } name && values.TryGetValue(name, out var value)) holes[name] = value;
        }
        if (holes.Count == 0) return null;
        if (Redact.Clean(holes, policy) is not Dictionary<string, object?> cleaned) return null;
        var needed = false;
        foreach (var (name, original) in holes)
        {
            if (!IsScalar(original) || Changed(original, Cleaned(cleaned, name))) needed = true;
        }
        if (!needed) return null;
        var output = new StringBuilder(template.Length + 16);
        foreach (var part in parts)
        {
            if (part.Hole is not { } name || !holes.TryGetValue(name, out var original))
            {
                output.Append(part.Text);
                continue;
            }
            var clean = Cleaned(cleaned, name);
            if (!IsScalar(original)) output.Append(clean is string s ? s : Json.Write(clean));
            else if (Changed(original, clean)) output.Append(clean as string ?? "");
            else output.Append(Scalar(original, part.Format, quoteStrings, culture));
        }
        return output.ToString();
    }

    // a hole with a secret in its own name went out under another name: its value does not appear
    private static object? Cleaned(Dictionary<string, object?> cleaned, string name) => cleaned.TryGetValue(name, out var v) ? v : Redact.Redacted;

    // Whether redaction took something out. A date, an id or an enum come out of it as text without having
    // lost anything, and the message keeps the format the app chose ({Time:HH:mm}).
    private static bool Changed(object? original, object? cleaned) => cleaned is string s && original switch
    {
        string or char or Uri => original.ToString() != s,
        _ => s == Redact.Redacted,
    };

    private static bool IsScalar(object? v) => v switch
    {
        null or string or char or bool or Enum or DateTime or DateTimeOffset or TimeSpan or Guid or Uri or decimal => true,
        IEnumerable => false,
        _ => v.GetType().IsPrimitive,
    };

    private static string Scalar(object? value, string? format, bool quoteStrings, IFormatProvider culture) => value switch
    {
        null => "null",
        string s => quoteStrings && format != "l" ? "\"" + s + "\"" : s,
        IFormattable f => Formatted(f, format, culture),
        _ => Convert.ToString(value, culture) ?? "",
    };

    // A format the value does not accept ({Id:xyz}) does not hide the log: the value goes out in its default
    // format.
    private static string Formatted(IFormattable value, string? format, IFormatProvider culture)
    {
        try
        {
            return value.ToString(format, culture);
        }
        catch (FormatException)
        {
            return value.ToString(null, culture);
        }
    }

    // The template in pieces: text, with {{ and }} already replaced by { and }, and holes {name}, {@name},
    // {$name}, {name,alignment} and {name:format}.
    private static List<Part> Parse(string template)
    {
        var parts = new List<Part>();
        var text = new StringBuilder();
        var i = 0;
        while (i < template.Length)
        {
            var ch = template[i];
            if (ch == '{' && i + 1 < template.Length && template[i + 1] == '{')
            {
                text.Append('{');
                i += 2;
                continue;
            }
            if (ch == '}' && i + 1 < template.Length && template[i + 1] == '}')
            {
                text.Append('}');
                i += 2;
                continue;
            }
            if (ch == '{')
            {
                var close = template.IndexOf('}', i + 1);
                if (close < 0)
                {
                    text.Append(template, i, template.Length - i);
                    break;
                }
                if (text.Length > 0)
                {
                    parts.Add(new Part(text.ToString(), null, null));
                    text.Clear();
                }
                parts.Add(Hole(template[i..(close + 1)]));
                i = close + 1;
                continue;
            }
            text.Append(ch);
            i++;
        }
        if (text.Length > 0) parts.Add(new Part(text.ToString(), null, null));
        return parts;
    }

    // A hole, with the braces: {@name,alignment:format}.
    private static Part Hole(string text)
    {
        var name = text[1..^1].TrimStart('@', '$');
        string? format = null;
        var colon = name.IndexOf(':', StringComparison.Ordinal);
        if (colon >= 0)
        {
            format = name[(colon + 1)..];
            name = name[..colon];
        }
        var comma = name.IndexOf(',', StringComparison.Ordinal);
        return new Part(text, (comma >= 0 ? name[..comma] : name).Trim(), format);
    }
}
