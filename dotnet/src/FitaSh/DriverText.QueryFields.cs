using System;
using System.Collections;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;

namespace FitaSh;

/// <summary>The query and its parameters in fields of their own (<c>items_about</c>, in the contract), and the same in an
/// object the app turned into text (<c>query_logs_about</c>):
/// <c>{"query":"select … = ?","bindings":["ana"],"time":0.5}</c>.</summary>
internal static partial class DriverText
{
    private const string QueryNames = "sql|query|statement|raw";
    // instance is the row, in what Sequelize gives its logger
    private const string BindNames = "params|parameters|binds|bind|bindings|args|values|replacements|instance";
    private static readonly HashSet<string> Binds = new(BindNames.Split('|'), StringComparer.OrdinalIgnoreCase);
    private static readonly HashSet<string> Queries = new(QueryNames.Split('|'), StringComparer.OrdinalIgnoreCase);

    [GeneratedRegex("(?i:" + QueryNames + ")", RegexOptions.CultureInvariant)]
    private static partial Regex HasQueryName();

    [GeneratedRegex("(?:^|[" + Spaces + @",{(\[])(\\*[""'])?(?:((?i:" + QueryNames + "))|(?i:" + BindNames + @"))(\\*[""'])?[" + Spaces + "]{0,4}(?:=>|:)[" + Spaces + @"]{0,20}(\\*[""'`]|[\[{]|-?[0-9][A-Za-z0-9_.]*)", RegexOptions.CultureInvariant)]
    private static partial Regex QueryField();

    /// <summary>Whether the field is the one with the parameters of a query.</summary>
    public static bool IsBind(string name) => Binds.Contains(name);

    /// <summary>Whether the field is the one with the query.</summary>
    public static bool IsQueryField(string name) => Queries.Contains(name);

    /// <summary>Whether the fields have a query, with its parameters beside it. Sequelize's second argument has them alone,
    /// and is known by its two flags.</summary>
    public static bool HasQuery(IReadOnlyDictionary<string, object?> fields)
    {
        if (fields.GetValueOrDefault("plain") is bool && fields.GetValueOrDefault("raw") is bool) return true;
        foreach (var (name, value) in fields)
        {
            if (value is string query && IsQueryField(name) && StartsWithStatement(query, IsGorm(fields))) return true;
        }
        return false;
    }

    private static bool StartsWithStatement(string text, bool misspelt) => new QueryLog(text, default, false, null).IsStatement(misspelt);

    /// <summary>What GORM gives a structured logger: its <c>sql</c>, the <c>rows</c> and the <c>duration</c>.</summary>
    public static bool IsGorm(IReadOnlyDictionary<string, object?> fields) =>
        fields.GetValueOrDefault("sql") is string && fields.ContainsKey("rows") && fields.ContainsKey("duration");

    /// <summary>Whether the message is a query that waits for its parameters: Laravel's
    /// <c>select … where "email" = ?</c>.</summary>
    public static bool WaitsForParameters(string? message) =>
        message is not null && Placeholder().IsMatch(message) && StartsWithStatement(message, false);

    /// <summary>Whether the field is one with the parameters of the query in the message: they are numbered, or in a
    /// list.</summary>
    public static bool IsListed(string name, object? value) => IsDigits(name)
        || (name.Equals("context", StringComparison.OrdinalIgnoreCase) && value switch
        {
            null or string => false,
            IDictionary map => map.Keys.Cast<object>().All(key => IsDigits(key.ToString() ?? "")),
            _ => value is IEnumerable,
        });

    private static bool IsDigits(string name) => name.Length is > 0 and <= 9 && !name.AsSpan().ContainsAnyExceptInRange('0', '9');

    /// <summary>Whether it is how long something took: 1.5ms.</summary>
    public static bool IsTime(ReadOnlySpan<char> value) => WholeTime().IsMatch(value);

    [GeneratedRegex(@"\A[0-9]+(?:\.[0-9]+)?(?:ms|[u\u00b5\u03bcn]?s)\z", RegexOptions.CultureInvariant)]
    private static partial Regex WholeTime();

    // The value of a field in the text, and whether it is a query.
    private readonly record struct Field(int From, int End, bool IsQuery);

    // An object with a query, turned into text. The query stays without its values, and the parameters go. With no
    // statement in it, the text is the app's.
    private static string HideQueryFields(string text, bool mysql, AfterSentence? sentences)
    {
        // knex's has a rule of its own
        if (!text.AsSpan().ContainsAny('{', '[') || !HasQueryName().IsMatch(text) || text.Contains("__knexQueryUid", StringComparison.Ordinal)) return text;
        var statements = new Statements(text);
        var isAfter = sentences?.Invoke(text);
        var fields = new List<Field>();
        var at = 0;
        while (at <= text.Length && QueryField().Match(text, at) is { Success: true } m)
        {
            at = m.Index + m.Length;
            if (ReadField(text, m, statements) is not { } field) continue;
            if (field.IsQuery && isAfter?.Invoke(fields.Count > 0 ? fields[^1].End : 0, m.Index) == true) break;
            fields.Add(field);
            at = Math.Max(at, field.End);
        }
        if (!fields.Exists(field => field.IsQuery)) return text;
        var output = new StringBuilder(text.Length);
        var done = 0;
        foreach (var (from, end, isQuery) in fields)
        {
            // each one on its own: a quote that never closes would be looked for in the rest of the text, for each of them
            var value = text[from..end];
            output.Append(text, done, from - done).Append(isQuery ? Statement(value, mysql) : string.IsNullOrWhiteSpace(value) ? value : Redact.Redacted);
            done = end;
        }
        return output.Append(text, done, text.Length - done).ToString();
    }

    private static Field? ReadField(string text, Match m, Statements statements)
    {
        var start = m.Index + m.Length;
        var isQuery = m.Groups[2].Success;
        var value = m.Groups[4];
        if (m.Groups[1].Value != m.Groups[3].Value || At(text, start - 1, Redact.Redacted)) return null;
        var isQuoted = text[start - 1] is '"' or '\'' or '`';
        if (isQuery && !(isQuoted && statements.IsAt(start))) return null;
        if (isQuoted)
        {
            var past = Redact.ClosingQuote(text, value.Index, start - 1);
            return new(start, past < 0 ? text.Length : past - value.Length, isQuery);
        }
        if (text[start - 1] is not ('[' or '{')) return new(value.Index, start, isQuery);
        var close = Redact.ClosingBracket(text, start - 1);
        return new(start, text[close - 1] is ']' or '}' ? close - 1 : close, isQuery);
    }
}
