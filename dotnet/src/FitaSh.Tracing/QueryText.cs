using System;
using System.Buffers;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;
using FitaSh.Internal;

namespace FitaSh.Tracing;

/// <summary>
/// The query of a database span (<c>db.query.text</c>, <c>db.statement</c>) without the values written in it
/// (<c>contract/driver_text.json</c>, <c>queries</c>): the app writes some by hand, and some instrumentations put each
/// parameter in the place of its placeholder. What the query does stays: the words, the names and the placeholders.
/// </summary>
/// <remarks>No option lets a value through. It goes forward over the text, once, and an end that is not there takes
/// everything up to the end.</remarks>
internal sealed partial class QueryText
{
    private static readonly string[] Queries = ["db.query.text", "db.statement"];
    private static readonly string[] Operations = ["db.operation.name", "db.operation"];

    // the systems by how their name starts, as in the contract
    private static readonly string[] LikeMysql = ["mysql", "mariadb", "bigquery", "gcp.bigquery", "neo4j"];
    private static readonly string[] PlainBackslash =
        ["postgres", "sqlite", "mssql", "microsoft.sql_server", "oracle", "cockroachdb", "db2", "ibm.db2", "h2", "hsqldb", "derby"];

    private static readonly string[] Documents = ["mongodb", "elasticsearch", "opensearch", "dynamodb", "aws.dynamodb", "couchdb"];
    private static readonly string[] LikeRedis = ["redis", "valkey", "memcached"];
    private const string Mongodb = "mongodb";

    private static readonly SearchValues<char> NameLetters = SearchValues.Create("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_0123456789.$ -");

    // what goes out is at most this size (the redaction cuts it there), and what comes after it is not read
    private const int MaxOut = 32 * 1024;
    // how long a name between quotes, a command and the start of a key are
    private const int LongestName = 300;
    private const int LongestCommand = 30;
    private const int LongestKey = 40;

    // What a backslash does in a text of the query.
    private enum Backslash { Escapes, Plain, Unknown }

    private readonly string _text;
    private readonly bool _mysql;
    // whether what is between double quotes is a text, and not a name
    private readonly bool _texts;
    private readonly Backslash _backslash;

    // of a document of MongoDB: whether its first text is still to come, and what the span says it does
    private bool _first;
    private string _operation = "";

    private QueryText(string text, string system)
    {
        _text = text;
        _mysql = StartsWithAny(system, LikeMysql);
        // SQLite takes a text between double quotes, and GORM writes its values so
        _texts = _mysql || (text.Contains('`') && IsTableInBackticks());
        _backslash = _mysql ? Backslash.Escapes : StartsWithAny(system, PlainBackslash) ? Backslash.Plain : Backslash.Unknown;
    }

    // A piece of the query: where it ends and, when it is not to stay, what goes in its place.
    private readonly record struct Piece(int End, string? Instead = null);

    /// <summary>The name of the span, without the values of its queries, which leave <paramref name="attributes"/>
    /// too. A command nobody knows is what somebody sent, and leaves the operation and the name.</summary>
    public static string HideSpan(string name, Dictionary<string, object?> attributes)
    {
        var system = ((attributes.GetValueOrDefault("db.system.name") ?? attributes.GetValueOrDefault("db.system")) as string ?? "").ToLowerInvariant();
        var redis = StartsWithAny(system, LikeRedis);
        List<string> Texts(string[] keys) => [.. keys.Where(key => attributes.GetValueOrDefault(key) is string)];
        var own = Texts(Queries);
        var operations = redis || system.StartsWith(Mongodb, StringComparison.Ordinal) ? Texts(Operations) : [];
        if (own.Count == 0 && operations.Count == 0) return name;

        var operation = operations.Count > 0 ? (string)attributes[operations[0]]! : "";
        var unknown = operations.SelectMany(key => Words((string)attributes[key]!))
            .Where(word => word != "?" && !(redis ? Commands.IsRedis(word) : Commands.IsMongodb(word))).ToList();
        // some instrumentations name the span after the beginning of the query
        var written = name.AsSpan().ContainsAny('\'', '"');
        foreach (var key in own)
        {
            var query = (string)attributes[key]!;
            written |= query.StartsWith(name, StringComparison.Ordinal);
            attributes[key] = HideValues(query, system, operation);
            if (redis && Words(query.Length > MaxOut ? query[..MaxOut] : query).FirstOrDefault() is { } word && word != "?" && !Commands.IsRedis(word)) unknown.Add(word);
        }
        var safe = written ? HideValues(name, system, operation) : name;
        foreach (var word in unknown.Distinct(StringComparer.Ordinal))
        {
            foreach (var form in new[] { word, word.ToUpperInvariant(), word.ToLowerInvariant() })
            {
                safe = HideWord(safe, form);
                foreach (var key in operations) attributes[key] = HideWord((string)attributes[key]!, form);
            }
        }
        return safe;
    }

