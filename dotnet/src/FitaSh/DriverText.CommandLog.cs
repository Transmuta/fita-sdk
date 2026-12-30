using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace FitaSh;

/// <summary>What MongoDB's own drivers log of each command, with their log at debug
/// (<c>contract/command_log.json</c>): the whole of it in <c>Command</c>, and what came back in <c>Reply</c>, each a
/// document in JSON. The command and the names of the fields stay, as in a span's query, and each value becomes
/// <c>?</c>. The driver cuts a long one, and nothing there says where a value ends: a document that is not whole goes
/// whole.</summary>
/// <remarks>The names come from MongoDB's specification, which every driver follows. An app also has a <c>Command</c> of its
/// own: what says that it is this log is <c>CommandName</c> beside a <c>RequestId</c> that is a number.</remarks>
internal static partial class DriverText
{
    // how deep a document that is read may be: MongoDB takes 100 levels, and the command adds its own
    private const int DeepestDocument = 200;
    // how many texts there may be one inside the other: a line of JSON in a field of another
    private const int MostLevels = 4;

    // what is between a name and its value: command: '{, command{, and \\\"command\\\":\\\"{, some levels down
    private const string AfterName = @"[ :=>""'`\\\]]";

    // what comes right before a document: command: '{…, "reply":"{\"…, command{…, and Command reply: {…
    private const string FieldLead = "(?i:command|reply)" + AfterName + "{0,40}";
    // .NET, the values alone: … Command started insert shop {…, and with how long it took
    private const string DotnetLead = @"Command (?:started|succeeded) [^\s{]{1,300} [^\s{]{1,300} (?:[0-9.,E+-]{1,30} )?\\{0,20}[""']?";
    // Ruby: localhost:27017 req:7 conn:1:1 sconn:9 | shop.insert | STARTED | {"insert"=>…
    private const string RubyLead = @" \| STARTED \| ";

    // a number, and not an id that starts with one
    [GeneratedRegex("(?i:requestid)(?:" + AfterName + "{1,40}-?[0-9]{1,20}(?![A-Za-z0-9_-])|-?[0-9])", RegexOptions.CultureInvariant)]
    private static partial Regex Request();

    // the specification's sentence, which is Java's: Command "insert" started on … The request ID is 7 and … Command: {…
    [GeneratedRegex("The request ?ID is -?[0-9]", RegexOptions.CultureInvariant)]
    private static partial Regex RequestSentence();

    [GeneratedRegex(DotnetLead, RegexOptions.CultureInvariant)]
    private static partial Regex DotnetCommand();

    [GeneratedRegex(WordStart + @"req:[0-9]{1,20} [^|\n]{0,300}\|[^|\n]{0,300} \| STARTED \| ", RegexOptions.CultureInvariant)]
    private static partial Regex RubyCommand();

    // the leads of each of them, in the order of the groups
    [GeneratedRegex("(?:(" + FieldLead + ")|((?i:" + DotnetLead + "))|((?i:" + RubyLead + @")))(?=\{)", RegexOptions.CultureInvariant)]
    private static partial Regex DocumentLead();

    [GeneratedRegex(FieldLead + @"(?=\{)", RegexOptions.CultureInvariant)]
    private static partial Regex FieldDocument();

