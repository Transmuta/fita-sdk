using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text;

namespace FitaSh;

/// <summary>
/// JSON that can go inside a page's HTML, in a <c>&lt;script&gt;</c> or an attribute: nothing in a value (that
/// of a flag is written in Fita, not in the app) can close the tag or open a comment.
/// </summary>
internal static class HtmlJson
{
    private const int MaxDepth = 32;

    /// <summary>The value as JSON; what cannot be one becomes <c>null</c>. Never throws.</summary>
    public static string Write(object? value)
    {
        try
        {
            var json = new StringBuilder(Json.Write(Plain(value, 0)));
            foreach (var (unsafeText, escape) in new[] { ("<", "\\u003c"), (">", "\\u003e"), ("&", "\\u0026"), ("\u2028", "\\u2028"), ("\u2029", "\\u2029") })
                json.Replace(unsafeText, escape);
            return json.ToString();
        }
        catch (Exception)
        {
            // an app collection that throws when read
            return "null";
        }
    }

    // In the model Json writes. The names of a FlagDecision are those the browser's SDK reads.
    private static object? Plain(object? value, int depth) => depth > MaxDepth ? null : value switch
    {
        null or string or bool => value,
        FlagDecision flag => new Dictionary<string, object?> { ["variant"] = flag.Variant, ["value"] = flag.Value },
        sbyte or byte or short or ushort or int or uint or long => Convert.ToInt64(value, CultureInfo.InvariantCulture),
        ulong or float or double or decimal => Convert.ToDouble(value, CultureInfo.InvariantCulture),
        IReadOnlyDictionary<string, FlagDecision> flags => flags.ToDictionary(f => f.Key, f => Plain(f.Value, depth + 1), StringComparer.Ordinal),
        IDictionary map => map.Keys.Cast<object>().ToDictionary(key => Convert.ToString(key, CultureInfo.InvariantCulture) ?? "", key => Plain(map[key], depth + 1), StringComparer.Ordinal),
        IEnumerable list => list.Cast<object?>().Select(item => Plain(item, depth + 1)).ToList(),
        _ => null,
    };
}
