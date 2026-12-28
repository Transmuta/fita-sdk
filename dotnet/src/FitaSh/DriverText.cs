using System;
using System.Collections.Generic;
using System.Text;

namespace FitaSh;

/// <summary>
/// What a database driver writes in a text, and that never leaves the app (<c>contract/driver_text.json</c>): the
/// password in a connection address or string, and the values of the row in the message of an error
/// (<c>Key (email)=(ana@example.com) already exists.</c>).
/// </summary>
/// <remarks>
/// Entity Framework repeats that message in its log, and an instrumentation in the span: it is looked for in every
/// text, and no option lets it through. Beyond the contract, the lines Npgsql adds to its error leave whole, when the
/// connection has <c>Include Error Detail=true</c>. What says where it broke stays: the constraint, the table and the
/// columns, and the statement a library repeats, without its values. It only goes forward over a text that comes from outside, with no regular expression.
/// </remarks>
internal static partial class DriverText
{
    /// <summary>The text without the passwords and the values.</summary>
    public static string Clean(string text)
    {
        // most texts have none of these signs, and cost one look
        if (!text.AsSpan().ContainsAny(Signs) && !text.Contains(Dash, StringComparison.Ordinal) && !text.Contains(InSql, StringComparison.Ordinal)) return text;
        var output = text;
        if (output.Contains("://", StringComparison.Ordinal)) output = HideAddresses(output);
        if (output.Contains(';')) output = HideConnectionStrings(output);
        if (output.Contains('\n')) output = WithoutLines(output);
        output = HideStatements(output);
        foreach (var sentence in Sentences)
        {
            if (output.Contains(sentence.Sign) && output.Contains(sentence.Start, StringComparison.Ordinal)) output = Hide(output, sentence);
        }
        return output.Contains('\n') || output.Contains("\\n", StringComparison.Ordinal) ? HideServerLines(output) : output;
    }

    // A text being copied, with the pieces to hide, in order, replaced.
    private sealed class Copy(string text)
    {
        private StringBuilder? _output;
        private int _done;

        public void Hide(int from, int to)
        {
            Skip(from, to);
            _output!.Append(Redact.Redacted);
        }

        public void Skip(int from, int to)
        {
            _output ??= new StringBuilder(text.Length);
            _output.Append(text, _done, from - _done);
            _done = to;
        }

        /// <summary>Up to where the text is already copied or hidden.</summary>
        public int Done => _done;

        public string End() => _output is null ? text : _output.Append(text, _done, text.Length - _done).ToString();
    }

    // The search of one text, which only goes forward: a mark already found further on, or that is in no other
    // place, is not looked for again. Without this, a text with the same beginning thousands of times would be read
    // to the end each time.
    private sealed class Seeker(string text)
    {
        private readonly Dictionary<string, int> _found = new(StringComparer.Ordinal);

        public string Text => text;

        // Where the mark is from `from` on, or the end of the text.
        public int Seek(string mark, int from)
        {
            if (_found.TryGetValue(mark, out var known) && known >= from) return known;
            var at = IndexOf(text, mark, from);
            if (at < 0) at = text.Length;
            _found[mark] = at;
            return at;
        }

        // The line break from `from` on, or the end of the text. A text shown as code has it as \n written out.
        public int SeekBreak(int from) => Math.Min(Seek("\n", from), Seek("\\n", from));

        // The last mark of the line of `from`, or the end of the text: a value may have a line break in it.
        public int LastOfLine(string mark, int from)
        {
            var end = Math.Min(text.Length, SeekBreak(from) - 1 + mark.Length);
            var at = from < end ? text.AsSpan(from, end - from).LastIndexOf(mark, StringComparison.Ordinal) : -1;
            return at < 0 ? text.Length : from + at;
        }
    }

    // From past the end too, and never by culture.
    private static int IndexOf(string text, string mark, int from) =>
        from >= text.Length ? -1 : text.IndexOf(mark, from, StringComparison.Ordinal);

    private static bool At(string text, int at, string mark) => string.CompareOrdinal(text, at, mark, 0, mark.Length) == 0;

