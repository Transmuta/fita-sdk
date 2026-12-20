using System;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Security.Cryptography;
using System.Text;

namespace FitaSh;

/// <summary>The variant and the value the user gets.</summary>
internal readonly record struct Decision(string Variant, string Value);

/// <summary>
/// The evaluation of a flag for a user, the same as Fita's.
/// </summary>
/// <remarks>
/// The cases in <c>contract/flags.json</c> are computed by the API, and every SDK that decides on the server
/// has to reach the same answer. Bucketing is fixed: the user's bucket is the first 4 bytes of the SHA-256 of
/// <c>"&lt;flag&gt;:&lt;id&gt;"</c>, modulo 10,000, and the bucket for the split is the one of
/// <c>"&lt;flag&gt;:split:&lt;id&gt;"</c>. Two things to watch when porting: the order of the variants in the
/// split is that of the UTF-8 bytes (Erlang's), not that of UTF-16; and the rounding is Elixir's (halves go
/// away from zero).
/// </remarks>
internal static class Flags
{
    // The UTF-8 of the text, as JS would do it: the loose half of a pair becomes U+FFFD (the default of
    // Encoding.UTF8).
    private static byte[] Utf8(string value) => Encoding.UTF8.GetBytes(value);

    private static bool IsNumber(object? value) => value is long or double or int;

    private static double ToDouble(object? value) => Convert.ToDouble(value, CultureInfo.InvariantCulture);

    /// <summary>The text of a value, like the API's <c>text/1</c>: numbers and booleans become text; the
    /// rest, empty.</summary>
    public static string Text(object? value) => value switch
    {
        string s => s,
        bool b => b ? "true" : "false",
        long l => l.ToString(CultureInfo.InvariantCulture),
        int i => i.ToString(CultureInfo.InvariantCulture),
        double d when double.IsFinite(d) => JsNumber.Format(d),
        _ => "",
    };

    /// <summary>The bucket from 0 to 9999 of <paramref name="id"/> in the flag
    /// <paramref name="key"/>.</summary>
    public static int Bucket(string key, string id)
    {
        var digest = SHA256.HashData(Utf8(key + ":" + id));
        return (int)(BinaryPrimitives.ReadUInt32BigEndian(digest) % 10_000);
    }

    // Elixir's round/1: halves go away from zero.
    private static long Round(double n)
    {
        var a = Math.Abs(n);
        var f = Math.Floor(a);
        var r = a - f >= 0.5 ? f + 1 : f;
        return (long)(n < 0 ? -r : r);
    }

    private static bool Inside(string key, string id, object? percent)
    {
        // from 100 up, everyone (with or without an id), as Fita decides
        if (IsNumber(percent) && ToDouble(percent) >= 100) return true;
        if (id.Length == 0) return false;
        if (!IsNumber(percent)) return false;
        var p = ToDouble(percent);
        if (!double.IsFinite(p)) return false;
        return Bucket(key, id) < Round(p * 100);
    }

    private sealed class Utf8Order : IComparer<string>
    {
        public static readonly Utf8Order Instance = new();

        public int Compare(string? x, string? y) => Utf8(x ?? "").AsSpan().SequenceCompareTo(Utf8(y ?? ""));
    }

    private static string? Split(string key, string id, object? shares)
    {
        var point = id.Length == 0 ? 0 : Bucket(key + ":split", id);
        if (shares is not IReadOnlyDictionary<string, object?> map) return null;
        var entries = map
            .Where(kv => IsNumber(kv.Value) && ToDouble(kv.Value) > 0)
            .OrderBy(kv => kv.Key, Utf8Order.Instance)
            .ToList();
        long upto = 0;
        foreach (var (variant, pct) in entries)
        {
            upto += Round(ToDouble(pct) * 100);
            if (point < upto) return variant;
        }
        return null;
    }

    private static object? Get(IReadOnlyDictionary<string, object?> map, string key) => map.TryGetValue(key, out var v) ? v : null;

