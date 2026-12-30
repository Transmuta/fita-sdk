using System;
using System.Collections.Generic;
using System.Text.RegularExpressions;

namespace FitaSh;

/// <summary>What Entity Framework writes besides the statement, beyond the contract: the query as it is in the code, with
/// the constants in it, and with <c>EnableSensitiveDataLogging</c> the values of a property that changed, and the
/// keys.</summary>
internal static partial class DriverText
{
    private const string EntityFramework = "Microsoft.EntityFrameworkCore.";
    private const string Untranslated = "' could not be translated";

    // where the query starts, and where it ends when it is not the rest of the text
    private static readonly (string Start, string? End)[] Expressions =
    [
        ("Compiling query expression: ", null),
        ("Generated query execution expression: ", null),
        ("The LINQ expression '", Untranslated),
    ];

    // The query stays, and what is between either of the quotes goes, with the numbers.
    private static string HideExpressions(string text)
    {
        foreach (var (start, end) in Expressions)
        {
            var from = IndexOf(text, start, 0);
            if (from < 0) continue;
            from += start.Length;
            // the quote around the query
            while (from < text.Length && (IsSpace(text[from]) || text[from] is '\'' or '"')) from++;
            var to = end is null ? -1 : text.LastIndexOf(end, StringComparison.Ordinal);
            if (to < from) to = text.Length;
            var values = new Values(text, true);
            values.Hide(from, to, open => Math.Max(open, to));
            text = values.End();
        }
        return text;
    }

    // Npgsql's parameters, in the line after the command, with EnableParameterLogging:
    //   Executing command: select … where email = $1
    //     Parameters: [ana@example.com, 7]
    private static string HideNpgsqlParameters(string text)
    {
        const string mark = "\n  Parameters: [";
        const string batch = " batch: [";
        const string ran = "Batch execution completed (";
        if (text.StartsWith("Executing" + batch, StringComparison.Ordinal) || text.StartsWith(ran, StringComparison.Ordinal)) return BatchCommand(text, IndexOf(text, ": [", 0) + 3);
        var from = IndexOf(text, mark, 0);
        if (from < 0 || !NpgsqlLead().IsMatch(text[..Math.Min(from, LongestLead)])) return text;
        from += mark.Length;
        var to = text.LastIndexOf(']');
        // a text that was cut has no end
        if (to < from) to = text.Length;
        if (to == from || At(text, from, Redact.Redacted)) return text;
        var output = new Copy(text);
        output.Hide(from, to);
        return output.End();
    }

    /// <summary>The same, as each logging library keeps it in the field: a text, or the statement and its parameters.</summary>
    public static object? Command(object? command) => command switch
    {
        string text => BatchCommand(text),
        List<object?> { Count: 2 } pair when pair[0] is string statement && pair[1] is List<object?> { Count: > 0 } => new List<object?> { Statement(statement), Redact.Redacted },
        List<object?> { Count: 2 } pair when pair[0] is string statement => new List<object?> { Statement(statement), pair[1] },
        _ => command,
    };

    /// <summary>A command of a batch of Npgsql's, with its parameters: <c>(insert into … values ($1), [ana])</c>. In the
    /// message there are all of them, and a value may look like the next one: what comes after the first parameters goes, and
    /// the field has the other commands.</summary>
    public static string BatchCommand(string text, int start = 0)
    {
        const string mark = ", [";
        // the quote around the first of them, in the message
        if (start > 0 && start < text.Length && text[start] == '"') start++;
        var from = IndexOf(text, mark, start);
        var values = new Values(text, false);
        var to = from >= 0 ? from : start > 0 && text.EndsWith("\"]", StringComparison.Ordinal) ? Math.Max(start, text.Length - 2) : text.Length;
        var at = values.Hide(start, to, _ => to);
        if (from >= 0 && !At(text, from + mark.Length, Redact.Redacted)) values.Cover(Math.Max(at, from + mark.Length), text.LastIndexOf(']') is var end && end >= from + mark.Length ? end : text.Length);
        return values.End();
    }

    private const int LongestLead = 200;

    [GeneratedRegex(@"\A(?:Executing (?:internal |replication )?command|Command execution completed \(duration=[0-9]{1,18}ms\)): ", RegexOptions.CultureInvariant)]
    private static partial Regex NpgsqlLead();

    /// <summary>The fields of a log of Entity Framework's or of Npgsql's, with no value of the app's in them.</summary>
    public static void CleanFields(Dictionary<string, object?> fields, string? logger, Policy policy)
    {
        // with any logger's name: the command beside them says what they are
        if (fields.ContainsKey("CommandText") && fields.GetValueOrDefault("Parameters") is not (null or System.Collections.ICollection { Count: 0 })) fields["Parameters"] = Redact.Redacted;
        if (logger is null || !logger.StartsWith(EntityFramework, StringComparison.Ordinal)) return;
        foreach (var name in ValueFields)
        {
            if (fields.GetValueOrDefault(name) is not null) fields[name] = Redact.Redacted;
        }
        foreach (var name in ExpressionFields)
        {
            if (fields.GetValueOrDefault(name) is string expression) fields[name] = Redact.AroundSecrets(expression, policy, text => Statement(text, true));
        }
    }

    private static readonly string[] ValueFields = ["oldValue", "newValue", "keyValues", "keyValue"];
    private static readonly string[] ExpressionFields = ["queryExpression", "plan"];
}
