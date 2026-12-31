using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;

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
/// columns, and the statement a library repeats, or an ORM logs, without its values. It only goes forward over a text that comes
/// from outside.
/// </remarks>
internal static partial class DriverText
{
    /// <summary>What else is known of a text besides what is written in it.</summary>
    /// <param name="Mysql">The error is MySQL's or MariaDB's, where what is between double quotes is a text.</param>
    /// <param name="Query">The logger is the one of an ORM's queries.</param>
    /// <param name="Gorm">It is what GORM logs: the values it writes are between double quotes, where its names are not.</param>
    public readonly record struct Known(bool Mysql, bool Query, bool Gorm = false);

    /// <summary>The text without the passwords and the values.</summary>
    public static string Clean(string text, Known known = default) =>
        KeepBoth(HidePasswords(text), ElixirEdits, (it, elixir) => KeepBoth(it, CommandEdits, (rest, command) => CleanRest(rest, known, elixir || command)));

    private static string CleanRest(string text, Known known, bool hasLog)
    {
        if (!known.Query) return Read(text, known, hasLog);
        // a text that is only a row goes first: a value in it could be taken for the start of a query
        return HideBrackets(text, true) ?? HideOpening(Read(text, known, hasLog));
    }

    /// <summary>The text without the password of an address.</summary>
    public static string HidePasswords(string text) => text.Contains("://", StringComparison.Ordinal) ? HideAddresses(text) : text;

    // What comes first is what the text is, and the rules read it in that order. But where a statement ends is not always
    // certain: a value may have a quote nobody escaped, or a database's error in it, and a text may be many logs, one after
    // the other. So each rule also reads, alone, the text as it came, and what any of the readings hides is hidden.
    private static string Read(string text, Known known, bool hasLog)
    {
        if (text.Contains('\n') && WithoutLines(text) is var rest && rest != text)
        {
            // the lines that left may be the ones that say which database it is
            known = known with { Mysql = IsMysql(text, known) };
            text = rest;
        }
        var inOrder = InOrder(text, known);
        // most texts have neither a value nor a statement, and are read once
        if (inOrder == text && !HasFirstWord(text)) return text;
        return HideAny(text, it =>
        {
            var mysql = IsMysql(it, known);
            var told = HideSentences(it, 0);
            var joined = hasLog || inOrder != text;
            List<(string, string)> readings =
            [
                (it, it == text ? inOrder : InOrder(it, known)),
                (it, HideStatements(it, mysql, null)),
                (it, HideBeforeError(it, mysql, null, toLast: true)),
                (it, told),
                (it, HideQueryLog(it, known, mysql, null, onlyLeads: true)),
                (it, HideEachStatement(it, known, mysql, joined)),
            ];
            // as though the statements with more words before the table weren't any: what follows them may be read otherwise
            var plainer = MoreWords().Replace(it, word => new string('x', word.Length));
            if (plainer != it) readings.Add((plainer, InOrder(plainer, known)));
            // a value in a sentence may have `params: [` in it, which takes what is after it, a query with values too
            var blank = BlankHidden(it, told);
            if (blank != it) readings.Add((blank, InOrder(blank, known)));
            // in standard SQL a backslash escapes nothing: the quote after it closes the value
            var standard = it.Replace("\\'", "x'", StringComparison.Ordinal);
            if (standard != it)
            {
                readings.Add((standard, InOrder(standard, known)));
                readings.Add((standard, HideStatements(standard, mysql, null)));
                readings.Add((standard, HideBeforeError(standard, mysql, null, toLast: true)));
                readings.Add((standard, HideEachStatement(standard, known, mysql, joined)));
                var both = MoreWords().Replace(standard, word => new string('x', word.Length));
                if (both != standard) readings.Add((both, InOrder(both, known)));
            }
            return readings;
        });
    }

    // It only matters where there is something between double quotes.
    private static bool IsMysql(string text, Known known) =>
        text.Contains('"') && (known.Mysql || (SaysMysql().IsMatch(text) && !SaysOther().IsMatch(text)));

    // Knowing the logger never hides less: its rules read what is left of the text after all the others.
    private static string InOrder(string text, Known known) => known.Query ? Once(Once(text, known with { Query = false }), known) : Once(text, known);

