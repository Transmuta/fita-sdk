using System;
using System.Collections.Generic;
using System.Globalization;
using System.Text;
using System.Text.Json;

namespace FitaSh;

/// <summary>
/// The SDK's JSON, written by hand like <c>JSON.stringify</c>: compact, with accents and emoji in UTF-8
/// (<c>System.Text.Json</c> would escape the emoji, and the <c>length</c> of the envelope would change), and
/// with the loose half of a pair replaced by U+FFFD, in the value and in the field name: escaped
/// (<c>\ud83d</c> alone), it would make Fita reject the whole request, with the good items of the batch
/// (<c>contract/text.json</c>).
/// </summary>
/// <remarks>
/// It only writes the model that redaction returns: <c>Dictionary&lt;string, object?&gt;</c>,
/// <c>List&lt;object?&gt;</c>, text, number, boolean and null. The rest becomes text.
/// </remarks>
internal static class Json
{
    private const int MaxDepth = 64;

    /// <summary>The JSON as text.</summary>
    public static string Write(object? value)
    {
        var sb = new StringBuilder(256);
        Append(sb, value, 0);
        return sb.ToString();
    }

    /// <summary>The JSON in UTF-8.</summary>
    public static byte[] Bytes(object? value) => Encoding.UTF8.GetBytes(Write(value));

    private static void Append(StringBuilder sb, object? value, int depth)
    {
        if (depth > MaxDepth)
        {
            sb.Append("null");
            return;
        }
        switch (value)
        {
            case null:
                sb.Append("null");
                return;
            case string s:
                AppendString(sb, s);
                return;
            case bool b:
                sb.Append(b ? "true" : "false");
                return;
            case long l:
                sb.Append(l.ToString(CultureInfo.InvariantCulture));
                return;
            case int i:
                sb.Append(i.ToString(CultureInfo.InvariantCulture));
                return;
            case double d:
                AppendNumber(sb, d);
                return;
            case IReadOnlyDictionary<string, object?> map:
                sb.Append('{');
                var first = true;
                foreach (var kv in map)
                {
                    if (!first) sb.Append(',');
                    first = false;
                    AppendString(sb, kv.Key);
                    sb.Append(':');
                    Append(sb, kv.Value, depth + 1);
                }
                sb.Append('}');
                return;
            case IReadOnlyList<object?> list:
                sb.Append('[');
                for (var n = 0; n < list.Count; n++)
                {
                    if (n > 0) sb.Append(',');
                    Append(sb, list[n], depth + 1);
                }
                sb.Append(']');
                return;
            default:
                AppendString(sb, Convert.ToString(value, CultureInfo.InvariantCulture) ?? "");
                return;
        }
    }

    private static void AppendNumber(StringBuilder sb, double d)
    {
        if (double.IsNaN(d) || double.IsInfinity(d))
        {
            sb.Append("null");
            return;
        }
        sb.Append(JsNumber.Format(d));
    }

    private static void AppendString(StringBuilder sb, string s)
    {
        sb.Append('"');
        for (var i = 0; i < s.Length; i++)
        {
            var c = s[i];
            switch (c)
            {
                case '"':
                    sb.Append("\\\"");
                    continue;
                case '\\':
                    sb.Append("\\\\");
                    continue;
                case '\n':
                    sb.Append("\\n");
                    continue;
                case '\r':
                    sb.Append("\\r");
                    continue;
                case '\t':
                    sb.Append("\\t");
                    continue;
                case '\b':
                    sb.Append("\\b");
                    continue;
                case '\f':
                    sb.Append("\\f");
                    continue;
            }
            if (c < 0x20)
            {
                sb.Append("\\u").Append(((int)c).ToString("x4", CultureInfo.InvariantCulture));
            }
            else if (char.IsHighSurrogate(c) && i + 1 < s.Length && char.IsLowSurrogate(s[i + 1]))
            {
                sb.Append(c).Append(s[i + 1]);
                i++;
            }
            else if (char.IsSurrogate(c))
            {
                sb.Append('\ufffd');
            }
            else
            {
                sb.Append(c);
            }
        }
        sb.Append('"');
    }

    /// <summary>
    /// Reads a JSON into the same model: object, list, text, number (<c>long</c> when it is an integer,
    /// otherwise <c>double</c>), boolean and null. Throws the format error, so that the caller decides.
    /// </summary>
    public static object? Parse(byte[] utf8)
    {
        using var doc = JsonDocument.Parse(utf8, new JsonDocumentOptions { MaxDepth = MaxDepth });
        return From(doc.RootElement);
    }

    private static object? From(JsonElement e)
    {
        switch (e.ValueKind)
        {
            case JsonValueKind.Object:
                var map = new Dictionary<string, object?>();
                foreach (var p in e.EnumerateObject()) map[p.Name] = From(p.Value);
                return map;
            case JsonValueKind.Array:
                var list = new List<object?>();
                foreach (var item in e.EnumerateArray()) list.Add(From(item));
                return list;
            case JsonValueKind.String:
                return e.GetString();
            case JsonValueKind.Number:
                if (e.TryGetInt64(out var l)) return l;
                return e.GetDouble();
            case JsonValueKind.True:
                return true;
            case JsonValueKind.False:
                return false;
            default:
                return null;
        }
    }
}

/// <summary>JS's <c>String(n)</c>, which is also the API's <c>text/1</c> for numbers: 30.0 becomes
/// "30".</summary>
internal static class JsNumber
{
    /// <summary>The number as text.</summary>
    public static string Format(double value)
    {
        if (value == 0) return "0";
        // an integer that fits exactly in a double
        if (value == Math.Floor(value) && Math.Abs(value) < 9.007199254740992e15)
            return ((long)value).ToString(CultureInfo.InvariantCulture);
        // .NET gives the shortest digits that read back as the same number, like JS; only the place of the
        // point and of the exponent changes
        var text = value.ToString("R", CultureInfo.InvariantCulture);
        var sign = "";
        if (text.StartsWith('-'))
        {
            sign = "-";
            text = text[1..];
        }
        var mantissa = text;
        var exponent = 0;
        var e = text.IndexOfAny(['E', 'e']);
        if (e >= 0)
        {
            mantissa = text[..e];
            exponent = int.Parse(text[(e + 1)..], NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture);
        }
        var dot = mantissa.IndexOf('.');
        var whole = dot >= 0 ? mantissa[..dot] : mantissa;
        var fraction = dot >= 0 ? mantissa[(dot + 1)..] : "";
        var digits = (whole + fraction).TrimStart('0');
        var point = digits.Length + exponent - fraction.Length;
        digits = digits.TrimEnd('0');
        var k = digits.Length;
        var n = point;
        string output;
        if (k <= n && n <= 21) output = digits + new string('0', n - k);
        else if (0 < n && n <= 21) output = digits[..n] + "." + digits[n..];
        else if (-6 < n && n <= 0) output = "0." + new string('0', -n) + digits;
        else
        {
            var exp = n - 1;
            output = digits[0] + (k > 1 ? "." + digits[1..] : "") + "e" + (exp >= 0 ? "+" : "-") + Math.Abs(exp).ToString(CultureInfo.InvariantCulture);
        }
        return sign + output;
    }
}