    private static List<string> Words(string text)
    {
        var output = new List<string>();
        for (var at = AfterSpaces(text, 0); at < text.Length;)
        {
            var end = at;
            while (end < text.Length && !IsSpace(text[end])) end++;
            output.Add(text[at..end]);
            at = AfterSpaces(text, end);
        }
        return output;
    }

    // The text with the word as ?, where it is a whole word.
    private static string HideWord(string text, string word)
    {
        var output = new StringBuilder();
        var done = 0;
        for (var i = text.IndexOf(word, StringComparison.Ordinal); i >= 0; i = text.IndexOf(word, i + word.Length, StringComparison.Ordinal))
        {
            var end = i + word.Length;
            if ((i > 0 && IsInValue(text[i - 1])) || (end < text.Length && IsInValue(text[end]))) continue;
            output.Append(text, done, i - done).Append('?');
            done = end;
        }
        return output.Append(text, done, text.Length - done).ToString();
    }

    /// <summary>The query without the values in it. <paramref name="operation"/> is what the span says it does, or an
    /// empty text.</summary>
    public static string HideValues(string query, string system, string operation = "") =>
        Bridge.AroundSecrets(query, text => WithoutValues(text, system, operation));

    private static string WithoutValues(string query, string system, string operation)
    {
        var name = system.ToLowerInvariant();
        if (StartsWithAny(name, LikeRedis)) return Command(query);
        var mongodb = name.StartsWith(Mongodb, StringComparison.Ordinal);
        var first = AfterSpaces(query, 0);
        var q = new QueryText(query, name) { _first = mongodb, _operation = operation };
        if (first < query.Length && query[first] is '{' or '[') return q.Rewrite(q.Document);
        if (mongodb) return MongodbText(query, first);
        return q.Rewrite(StartsWithAny(name, Documents) ? q.Document : q.Sql);
    }

    // MongoDB, as a text: find users {…}, users.find({…}).
    private static string MongodbText(string query, int first)
    {
        var end = first;
        while (end < query.Length && !IsSpace(query[end]) && query[end] is not ('{' or '[')) end++;
        if (end == first) return query;
        var word = query[first..end];
        if (word.IndexOf('(') is >= 0 and var call) word = word[..call];
        var known = Commands.IsMongodb(word[(word.LastIndexOf('.') + 1)..]);
        var q = new QueryText(known ? query : query[end..], Mongodb);
        return (known ? "" : "?") + q.Rewrite(q.Document);
    }

    private string Rewrite(Func<int, Piece> read)
    {
        var output = new StringBuilder();
        var done = 0;
        var at = 0;
        while (at < _text.Length && output.Length + at - done <= MaxOut)
        {
            var piece = read(at);
            var end = Math.Min(piece.End, _text.Length);
            if (piece.Instead is not null)
            {
                output.Append(_text, done, at - done).Append(piece.Instead);
                done = end;
            }
            at = end;
        }
        return output.Append(_text, done, at - done).ToString();
    }