    private static string Once(string text, Known known)
    {
        // most texts have none of these signs, and cost one look
        if (!text.AsSpan().ContainsAny(Signs) && !Array.Exists(OtherSigns, sign => text.Contains(sign, StringComparison.Ordinal))) return HideQueryLog(text, known, false, null);
        var output = text;
        if (output.Contains(';')) output = HideConnectionStrings(output);
        var mysql = IsMysql(output, known);
        output = HideExpressions(HideNpgsqlParameters(output));
        // What comes first is what the text is: a query in the value of a sentence is not one, nor a sentence in the value of
        // a query. So a query after a sentence waits for the sentences before it.
        var rest = 0;
        output = HideQueries(output, known, mysql, of =>
        {
            var starts = new SentenceStarts(of);
            return (from, to) =>
            {
                if (starts.Next(from) >= to) return false;
                rest = Math.Max(rest, of.Length - to);
                return true;
            };
        });
        if (rest > 0) output = HideQueries(HideSentences(output, rest), known, mysql, null);
        output = HideSentences(output, 0);
        return output.Contains('\n') || output.Contains("\\n", StringComparison.Ordinal) ? HideServerLines(output) : output;
    }

    // what some texts have in the place of a sign
    private static readonly string[] OtherSigns = [Dash, InSql, NotAddress, "failingDocumentId", "consideredValue"];

    // the fields before anything reads the statement in them as one of a sentence
    private static string HideQueries(string text, Known known, bool mysql, AfterSentence? sentences) =>
        HideQueryLog(HideStatements(HideQueryFields(text, mysql, sentences), mysql, sentences), known, mysql, sentences);

    // The sentences with which a driver repeats a value: the ones that start before the last `rest` characters.
    private static string HideSentences(string text, int rest)
    {
        if (text.Contains("failingDocumentId", StringComparison.Ordinal) || text.Contains("consideredValue", StringComparison.Ordinal)) text = HideConsidered(text, rest);
        if (text.Contains(NotAddress, StringComparison.Ordinal)) text = HideNotAddress(text, rest);
        foreach (var sentence in Sentences)
        {
            if (text.Contains(sentence.Sign) && text.Contains(sentence.Start, StringComparison.Ordinal)) text = Hide(text, sentence, rest);
        }
        return text;
    }

    // Where the next sentence starts, from a place on, which only goes forward.
    private sealed class SentenceStarts(string text)
    {
        private readonly Seeker _seek = new(text);
        private string[]? _starts;
        private int _line;
        private int _next = -1;

        public int Next(int at)
        {
            // most texts have no query, and do not need them looked for
            if (_starts is null)
            {
                _starts = Array.FindAll(Starts, start => text.Contains(start, StringComparison.Ordinal));
                // Python's, whose value comes before it: from the start of its line
                var address = IndexOf(text, NotAddress, 0);
                _line = address < 0 ? text.Length : text.AsSpan(0, address).LastIndexOf('\n') + 1;
            }
            if (_next >= at) return _next;
            _next = _line < at ? text.Length : _line;
            foreach (var start in _starts) _next = Math.Min(_next, _seek.Seek(start, at));
            return _next;
        }
    }

    // what Python says of an address, where the value comes before the sentence: 'ana' does not appear to be an IPv4 or …
    private const string NotAddress = " does not appear to be an IPv4 or IPv6 ";

    [GeneratedRegex(@"(?:^|[^A-Za-z0-9_])b?([""'])", RegexOptions.CultureInvariant)]
    private static partial Regex OpensQuote();

    private static string HideNotAddress(string text, int rest)
    {
        var output = new Copy(text);
        var at = 0;
        for (var i = IndexOf(text, NotAddress, 0); i >= 0; i = IndexOf(text, NotAddress, at))
        {
            var line = at + text.AsSpan(at, i - at).LastIndexOf('\n') + 1;
            at = i + NotAddress.Length;
            // asyncpg's, whose sentence has the value twice
            if (text.AsSpan(line, i - line).Contains("invalid input for query argument $", StringComparison.Ordinal)) continue;
            var start = i;
            while (start > line && char.IsAsciiDigit(text[start - 1])) start--;
            if (start == i && i > line) start = OpeningQuote(text, line, i, rest);
            // with no digits, the quote right before the sentence stays
            var end = start < i && char.IsAsciiDigit(text[i - 1]) ? i : i - 1;
            if (start < end) output.Hide(start, end);
        }
        return output.End();
    }

    // After the first quote of the line that opens a value, which may have others inside, or `to`.
    private static int OpeningQuote(string text, int line, int to, int rest)
    {
        var from = Math.Max(0, line - 1);
        for (var m = OpensQuote().Match(text[from..to]); m.Success; m = m.NextMatch())
        {
            var start = from + m.Index + m.Length;
            if (rest > 0 && start > text.Length - rest) break;
            if (text[start - 1] == text[to - 1] && start < to - 1) return start;
        }
        return to;
    }

    // the text says that the database is MySQL or MariaDB
    [GeneratedRegex(@"(?i:error in your SQL syntax|my_?sql|mariadb|(?<![a-z0-9_])(?:error [0-9]{4} \([a-z0-9_]{5}\)|SQLSTATE\[[a-z0-9_]{5}\]: [^\n:]{1,100}: [1-9][0-9]{3} "
        + @"|SQLSTATE\[42S[0-9]{2}\]|ER_[a-z]{2,30}_|Unknown column '|Duplicate entry '))", RegexOptions.CultureInvariant)]
    private static partial Regex SaysMysql();