    private static bool IsSpace(char c) => (char.IsWhiteSpace(c) && c != '\u0085') || c == '\ufeff';

    // ----- the sentences of the databases -----

    // Where the value that starts at `from` ends, or -1 when it is not one.
    private delegate int End(Seeker s, int from);

    // What may be there and is not a value.
    private delegate bool Kept(ReadOnlySpan<char> piece);

    // A character the sentence has, what comes before the value and where the value ends. `Then`: after the start comes
    // a type and then this, not further than `Within` (for type integer: "). `Quote`: the one that opens the value, which a text shown as code has
    // after a backslash.
    private sealed record Sentence(char Sign, string Start, End End, string? Then = null, char? Quote = null, int Within = Between);

    private static Sentence Quoted(char quote, string start, End end, string? then = null) => new(quote, start, end, then, quote);

    // column "…" does not exist: a name stays, and the value of who mixed up the quotes does not.
    private static Sentence Missing(string what) => Quoted('"', what + " ", Unless(IsName, UpToQuote(" does not exist")));

    // how far the columns of a key go: Key (email)=(
    private const int Columns = 1000;
    // how far the value is from the start of a sentence with something in between, as a type
    private const int Between = 300;
    // the same for Prisma, which writes lines of the app's code there
    private const int Code = 2000;
    // how long a word or a name is
    private const int ShortPiece = 300;

    private const string BadValue = "Bad value for type ";
    private const string InSql = " in SQL ";

    // those of the sentences, of an address (://), of a connection string and of a line
    private static readonly System.Buffers.SearchValues<char> Signs = System.Buffers.SearchValues.Create("\"'`({[\n:;\\$");
    private static readonly System.Buffers.SearchValues<char> WordLetters = System.Buffers.SearchValues.Create("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_");
    private static readonly System.Buffers.SearchValues<char> NotSigns = System.Buffers.SearchValues.Create("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_0123456789'\"");
    private static readonly System.Buffers.SearchValues<char> NameLetters = System.Buffers.SearchValues.Create("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_0123456789.$ -");

    private static readonly End KeyMarks = UpTo(") already exists", ") is not present in", ") is still referenced", ") conflicts with");