    private static bool Matches(object? who, IReadOnlyDictionary<string, object?> context)
    {
        if (who is not IReadOnlyDictionary<string, object?> w) return false;
        var kind = Get(w, "kind") as string;
        switch (kind)
        {
            case "everyone":
                return true;
            case "people":
            {
                if (!w.ContainsKey("value")) return false;
                var wanted = Text(w["value"]).Split(',').Select(s => s.Trim()).Where(s => s.Length > 0).ToList();
                var email = Text(Get(context, "email"));
                return wanted.Contains(Text(Get(context, "id"))) || (email.Length > 0 && wanted.Contains(email));
            }
            case "company":
            {
                if (!w.ContainsKey("value")) return false;
                var company = Text(w["value"]);
                return company.Length > 0 && Text(Get(context, "company")) == company;
            }
            case "property":
            {
                if (!(w.ContainsKey("prop") && w.ContainsKey("op") && w.ContainsKey("value"))) return false;
                var actual = Get(context, "properties") is IReadOnlyDictionary<string, object?> props ? Text(Get(props, Text(w["prop"]))) : "";
                if (Get(w, "op") is "!=") return actual != Text(w["value"]);
                return actual == Text(w["value"]);
            }
            case "device":
                return w.ContainsKey("value") && Text(Get(context, "device")) == Text(w["value"]);
            case "cohort":
            {
                if (!w.ContainsKey("value")) return false;
                var cohorts = Get(context, "cohorts");
                IEnumerable<object?> listed = cohorts switch
                {
                    IReadOnlyList<object?> list => list,
                    null => [],
                    _ => [cohorts],
                };
                var wantedCohort = Text(w["value"]);
                return listed.Any(c => c is string s && s == wantedCohort);
            }
            default:
                return false;
        }
    }

    private static string? Decide(IReadOnlyDictionary<string, object?> flag, IReadOnlyDictionary<string, object?> context)
    {
        var id = Text(Get(context, "id"));
        var key = Text(Get(flag, "key"));
        if (Get(flag, "rules") is not IReadOnlyList<object?> rules) return null;
        foreach (var item in rules)
        {
            if (item is not IReadOnlyDictionary<string, object?> rule) continue;
            var who = Get(rule, "who") ?? new Dictionary<string, object?>();
            if (Matches(who, context) && Inside(key, id, Get(rule, "percent")))
            {
                var variant = Split(key, id, Get(rule, "split") ?? new Dictionary<string, object?>());
                if (variant is not null) return variant;
            }
        }
        return null;
    }

    /// <summary>The variant and the value the user gets.</summary>
    public static Decision Evaluate(IReadOnlyDictionary<string, object?> flag, IReadOnlyDictionary<string, object?> context)
    {
        var fallback = Get(flag, "fallback");
        object? variant;
        if (Get(flag, "on") is true)
        {
            variant = Decide(flag, context);
            variant ??= Get(flag, "rest") ?? fallback;
        }
        else
        {
            variant = fallback;
        }
        var variants = Get(flag, "variants") is IReadOnlyList<object?> list
            ? list.OfType<IReadOnlyDictionary<string, object?>>().ToList()
            : [];
        if (!variants.Any(v => Equals(Get(v, "key"), variant))) variant = fallback;
        var found = variants.FirstOrDefault(v => Equals(Get(v, "key"), variant) && Get(v, "value") is not null);
        var value = found is not null ? Get(found, "value") : null;
        return new Decision(variant as string ?? "", value as string ?? (value is null ? "" : Text(value)));
    }

    /// <summary>Do the rules of this flag ask for the cohort (which only the API knows)?</summary>
    public static bool CitesCohort(IReadOnlyDictionary<string, object?> flag) =>
        Get(flag, "on") is true
        && Get(flag, "rules") is IReadOnlyList<object?> rules
        && rules.Any(r => r is IReadOnlyDictionary<string, object?> rule
            && Get(rule, "who") is IReadOnlyDictionary<string, object?> who
            && Get(who, "kind") is "cohort");

    /// <summary>Does the flag have the shape <c>GET /v1/flags/rules</c> delivers?</summary>
    public static bool IsFlagRules(object? value) =>
        value is IReadOnlyDictionary<string, object?> f
        && Get(f, "key") is string
        && Get(f, "fallback") is string
        && Get(f, "on") is bool
        && Get(f, "variants") is IReadOnlyList<object?>
        && Get(f, "rules") is IReadOnlyList<object?>;
}