    [GeneratedRegex(@"\[Microsoft\]|(?<![A-Za-z0-9_])ORA-[0-9]", RegexOptions.CultureInvariant)]
    private static partial Regex SaysOther();

    // what MongoDB puts in errInfo when a document does not pass the collection's validation
    [GeneratedRegex(@"(?:failingDocumentId|consideredValues?)(?:\\*[""'])?[" + Spaces + "]{0,20}(?:=>|[:=])[" + Spaces + "]{0,20}", RegexOptions.CultureInvariant)]
    private static partial Regex Considered();

    private static string HideConsidered(string text, int rest)
    {
        var output = new Copy(text);
        var at = 0;
        while (at <= text.Length && Considered().Match(text, at) is { Success: true } m && m.Index + m.Length <= text.Length - rest)
        {
            var start = m.Index + m.Length;
            at = Redact.EndOfValue(text, start);
            if (at > start) output.Hide(start, at);
        }
        return output.End();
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
            if (from > _done) _output.Append(text, _done, from - _done);
            _done = to;
        }

        public string End() => _output is null ? text : _output.Append(text, _done, text.Length - _done).ToString();
    }

    // The search of one text, which only goes forward: a mark already found further on, or that is in no other
    // place, is not looked for again. Without this, a text with the same beginning thousands of times would be read
    // to the end each time.
    private sealed class Seeker(string text)
    {
        private readonly Dictionary<string, int> _found = new(StringComparer.Ordinal);
        private readonly Dictionary<Regex, int> _places = [];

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

        // The same for a pattern, each one looked for by itself.
        public int Seek(Regex mark, int from)
        {
            if (_places.TryGetValue(mark, out var known) && known >= from) return known;
            return _places[mark] = Find(mark, text, from);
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

        // The same, where only a real line break ends the line, and not one written as \n.
        public int LastWritten(string mark, int from)
        {
            var at = text.AsSpan(from, Seek("\n", from) - from).LastIndexOf(mark, StringComparison.Ordinal);
            return at < 0 ? text.Length : from + at;
        }
    }

    // From past the end too, and never by culture.
    private static int IndexOf(string text, string mark, int from) =>
        from >= text.Length ? -1 : text.IndexOf(mark, from, StringComparison.Ordinal);

    private static bool At(string text, int at, string mark) => string.CompareOrdinal(text, at, mark, 0, mark.Length) == 0;

    internal static bool IsSpace(char c) => char.IsWhiteSpace(c) || c == '\ufeff';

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

    // What Postgres expected of a JSON, and what it found.
    private static Sentence Expected(string what) => Quoted('"', "Expected " + what + ", but found ", ToLast("\""));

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
        new('[', "[parameters: ", (s, from) => s.LastWritten("]", from)),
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
        // a number that does not fit, with the expression around it, in MySQL
        Quoted('\'', " value is out of range in ", ToLast("'")),
        // what Postgres says of a JSON, without the label of its line
        Quoted('"', "Token ", UpToQuote(" is invalid")),
        Expected("end of input"),
        Expected("array element or \"]\""),
        Expected("\",\" or \"]\""),
        Expected("\":\""),
        Expected("JSON value"),
        Expected("string"),
        Expected("string or \"}\""),
        Expected("\",\" or \"}\""),
        new(':', "JSON data, line ", (s, from) => s.SeekBreak(from), ": "),
        // Python's asyncpg, which cuts the value: $1: 'ana' ('str' object cannot be interpreted as an integer)
        new('(', "invalid input for query argument $", ToReason, ": "),
        // Go's pgx, which writes any value there
        new('(', "unable to encode ", ToFormat),
        Quoted('\'', "invalid UUID ", ToLast("'")),
        Quoted('"', "invalid UUID ", ToLast("\"")),
        // a piece of the statement, in a database that says nothing after it
        Quoted('"', "near ", PieceEnd),
        // MongoDB, the query it could not run
        new(':', "error processing query: ", ToSort, "Tree: ", Within: Code),
        // Hibernate's parameters, and what it read, in the answer or in the log of a service
        new('[', "binding parameter ", ToLastBracket, "- ["),
        new('[', "extracted value ", ToLastBracket, "-> ["),
        new('[', "extracted value ", ToLastBracket, "- ["),
        // EF Core's, TypeORM's, Drizzle's and knex's
        new('[', "[Parameters=[", ToCommandType),
        new('\'', "was detected as changed from '", UpToLast("' and will be marked as modified")),
        new('{', "with key '{", UpTo("}'")),
        new('{', "with key '\"{", UpTo("}\"'")),
        new('{', "with the key value '{", UpTo("}'")),
        new('{', "with the key value '\"{", UpTo("}\"'")),
        new('[', "-- PARAMETERS: [", ToLast("]")),
        new('[', "-- params: [", ToLast("]")),
        new('[', "bindings: [", ToKnexUid),
        new('[', "bindings\":[", ToKnexUid),
        new('[', "bindings\\\":[", ToKnexUid),
        // Prisma: the object of the call, with the values in it, up to the blank line
        new('{', "` invocation", (s, from) => s.Seek("\n\n", from), "{\n", Within: Code),
        new('{', "` invocation", (s, from) => s.Seek("\\n\\n", from), "{\\n", Within: Code),
    ];

    private static readonly string[] Starts = [.. Sentences.Select(sentence => sentence.Start).Distinct(), "failingDocumentId", "consideredValue"];

    private static string Hide(string text, Sentence sentence, int rest)
    {
        var s = new Seeker(text);
        var output = new Copy(text);
        int at;
        for (var i = IndexOf(text, sentence.Start, 0); i >= 0 && i < text.Length - rest; i = IndexOf(text, sentence.Start, at))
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
            if (at - from > sentence.Within || at > s.Text.Length) return -1;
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

    // The value goes up to the last " (" of the line, which says what is wrong with it, and may repeat the value.
    private static int ToReason(Seeker s, int from)
    {
        var at = s.LastWritten(NotAddress, from);
        return at < s.Text.Length ? at : s.LastWritten(" (", from);
    }

    // The value goes up to the last parenthesis, or bracket, of the text.
    private static int ToLastParenthesis(Seeker s, int from) => LastOf(s.Text, ')', from);

    private static int ToLastBracket(Seeker s, int from) => LastOf(s.Text, ']', from);

    private static int LastOf(string text, char mark, int from)
    {
        var at = text.LastIndexOf(mark);
        return at >= from ? at : text.Length;
    }

    private static End UpToLast(string mark) => (s, from) =>
    {
        var at = s.Text.LastIndexOf(mark, StringComparison.Ordinal);
        return at >= from ? at : s.Text.Length;
    };

    // Entity Framework's: the last end mark of the line, because a value may have one, or the first one further on. With none
    // the text was cut, and it goes to the end, unless Entity Framework hid the values itself: @p='?'.
    private static int ToCommandType(Seeker s, int from)
    {
        const string mark = "], CommandType='";
        var next = s.Seek(mark, from);
        if (next == s.Text.Length) return NoValues().IsMatch(s.Text, from) ? -1 : next;
        var last = s.LastWritten(mark, from);
        return last < s.Text.Length ? last : next;
    }

    [GeneratedRegex(@"\G(?:@?[A-Za-z0-9_]{1,100}='\?'(?: \([^()]{0,100}\))*(?:, )?){1,300}\]", RegexOptions.CultureInvariant)]
    private static partial Regex NoValues();

    private static readonly string[] Formats = [" into binary format for ", " into text format for "];

    // Go's pgx: up to the last of its two ends of the line.
    private static int ToFormat(Seeker s, int from)
    {
        var last = -1;
        foreach (var mark in Formats)
        {
            if (s.Seek(mark, from) < s.Seek("\n", from)) last = Math.Max(last, s.LastWritten(mark, from));
        }
        return last;
    }

    // Only a piece with a quote in it, or cut in the middle, has a value.
    private static int PieceEnd(Seeker s, int from)
    {
        var to = s.Seek(ClosesPiece(), from);
        return s.Seek("'", from) < to ? to : -1;
    }

    private static int ToSort(Seeker s, int from) =>
        Math.Min(Math.Min(s.Seek("\nSort: ", from), s.Seek("\\nSort: ", from)), s.Seek(" planner returned error", from));

    // The bracket right before what only knex writes next.
    private static int ToKnexUid(Seeker s, int from)
    {
        var uid = s.Seek("__knexQueryUid", from);
        // with no bracket between the two, looking back for each one would read the text again
        return uid < s.Text.Length && s.Seek("]", from) < uid ? from + s.Text.AsSpan(from, uid - from).LastIndexOf(']') : -1;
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
    private static int NearEnd(Seeker s, int from) => Find(ClosesPiece(), s.Text, from + 1);

    [GeneratedRegex(@"""(?=\z|[" + Spaces + @"\\),.:;'\]}])", RegexOptions.CultureInvariant)]
    private static partial Regex ClosesPiece();

    // A word of SQL, or only signs.
    private static bool IsWord(ReadOnlySpan<char> piece) => !piece.ContainsAnyExcept(WordLetters) || !piece.ContainsAny(NotSigns);

    private static bool IsName(ReadOnlySpan<char> piece) => !piece.ContainsAnyExcept(NameLetters);
}