    // in the order of the contract
    private static readonly Sentence[] Sentences =
    [
        // Postgres, in any language of the server
        new('(', ")=(", KeyEnd),
        new('(', "Failing row contains (", RowEnd),
        Quoted('"', "invalid input syntax for ", ToLast("\""), ": "),
        Quoted('"', "invalid input value for ", ToLast("\""), ": "),
        Quoted('"', "malformed array literal: ", ToLast("\"")),
        Quoted('"', "malformed record literal: ", ToLast("\"")),
        Quoted('"', "field value out of range: ", ToLast("\"")),
        Quoted('"', "value ", UpToQuote(" is out of range")),
        Quoted('"', " at or near ", Unless(IsWord, NearEnd)),
        Missing("column"),
        // SQLite
        Quoted('"', "near ", Unless(IsWord, UpToQuote(": syntax error"))),
        Quoted('"', "unrecognized token: ", ToLast("\"")),
        // MySQL and MariaDB
        Quoted('\'', "Duplicate entry ", EntryEnd),
        Quoted('\'', "Truncated incorrect ", ToLast("'"), " value: "),
        Quoted('\'', " value: ", UpTo("' for column", "' for function")),
        Quoted('\'', " near ", UpTo("' at line ")),
        // SQL Server
        new('(', "The duplicate key value is (", (s, from) => s.Seek(").", from)),
        Quoted('\'', "varchar value ", UpTo("' to data type")),
        Quoted('\'', "Truncated value: ", ToLast("'")),
        // Oracle
        new('(', "row with column values (", ToLast(")")),
        // MongoDB
        new('{', "dup key: {", ToLast("}")),
        // what a library adds: the parameters of the statement
        new('\n', "\nparams: ", (s, _) => s.Text.Length),
        new('\\', "\\nparams: ", (s, _) => s.Text.Length),
        new('[', "[parameters: ", ToLast("]")),
        // Go, in the answer of a service, about an address it could not read
        Quoted('"', "invalid port ", UpToQuote(" after host")),
        Quoted('"', "invalid URL escape ", ToLast("\"")),
        // Postgres, a value that does not fit its format
        Quoted('"', "invalid value ", UpTo("\" for \"", "\\\" for \\\"")),
        // Java's Postgres driver, in the answer of a service
        new(':', BadValue, (s, from) => s.SeekBreak(from), " : "),
        new(':', BadValue + "timestamp/date/time: ", (s, from) => s.SeekBreak(from)),
        new('S', " started at position ", (s, from) => s.Seek(". Expected ", from), InSql),
        // Laravel, which writes the values with no quotes: the whole statement goes
        new('(', " (Connection: ", ToLastParenthesis, ", SQL: "),
        new('(', " (SQL: ", ToLastParenthesis),
        // more of Postgres
        Missing("role"),
        Missing("database"),
        Missing("relation"),
        Quoted('"', "invalid value for parameter ", ToLast("\""), ": "),
        Quoted('"', " in tsquery: ", ToLast("\"")),
        Quoted('"', "time zone ", UpToQuote(" not recognized")),
        // more of SQLite
        Quoted('"', "no such column: ", Unless(IsName, UpToQuote(" - should this be"))),
        new(':', "no such column: ", UnlessNamed),
        Quoted('\'', "bad JSON path: ", ToLast("'")),
        // more of MySQL
        Quoted('\'', "XPATH syntax error: ", ToLast("'")),
        Quoted('\'', " can't be set to the value of ", ToLast("'")),
        Quoted('\'', "Unknown column ", Unless(IsName, UpTo("' in '"))),
        Quoted('\'', "Unknown database ", Unless(IsName, ToLast("'"))),
        // more of MongoDB
        Quoted('\'', "Failed to parse ", UpTo("' in $convert"), " "),
        Quoted('\'', "Error parsing date string ", UpTo("'; ")),
        Quoted('"', "unrecognized time zone identifier: ", ToLast("\"")),
        new('{', " with non-numeric argument: {", ToLast("}")),
        new('{', " of non-numeric type. {", UpTo("} has the field ")),
        new('{', "Cannot create field ", ToLast("}"), " in element {"),
        new(':', "unknown operator: ", UnlessNamed),
        new('$', "Unknown expression ", UnlessNamed),
        Quoted('\'', "no such command: ", ToLast("'")),
        // Redis, and its client for Python
        Quoted('\'', "unknown command ", UpTo("', with args beginning")),
        Quoted('`', "unknown command ", UpTo("`, with args beginning")),
        Quoted('\'', "with args beginning with: ", ToLast("'")),
        Quoted('`', "with args beginning with: ", ToLast("`")),
        Quoted('\'', "unknown subcommand ", UpTo("'. Try ")),
        Quoted('\'', " for CONFIG SET - ", ToLast("'")),
        Quoted('\'', "Error in ACL SETUSER modifier ", UpTo("': ")),
        Quoted('\'', "user_script:", ToLast("'"), " near "),
        new('(', "Command # ", UpTo(") of pipeline caused error"), " ("),
        // Prisma: the object of the call, with the values in it, up to the blank line
        new('{', "` invocation", (s, from) => s.Seek("\n\n", from), "{\n", Within: Code),
        new('{', "` invocation", (s, from) => s.Seek("\\n\\n", from), "{\\n", Within: Code),
    ];

    private static string Hide(string text, Sentence sentence)
    {
        var s = new Seeker(text);
        var output = new Copy(text);
        int at;
        for (var i = IndexOf(text, sentence.Start, 0); i >= 0; i = IndexOf(text, sentence.Start, at))
        {
            at = i + sentence.Start.Length;
            var value = ValueOf(s, sentence, at);
            var end = value < 0 ? -1 : sentence.End(s, value);
            if (value < 0 || end <= value) continue;
            output.Hide(value, end);
            at = end;
        }
        return output.End();
    }