    // ----- SQL -----

    private Piece Sql(int at)
    {
        var c = _text[at];
        var next = CharAt(at + 1);
        switch (c)
        {
            case '\'':
            case '"' when _texts:
                return new(TextEnd(at + 1, c, _backslash), "?");
            case '"' or '`':
                return Name(at, c);
            case '-' when next == '-' && (!_mysql || at + 2 >= _text.Length || IsSpace(_text[at + 2])):
                return new(LineEnd(at), _mysql ? "-- ?" : "--?");
            case '#' when _mysql:
                return new(LineEnd(at), "#?");
            // #tmp1 is a name in SQL Server, and #7 is not in any
            case '#' when char.IsAsciiDigit(next):
                return new(NumberEnd(at + 1), "#?");
            case '/' when next == '*':
                return Comment(at);
            case '$' or '?' when char.IsAsciiDigit(next):
            case ':' when char.IsAsciiDigit(next) && !IsInValue(CharAt(at - 1)):
                return new(DigitsEnd(at + 1));
            case '$' when TagEnd(at) is var tag && tag > at:
                return new(Past(_text[at..tag], tag), "?");
            // users.2fa: the name goes on
            case '.' when char.IsAsciiDigit(next) && (IsInValue(CharAt(at - 1)) || CharAt(at - 1) is '"' or '`' or ']'):
                return new(WordEnd(at + 1));
            case '.' when char.IsAsciiDigit(next):
            case >= '0' and <= '9':
                return new(NumberEnd(at), "?");
            default:
                return Word(at);
        }
    }

    // Between double quotes or backticks: a name, or a value, which SQLite takes there.
    private Piece Name(int at, char quote)
    {
        var close = _text.IndexOf(quote, at + 1);
        if (close < 0) return new(_text.Length, "?");
        return close == at + 1 || IsName(at + 1, close) ? new(close + 1) : new(close + 1, "?");
    }

    // A comment, which may have others inside it.
    private Piece Comment(int at)
    {
        var depth = 1;
        var i = at + 2;
        while (i < _text.Length && depth > 0)
        {
            var step = (_text[i], CharAt(i + 1)) switch { ('/', '*') => 1, ('*', '/') => -1, _ => 0 };
            depth += step;
            i += step == 0 ? 1 : 2;
        }
        return new(i, i >= at + 4 && CharAt(i - 2) == '*' && CharAt(i - 1) == '/' ? "/*?*/" : "/*?");
    }

    // A word, or the prefix of a text: E'…', N'…', U&'…' and Oracle's q'[…]'.
    private Piece Word(int at)
    {
        var end = WordEnd(at);
        if (end == at) return new(at + 1);
        if (end - at > 2) return new(end);
        var word = _text[at..end].ToLowerInvariant();
        if (word == "u" && CharAt(end) == '&' && CharAt(end + 1) == '\'') return new(TextEnd(end + 2, '\'', _backslash), "?");
        if (CharAt(end) != '\'') return new(end);
        return word switch
        {
            "q" or "nq" => new(Past(CharAt(end + 1) switch { '[' => "]", '(' => ")", '<' => ">", '{' => "}", var open => open.ToString() } + "'", end + 2), "?"),
            "e" => new(TextEnd(end + 1, '\'', Backslash.Escapes), "?"),
            "n" or "x" or "b" => new(TextEnd(end + 1, '\'', _backslash), "?"),
            _ => new(end),
        };
    }

    // like '%a%' escape '\': right after that word, the backslash is the whole value, and escapes no quote.
    private bool IsEscapeMark(int from, char quote) =>
        CharAt(from) == '\\' && CharAt(from + 1) == quote && CharAt(from + 2) != quote
        && AfterEscape().IsMatch(_text.AsSpan(Math.Max(0, from - 50), Math.Min(from, 50) - 1));

    // a space, or one written out, as in a text shown as code
    private const string Space = @"(?:[\t-\r \u0085\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff]|\\[nrtNRT])";

