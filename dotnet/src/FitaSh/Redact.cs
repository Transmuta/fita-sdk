using System;
using System.Collections.Generic;
using System.Text.RegularExpressions;

namespace FitaSh;

/// <summary>
/// What never leaves the app (https://fita.sh/docs/sdk, "What never leaves the app").
/// </summary>
/// <remarks>
/// Every log, error, event and span goes through here before it gets into the queue. Two layers:
/// <list type="bullet">
/// <item><b>credentials</b>: passwords, secrets, tokens, API keys, private keys, credentials,
/// <c>authorization</c>, cookies and CSRF, by the field name, and, in the middle of any text, the
/// <c>Bearer …</c>, a JWT, the value of a URL parameter with a secret name (<c>?token=…</c>) and that of the
/// field of an object the app wrote in the text (the <c>ToString</c> of a record, a JSON);</item>
/// <item><b>personal data</b>: CPF, CNPJ, card and CVV numbers, by a whole word of the field name and by the
/// format in any text (a card that passes Luhn, a CPF and a CNPJ with the right check digits).
/// <c>Patterns = false</c> turns off the search by format.</item>
/// </list>
/// What cannot be a secret stays: <c>true</c>, <c>false</c> and a count of tokens. <c>Allow</c> lets any exact
/// name through, credentials included, with a warning; a <c>Bearer</c>, a JWT, the password of a
/// connection and what a database driver writes of the row (<see cref="DriverText"/>) never go out.
/// The field name goes through the same redaction as text, and the search is linear in its size. The name is
/// compared ignoring case, <c>-</c> and <c>_</c>. The size is limited: text up to 32,768 characters, 10
/// levels, 200 fields per object (in a log, not counting the ones the SDK itself sets), 100 items per list and
/// 50,000 objects in all (<c>contract/redact.json</c>).
/// </remarks>
internal static partial class Redact
{
    /// <summary>What goes in place of a secret.</summary>
    public const string Redacted = "[redacted]";

    /// <summary>What goes in place of something that threw when read.</summary>
    public const string Unreadable = "[unreadable]";

    public const int MaxString = 32 * 1024;
    public const int MaxKeys = 200;
    private const int MaxDepth = 10;
    private const int MaxItems = 100;
    private const int MaxObjects = 50_000;

    /// <summary>
    /// A copy of the value that can become JSON, already without what cannot go out. Never throws: what
    /// cannot be read (a property that throws, a cycle, a strange type) becomes text or disappears.
    /// </summary>
    public static object? Clean(object? value, Policy policy) => Clean(value, policy, null, default);

    private static object? Clean(object? value, Policy policy, Func<string, bool>? uncounted, DriverText.Known known)
    {
        var walker = new Walker(policy, uncounted);
        var result = walker.Walk(value, 0, known);
        return ReferenceEquals(result, Missing) ? null : result;
    }

    [GeneratedRegex("^[0-9a-f]{32}\\z", RegexOptions.CultureInvariant)]
    private static partial Regex TraceId();

    [GeneratedRegex("^[0-9a-f]{16}\\z", RegexOptions.CultureInvariant)]
    private static partial Regex SpanId();

    // The ids the SDK itself puts in each type of item, and the shape they have.
    private static readonly Dictionary<string, (string[] Path, Func<Regex> Shape)[]> Ids = new(StringComparer.Ordinal)
    {
        ["log"] = [(["trace_id"], TraceId), (["span_id"], SpanId)],
        ["error"] = [(["event_id"], TraceId), (["contexts", "trace", "trace_id"], TraceId), (["contexts", "trace", "span_id"], SpanId)],
    };

    // The fields the SDK itself puts in a log. They are outside the limit on fields, which is for the app's
    // fields: counted together, a log with 200 fields lost its own message.
    private static bool IsLogField(string name) =>
        name is "dt" or "level" or "message" or "service" or "env" or "release" or "user_id" or "trace_id" or "span_id" or "logger"
        || name.StartsWith("flag.", StringComparison.Ordinal);

    internal static object? Dig(object? value, string[] path, int count)
    {
        for (var i = 0; i < count; i++)
        {
            if (value is IReadOnlyDictionary<string, object?> map) value = map.TryGetValue(path[i], out var next) ? next : null;
            else if (value is IDictionary<string, object?> dict) value = dict.TryGetValue(path[i], out var next) ? next : null;
            else return null;
        }
        return value;
    }

    /// <summary>
    /// Redacting a whole item (<c>log</c>, <c>error</c>, <c>event</c>): the usual redaction, and the ids the
    /// SDK itself sets (the log's <c>trace_id</c> and <c>span_id</c>; the error's <c>event_id</c> and
    /// <c>contexts.trace</c>) come back untouched when they have the exact shape of an id. With another
    /// shape, in another field or in another type of item, redaction applies as usual.
    /// </summary>
    public static object? CleanItem(string type, object? data, Policy policy)
    {
        var isLog = type == "log";
        var known = new DriverText.Known(MysqlErrors.IsIn(data), isLog && DriverText.IsQueryLogger(Dig(data, ["logger"], 1) as string));
        var clean = Clean(data, policy, isLog ? IsLogField : null, known);
        if (!Ids.TryGetValue(type, out var ids)) return clean;
        foreach (var (path, shape) in ids)
        {
            if (Dig(data, path, path.Length) is not string value || !shape().IsMatch(value)) continue;
            if (Dig(clean, path, path.Length - 1) is Dictionary<string, object?> parent && parent.ContainsKey(path[^1])) parent[path[^1]] = value;
        }
        return clean;
    }
}