    // Elixir's driver has a log of its own: CMD insert "people" [documents: […]] db=0.4ms
    [GeneratedRegex("(?:^|[" + Spaces + @"""']|\[[0-9]{1,3}m)CMD [A-Za-z]{1,40} (?:\\{0,20}""[^""\n]{0,300}""|-|[0-9]{1,20}) (?=\[)", RegexOptions.CultureInvariant)]
    private static partial Regex ElixirCommand();

    [GeneratedRegex(" db=[0-9][0-9.e+-]*ms", RegexOptions.CultureInvariant)]
    private static partial Regex ElixirEnd();

    /// <summary>What the fields of the log have: the command's name, or null when it is another log.</summary>
    public static string? CommandOf(IReadOnlyDictionary<string, object?> fields)
    {
        object? Value(string name) => fields.FirstOrDefault(field => field.Key.Equals(name, StringComparison.OrdinalIgnoreCase)).Value;
        return Value("commandname") is string command && IsWhole(Value("requestid")) ? command : null;
    }

    private static bool IsWhole(object? value) => value switch
    {
        double d => d == Math.Floor(d) && double.IsFinite(d),
        float f => f == MathF.Floor(f) && float.IsFinite(f),
        decimal m => m == decimal.Floor(m),
        string s => s.AsSpan(s.StartsWith('-') ? 1 : 0) is { Length: > 0 } digits && !digits.ContainsAnyExceptInRange('0', '9'),
        _ => value is int or long or short or sbyte or byte or ushort or uint or ulong,
    };

    /// <summary>Whether the field is the one with a document.</summary>
    public static bool IsDocument(string name) => name.Equals("command", StringComparison.OrdinalIgnoreCase) || name.Equals("reply", StringComparison.OrdinalIgnoreCase);

    /// <summary>What goes out of that field. The event the app listens to has the document as an object, which goes
    /// whole.</summary>
    public static string HideDocument(object value, string command) =>
        (value is string { Length: <= CommandDocument.MaxOut } text ? Document(text, command) : null) ?? Redact.Redacted;

    /// <summary>The message without the documents that are in its fields, however the logging library wrote them in it, and
    /// the fields without their values.</summary>
    public static string CleanCommand(string message, Dictionary<string, object?> fields)
    {
        if (CommandOf(fields) is not { } command) return message;
        foreach (var name in fields.Keys.Where(IsDocument).ToList())
        {
            if (fields[name] is not string { Length: > 0 } document) continue;
            var clean = HideDocument(document, command);
            if (clean == document) continue;
            fields[name] = clean;
            message = message.Replace(document, clean, StringComparison.Ordinal);
            // Serilog writes a text in the message with its quotes escaped
            message = message.Replace(document.Replace("\"", "\\\""), clean.Replace("\"", "\\\""), StringComparison.Ordinal);
        }
        return message;
    }

    // The document without its values; null when it is not whole.
    private static string? Document(string text, string command)
    {
        try
        {
            using var _ = JsonDocument.Parse(text, new JsonDocumentOptions { MaxDepth = DeepestDocument });
        }
        // half of a pair of characters is not a JSON's either
        catch (Exception error) when (error is JsonException or ArgumentException)
        {
            return null;
        }
        return CommandDocument.Hide(text, command);
    }

    // The documents of the command in the text, without their values.
    private static List<Edit> CommandEdits(string text)
    {
        if (!text.Contains('{')) return [];
        var fields = (text.Contains("commandname", StringComparison.OrdinalIgnoreCase) && Request().IsMatch(text))
            || (text.Contains("The request", StringComparison.Ordinal) && RequestSentence().IsMatch(text));
        var dotnet = text.Contains("Command s", StringComparison.Ordinal) && DotnetCommand().IsMatch(text);
        var ruby = text.Contains(" | STARTED | ", StringComparison.Ordinal) && RubyCommand().IsMatch(text);
        if (!dotnet && !ruby) return fields ? DocumentEdits(text, FieldDocument(), null) : [];
        return DocumentEdits(text, DocumentLead(), m => (fields && m.Groups[1].Success) || (dotnet && m.Groups[2].Success) || (ruby && m.Groups[3].Success));
    }

    private static List<Edit> DocumentEdits(string text, Regex leads, Func<Match, bool>? isOne)
    {
        var edits = new List<Edit>();
        for (var lead = leads.Match(text); lead.Success;)
        {
            var at = lead.Index + lead.Length;
            if (isOne?.Invoke(lead) == false)
            {
                lead = leads.Match(text, at);
                continue;
            }
            // the quote the document is in, with the backslashes before it
            var mark = at;
            if (text[at - 1] is '"' or '\'' or '`')
            {
                mark--;
                while (mark > lead.Index && text[mark - 1] == '\\') mark--;
            }
            var end = mark == at ? EndOfDocument(text, at) : Redact.ClosingQuote(text, mark, at - 1) - (at - mark);
            var hidden = end > at ? HideEscaped(text[at..end], mark == at ? '\0' : text[at - 1]) : null;
            if (hidden is null)
            {
                // where the values end, nobody knows
                edits.Add(new(mark, text.Length, Redact.Redacted));
                break;
            }
            edits.Add(new(at, end, hidden, Whole: true));
            lead = leads.Match(text, end);
        }
        return edits;
    }

    // Where the document that opens at `at`, with no quotes around it, ends, or the end of the text.
    private static int EndOfDocument(string text, int at)
    {
        if (IsEscaped(text, at)) return Redact.ClosingBracket(text, at);
        var depth = 0;
        var quoted = false;
        for (var i = at; i < text.Length; i++)
        {
            var c = text[i];
            if (c == '"') quoted = !quoted;
            else if (quoted)
            {
                if (c == '\\') i++;
            }
            else if (c == '{') depth++;
            else if (c == '}' && --depth == 0) return i + 1;
        }
        return text.Length;
    }

    // {\"insert\"…: whatever is around the document, its own quotes have backslashes
    private static bool IsEscaped(string text, int at)
    {
        var i = at + 1;
        while (i < text.Length && IsSpace(text[i])) i++;
        return i < text.Length && text[i] == '\\';
    }

    // The document as it is in a text inside another, with the backslashes of each: it goes out the same way.
    private static string? HideEscaped(string written, char quote)
    {
        var mark = IsEscaped(written, 0) ? '"' : quote;
        var text = written;
        for (var level = 0; level <= MostLevels; level++)
        {
            if (Document(text, "") is { } hidden)
            {
                for (; level > 0; level--)
                {
                    hidden = hidden.Replace("\\", "\\\\", StringComparison.Ordinal);
                    if (mark != '\0') hidden = hidden.Replace(mark.ToString(), "\\" + mark, StringComparison.Ordinal);
                }
                return hidden;
            }
            if (!text.Contains('\\')) return null;
            text = Unescape(text);
        }
        return null;
    }

    private static string Unescape(string text)
    {
        const string letters = "nrtbf";
        const string written = "\n\r\t\b\f";
        var output = new StringBuilder(text.Length);
        for (var i = 0; i < text.Length; i++)
        {
            if (text[i] != '\\' || i + 1 == text.Length)
            {
                output.Append(text[i]);
                continue;
            }
            var c = text[++i];
            var digits = c switch { 'u' => 4, 'x' => 2, _ => 0 };
            if (digits > 0 && i + digits < text.Length && ushort.TryParse(text.AsSpan(i + 1, digits), NumberStyles.AllowHexSpecifier, CultureInfo.InvariantCulture, out var code))
            {
                output.Append((char)code);
                i += digits;
                continue;
            }
            var letter = letters.IndexOf(c, StringComparison.Ordinal);
            output.Append(letter < 0 ? c : written[letter]);
        }
        return output.ToString();
    }

    // The arguments of the command that Elixir's driver logs.
    private static List<Edit> ElixirEdits(string text)
    {
        if (!text.Contains("CMD ", StringComparison.Ordinal) || ElixirCommand().Match(text) is not { Success: true } lead) return [];
        var from = lead.Index + lead.Length;
        var to = text.Length;
        for (var m = ElixirEnd().Match(text, from); m.Success; m = m.NextMatch()) to = m.Index;
        return [new(from, to, Redact.Redacted)];
    }
}