    [GeneratedRegex("(?:^|[^A-Za-z0-9_$])(?i:escape)" + Space + @"{0,20}\z", RegexOptions.CultureInvariant)]
    private static partial Regex AfterEscape();

    private bool IsTableInBackticks()
    {
        if (FirstTable().Match(_text) is not { Success: true } table) return false;
        if (CharAt(table.Index + table.Length) == '`') return true;
        // update or ignore `people`: the words between are not the name
        return Updated().Match(_text, table.Index) is { Success: true } updated && CharAt(table.Index + updated.Length) == '`';
    }

    [GeneratedRegex(@"\G(?i:update)" + Space + "{1,20}(?:(?:(?i:or)" + Space + "{1,20}(?i:abort|fail|ignore|replace|rollback)|(?i:low_priority|ignore|only))" + Space + @"{1,20}){0,2}\\?", RegexOptions.CultureInvariant)]
    private static partial Regex Updated();

    // up to the name of the first table
    [GeneratedRegex("(?<![A-Za-z0-9_])(?i:from|into|update|join|table)" + Space + @"{1,20}\\?", RegexOptions.CultureInvariant)]
    private static partial Regex FirstTable();

    // After the quote that closes the text that starts at `from`.
    private int TextEnd(int from, char quote, Backslash how)
    {
        if (IsEscapeMark(from, quote)) return from + 2;
        for (var i = from; i < _text.Length; i++)
        {
            var next = CharAt(i + 1);
            if (_text[i] == '\\' && how != Backslash.Plain)
            {
                // where this text ends depends on the database, and nobody said which one it is
                if (how == Backslash.Unknown && next == quote) return _text.Length;
                if (how == Backslash.Escapes || next == '\\') i++;
            }
            else if (_text[i] == quote)
            {
                if (next == quote) i++;
                else if (!IsInValue(next)) return i + 1;
            }
        }
        return _text.Length;
    }

    private int NumberEnd(int at)
    {
        var i = at + 1;
        while (IsWord(CharAt(i)) || CharAt(i) == '.') i++;
        var exponent = _text[i - 1] is 'e' or 'E' && !(_text[at] == '0' && CharAt(at + 1) is 'x' or 'X');
        return exponent && CharAt(i) is '+' or '-' && char.IsAsciiDigit(CharAt(i + 1)) ? DigitsEnd(i + 1) : i;
    }

    private int DigitsEnd(int from)
    {
        while (char.IsAsciiDigit(CharAt(from))) from++;
        return from;
    }

    // After the $$ or $tag$ at `at`, or `at` itself.
    private int TagEnd(int at)
    {
        var i = at + 1;
        if (!char.IsAsciiDigit(CharAt(i)))
        {
            while (IsInValue(CharAt(i))) i++;
        }
        return CharAt(i) == '$' ? i + 1 : at;
    }

    // ----- a document -----

    private Piece Document(int at)
    {
        var c = _text[at];
        if (c is '"' or '\'')
        {
            var close = at + 1;
            while (close < _text.Length && _text[close] != c) close += _text[close] == '\\' ? 2 : 1;
            var field = close > at + 1 && close < _text.Length && CharAt(AfterSpaces(_text, close + 1)) == ':' && IsName(at + 1, close);
            var command = _first && field;
            _first = false;
            if (!field) return new(close + 1, "\"?\"");
            return command ? OfCommand(at + 1, close) : new(close + 1);
        }
        if (char.IsAsciiDigit(c is '-' or '.' ? CharAt(at + 1) : c)) return new(NumberEnd(c == '-' ? at + 1 : at), "\"?\"");
        if (c is not ('{' or '[') && !IsSpace(c)) _first = false;
        return new(Math.Max(WordEnd(at), at + 1));
    }