    // Where the value starts, after the start of the sentence, or -1.
    private static int ValueOf(Seeker s, Sentence sentence, int from)
    {
        var at = from;
        if (sentence.Then is { } then)
        {
            at = s.Seek(then, from) + then.Length;
            if (at - from > sentence.Within) return -1;
        }
        if (sentence.Quote is not { } quote) return at;
        while (at < s.Text.Length && s.Text[at] == '\\') at++;
        return at < s.Text.Length && s.Text[at] == quote ? at + 1 : -1;
    }

    // The value goes up to the first of the marks. Without one, it is not a value.
    private static End UpTo(params string[] marks) => (s, from) =>
    {
        var end = s.Text.Length;
        foreach (var mark in marks) end = Math.Min(end, s.Seek(mark, from));
        return end < s.Text.Length ? end : -1;
    };

    // The same, for a value between double quotes, which may have a backslash before them.
    private static End UpToQuote(string after) => UpTo('"' + after, "\\\"" + after);

    // The value goes up to the last mark of the line.
    private static End ToLast(string mark) => (s, from) => s.LastOfLine(mark, from);

    // The value goes up to the last parenthesis of the text.
    private static int ToLastParenthesis(Seeker s, int from)
    {
        var at = s.Text.LastIndexOf(')');
        return at >= from ? at : s.Text.Length;
    }

    private static End Unless(Kept kept, End end) => (s, from) =>
    {
        var to = end(s, from);
        return to < from || (to - from <= ShortPiece && kept(s.Text.AsSpan(from, to - from))) ? -1 : to;
    };

    // The rest of the line, unless what is there, with no quotes around it, is a name and nothing else.
    private static int UnlessNamed(Seeker s, int from)
    {
        var text = s.Text;
        if (from >= text.Length || text[from] is '"' or '\'' or '\\') return -1;
        var to = s.SeekBreak(from);
        var name = text.AsSpan(from, to - from).IndexOfAnyExcept(NameLetters);
        if (name < 0) return -1;
        var end = from + name;
        var closes = end + 1 == text.Length || !IsInValue(text[end + 1]);
        return closes && "\"'\\)]},;:…".Contains(text[end]) ? -1 : to;
    }

    private static int KeyEnd(Seeker s, int from)
    {
        // the parenthesis of the columns, near and on the same line
        var low = Math.Max(0, from - Columns);
        var before = s.Text.AsSpan(low, from - 3 - low);
        var open = before.LastIndexOf(" (", StringComparison.Ordinal);
        if (open < 0 || before[open..].Contains('\n')) return -1;
        var end = KeyMarks(s, from);
        return end >= 0 ? end : s.LastOfLine(")", from);
    }

    private static int RowEnd(Seeker s, int from)
    {
        var text = s.Text;
        for (var at = IndexOf(text, ")", from); at >= 0; at = IndexOf(text, ")", at + 1))
        {
            var after = at + 1 < text.Length && text[at + 1] == '.' ? at + 2 : at + 1;
            if (after == text.Length || text[after] is '\n' or '\r' or '"' or '\'' or '\\' or ']') return at;
        }
        return text.Length;
    }

    // The value may have the end of the sentence in it, and a line break.
    private static int EntryEnd(Seeker s, int from)
    {
        var end = s.LastOfLine("' for key", from);
        return end < s.Text.Length ? end : s.Seek("' for key", from);
    }

    // The quote that closes a piece of the query, which can have quotes of its own.
    private static int NearEnd(Seeker s, int from)
    {
        var text = s.Text;
        for (var at = IndexOf(text, "\"", from + 1); at >= 0; at = IndexOf(text, "\"", at + 1))
        {
            if (at + 1 == text.Length || IsSpace(text[at + 1]) || "\\),.:;']}".Contains(text[at + 1])) return at;
        }
        return text.Length;
    }

    // A word of SQL, or only signs.
    private static bool IsWord(ReadOnlySpan<char> piece) => !piece.ContainsAnyExcept(WordLetters) || !piece.ContainsAny(NotSigns);

    private static bool IsName(ReadOnlySpan<char> piece) => !piece.ContainsAnyExcept(NameLetters);
}