    // The first field of a command, whose value may be the name of the collection.
    private Piece OfCommand(int from, int close)
    {
        var field = _text[from..close];
        if (_operation.Length > 0 && _operation != field) return new(close + 1);
        // a command that is not one is what somebody sent
        if (_operation.Length > 0 && !Commands.IsMongodb(field)) return new(close + 1, "\"?\"");
        var open = AfterSpaces(_text, AfterSpaces(_text, close + 1) + 1);
        if (CharAt(open) is not ('"' or '\'') || !Commands.OnCollection.Contains(field.ToLowerInvariant())) return new(close + 1);
        var end = _text.IndexOf(_text[open], open + 1);
        return new(end > open + 1 && IsName(open + 1, end) ? end + 1 : close + 1);
    }

    // ----- a command -----

    private static string Command(string text)
    {
        if (text.Length <= MaxOut && IsHidden(text)) return text;
        var q = new QueryText(text, "");
        var start = AfterSpaces(text, 0);
        var end = q.CommandEnd(start);
        if (end == start || (end < text.Length && !IsSpace(text[end]))) return "?";
        var name = text[start..end];
        if (!Commands.IsRedis(name)) return "?";
        var argument = AfterSpaces(text, end);
        if (argument == text.Length) return name;
        // the start of the key: a letter, then letters, _ and -, and a colon
        var key = argument;
        while (key < argument + LongestKey && (char.IsAsciiLetter(q.CharAt(key)) || (key > argument && q.CharAt(key) is '_' or '-'))) key++;
        var prefix = key > argument && q.CharAt(key) == ':' && !name.Equals("auth", StringComparison.OrdinalIgnoreCase);
        return name + " " + (prefix ? text[argument..(key + 1)] : "") + "?";
    }

    // Whether every line is only a known command and ? marks.
    private static bool IsHidden(string text)
    {
        var q = new QueryText(text, "");
        for (var line = 0; line <= text.Length;)
        {
            var i = q.CommandEnd(line);
            if (!Commands.IsRedis(text[line..i])) return false;
            while (q.CharAt(i) == ' ' && q.CharAt(i + 1) == '?') i += 2;
            if (i < text.Length && text[i] != '\n') return false;
            line = i + 1;
        }
        return true;
    }

    private int CommandEnd(int from)
    {
        if (!char.IsAsciiLetter(CharAt(from))) return from;
        var i = from + 1;
        while (i < from + LongestCommand && (IsWord(CharAt(i)) || CharAt(i) is '.' or '-')) i++;
        return i;
    }

    // ----- the text -----

    // The character at `at`, or \0 outside the text, which is none of those looked for.
    private char CharAt(int at) => at >= 0 && at < _text.Length ? _text[at] : '\0';

    private int LineEnd(int from) => _text.IndexOf('\n', from) is >= 0 and var at ? at : _text.Length;

    // After the first mark from `from` on, or the end of the text.
    private int Past(string mark, int from)
    {
        var at = from >= _text.Length ? -1 : _text.IndexOf(mark, from, StringComparison.Ordinal);
        return at < 0 ? _text.Length : at + mark.Length;
    }

    private int WordEnd(int from)
    {
        while (IsInValue(CharAt(from)) || CharAt(from) is '$' or '@' or '#') from++;
        return from;
    }

    private bool IsName(int from, int to) => to - from <= LongestName && !_text.AsSpan(from, to - from).ContainsAnyExcept(NameLetters);

    private static int AfterSpaces(string text, int from)
    {
        while (from < text.Length && IsSpace(text[from])) from++;
        return from;
    }

    private static bool StartsWithAny(string text, string[] starts) => starts.Any(start => text.StartsWith(start, StringComparison.Ordinal));

    // What a quote before it is part of the value: 'O'Brien', which nobody escaped.
    private static bool IsInValue(char c) => IsWord(c) || (c >= '\u0080' && !IsSpace(c));

    private static bool IsWord(char c) => char.IsAsciiLetterOrDigit(c) || c == '_';

    private static bool IsSpace(char c) => char.IsWhiteSpace(c) || c == '\ufeff';
}
