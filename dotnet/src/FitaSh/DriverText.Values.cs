using System;
using System.Buffers;
using System.Collections.Generic;
using System.Text.RegularExpressions;

namespace FitaSh;

/// <summary>The values the app wrote by hand in the statements of a text, which go.</summary>
internal static partial class DriverText
{
    private static readonly SearchValues<char> SingleStops = SearchValues.Create("'\\");
    private static readonly SearchValues<char> DoubleStops = SearchValues.Create("\"\\");

    // what opens a value, a placeholder, a number, and the words, whose digits stay
    [GeneratedRegex(@"['""\[\]{]|\\[nrt]|\$(?:[A-Za-z_" + Wide + "][A-Za-z0-9_" + Wide + @"]*)?\$|[$?:][0-9]+|#?\.?[0-9]"
        + "|[A-Za-z_$@#" + Wide + "][A-Za-z0-9_$@#" + Wide + @"]*(?:\.[0-9][A-Za-z0-9_]*)?", RegexOptions.CultureInvariant)]
    private static partial Regex Piece();

    // the list or the object with the parameters: ["ana", 7]. A name of SQL Server is between brackets too, and starts
    // with a letter
    [GeneratedRegex(@"\G(?:\[[" + Spaces + @"]{0,20}(?:\\?[""'`]|[0-9\[{(<~%#-]|(?i:nil|null|none|true|false)" + WordEnd + ")|{[" + Spaces + @"]{0,20}\\?[""'])", RegexOptions.CultureInvariant)]
    private static partial Regex Parameters();

    // what may be before a list whose values have no quotes: … = ? args: [ana, 41]
    [GeneratedRegex("[^A-Za-z0-9_](?i:args|bindArgs|arguments|params|parameters|bindings)[" + Spaces + "]{0,2}(?::|=>?)?[" + Spaces + @"]{0,2}\z", RegexOptions.CultureInvariant)]
    private static partial Regex Label();

    private const int LabelSize = 24;

    // the mark of a parameter: ?, $1, %s, %(name)s, :name, @name
    [GeneratedRegex(@"\?|\$[0-9]|%[sS]|%\([A-Za-z0-9_]|[" + Spaces + "(=,]:[A-Za-z]|@[A-Za-z0-9_]", RegexOptions.CultureInvariant)]
    private static partial Regex Placeholder();

    // what comes before the name of a table
    [GeneratedRegex(WordStart + "(?i:from|into|update|join|table)" + Gap, RegexOptions.CultureInvariant)]
    private static partial Regex BeforeTable();

    [GeneratedRegex(@"\G" + UpdateWords, RegexOptions.CultureInvariant)]
    private static partial Regex Updated();

    [GeneratedRegex("(?:^|[^A-Za-z0-9_$])(?i:escape)" + Maybe + @"\z", RegexOptions.CultureInvariant)]
    private static partial Regex AfterEscape();

    // how long a query took: 0.5ms, 12µs
    [GeneratedRegex(@"\G[0-9]+(?:\.[0-9]+)?(?:ms|[u\u00b5\u03bcn]?s)(?![A-Za-z0-9_" + Wide + "])", RegexOptions.CultureInvariant)]
    private static partial Regex Took();

    // A value is what is between single quotes, between $$ or $tag$, and a number. Between double quotes there is the name
    // of a column, or the value of who mixed them up; in MySQL there is always a value, and so there is where the name of
    // the table is between backticks.
    private sealed class Values(string text, bool mysql)
    {
        private readonly List<(int From, int To)> _hidden = [];
        private readonly Seeker _seek = new(text);
        // whether what is between double quotes is a text, in the statement being read
        private bool _texts;

        // The text without the values. What one rule hid, another may cover again, and it never comes back.
        public string End()
        {
            if (_hidden.Count == 0) return text;
            _hidden.Sort(static (a, b) => a.From.CompareTo(b.From));
            var output = new Copy(text);
            var (start, end) = _hidden[0];
            foreach (var (from, to) in _hidden)
            {
                if (from >= end && end > start)
                {
                    output.Hide(start, end);
                    start = from;
                }
                end = Math.Max(end, to);
            }
            output.Hide(start, end);
            return output.End();
        }

        public void Cover(int from, int to)
        {
            if (to > from) _hidden.Add((from, to));
        }

        // What is between double quotes is a text when the name of the statement's first table is between backticks, and in
        // an ORM that writes its values so, unless that name is between them.
        private void ReadQuotes(int start, int to, bool orm)
        {
            _texts = mysql;
            if (mysql) return;
            var table = _seek.Seek(BeforeTable(), start);
            var quote = table < to ? QuoteOfTable(text, table) : '\0';
            _texts = quote == '`' || (orm && quote != '"');
        }

        // Hides the values up to `to`, or to the bracket that closes, and says where it stopped: a value may go past it.
        // `unclosed`: where a value that never closes ends. `log`: the log of a query, with its parameters written after
        // it, and how long it took. `start`: where the statement starts, when `from` is further on. `texts`: the ORM writes
        // its values between double quotes.
        public int Hide(int from, int to, Func<int, int> unclosed, bool bracket = false, bool log = false, int start = -1, bool texts = false)
        {
            if (start < 0) start = from;
            ReadQuotes(start, to, texts);
            var depth = 1;
            var at = from;
            while (at <= text.Length && Piece().Match(text, at) is { Success: true } piece && piece.Index < to)
            {
                var open = piece.Index;
                at = open + piece.Length;
                switch (text[open])
                {
                    case '[' or '{' when log && ((open > 0 && IsSpace(text[open - 1]) && DriverText.Parameters().IsMatch(text, open)) || (text[open] == '[' && IsLabelled(open, start))):
                        at = HideParameters(at);
                        break;
                    case '{':
                        break;
                    case '[':
                        depth++;
                        break;
                    case ']':
                        if (--depth == 0 && bracket) return at;
                        break;
                    case '\'' or '"':
                        at = HideQuoted(open, unclosed);
                        break;
                    case '$' when at - open > 1 && text[at - 1] == '$':
                        var close = IndexOf(text, piece.Value, at);
                        at = close < 0 ? unclosed(at) : close + piece.Length;
                        Cover(open, at);
                        break;
                    default:
                        // of a[1:3], the 3 is a number, and :3 is a placeholder
                        var slice = text[open] == ':' && open > from && IsInValue(text[open - 1]);
                        var number = slice || text[open] == '#' ? open + 1 : open;
                        if (!slice && !IsNumber(number)) break;
                        if (log && !slice && Took().Match(text, number) is { Success: true } took)
                        {
                            at = number + took.Length;
                            break;
                        }
                        at = NumberEnd(number);
                        Cover(number, at);
                        break;
                }
            }
            return Math.Max(to, at);
        }

        // Whether the name of the parameters is right before `open`, in a query with the mark of one.
        private bool IsLabelled(int open, int start)
        {
            var from = Math.Max(start, open - LabelSize);
            return Label().IsMatch(text.AsSpan(from, open - from)) && _seek.Seek(Placeholder(), start) < open;
        }

        // Hides the parameters that open right before `from`, up to what closes the last of them in the line, or in the
        // text for a list written in more than one. Past the end of the statement too: what looks like one may be in a
        // parameter.
        private int HideParameters(int from)
        {
            var close = text[from - 1] == '[' ? ']' : '}';
            var line = from < text.Length && !IsSpace(text[from]) ? LineEnd(text, from) : text.Length;
            var at = text.AsSpan(from, line - from).LastIndexOf(close);
            var end = at < 0 ? line : from + at;
            Cover(from, end);
            return Math.Min(end + 1, text.Length);
        }

        // Hides the value of the quote at `open`, and says what comes after it.
        private int HideQuoted(int open, Func<int, int> unclosed)
        {
            var from = open + 1;
            var isText = text[open] == '\'' || _texts;
            // in a text shown as code, both quotes have a backslash before
            var escaped = text[open] == '"' && open > 0 && text[open - 1] == '\\';
            var end = !escaped ? isText ? ValueEnd(from, text[open]) : IndexOf(text, "\"", from) : isText ? EscapedEnd(open) : BeforeBars(IndexOf(text, "\\\"", from), from);
            if (end < 0) end = text.Length;
            if (end == text.Length)
            {
                // the quote that ends a text shown as code, with nothing after it
                if (OnlySigns(from)) return end;
                end = unclosed(from);
            }
            if (isText || end - from > ShortPiece || !IsName(text.AsSpan(from, Math.Max(0, end - from)))) Cover(from, end);
            while (escaped && At(text, end, "\\")) end++;
            return end < text.Length && text[end] == text[open] ? end + 1 : end;
        }

        // In a JSON, a quote of the value has more backslashes than the one that ends it.
        private int EscapedEnd(int open)
        {
            var mark = open;
            while (mark > 0 && text[mark - 1] == '\\') mark--;
            var past = Redact.ClosingQuote(text, mark, open);
            return past < 0 ? past : past - (open + 1 - mark);
        }

        private int BeforeBars(int end, int from)
        {
            while (end > from && text[end - 1] == '\\') end--;
            return end;
        }

        // `like '%a%' escape '\'`: right after that word, the backslash is the whole value, and escapes no quote.
        private bool IsEscapeMark(int from, char quote) =>
            from + 1 < text.Length && text[from] == '\\' && text[from + 1] == quote && (from + 2 == text.Length || text[from + 2] != quote)
            && AfterEscape().IsMatch(text.AsSpan(Math.Max(0, from - 50), Math.Min(from, 50) - 1));

        // '' and \' are part of the value, and so is a quote before a letter ('O'Brien', which nobody escaped).
        private int ValueEnd(int from, char quote)
        {
            if (IsEscapeMark(from, quote)) return from + 1;
            var stops = quote == '\'' ? SingleStops : DoubleStops;
            for (var at = Next(from); at < text.Length; at = Next(at))
            {
                var next = at + 1 < text.Length ? text[at + 1] : '\0';
                if (text[at] == '\\' || next == quote) at += 2;
                else if (IsInValue(next)) at++;
                else return at;
            }
            return text.Length;

            int Next(int start)
            {
                var found = start >= text.Length ? -1 : text.AsSpan(start).IndexOfAny(stops);
                return found < 0 ? text.Length : start + found;
            }
        }

        private bool OnlySigns(int from)
        {
            foreach (var c in text.AsSpan(from))
            {
                if (IsInValue(c)) return false;
            }
            return true;
        }

        // Whether there is a digit at `at`, or a dot and a digit.
        private bool IsNumber(int at)
        {
            if (at < text.Length && text[at] == '.') at++;
            return at < text.Length && char.IsAsciiDigit(text[at]);
        }

        // The end of the number at `at`: 1.5, 0xFF, 1e-5.
        private int NumberEnd(int at)
        {
            var end = at + 1;
            while (end < text.Length && (IsWordLetter(text[end]) || text[end] == '.')) end++;
            var exponent = text[end - 1] is 'e' or 'E' && !(At(text, at, "0x") || At(text, at, "0X"));
            if (!exponent || end + 1 >= text.Length || text[end] is not ('+' or '-') || !char.IsAsciiDigit(text[end + 1])) return end;
            end++;
            while (end < text.Length && char.IsAsciiDigit(text[end])) end++;
            return end;
        }
    }

    // The character after what comes before a table's name at `at`, or the one after a backslash there.
    private static char QuoteOfTable(string text, int at)
    {
        // update or ignore `people`: the words between are not the name
        if (Updated().Match(text, at) is { Success: true } updated && QuoteAt(text, at + updated.Length) == '`') return '`';
        return QuoteAt(text, at + BeforeTable().Match(text, at).Length);
    }

    // The character at `end`, or the one after a backslash there.
    private static char QuoteAt(string text, int end)
    {
        if (end < text.Length && text[end] == '\\') end++;
        return end < text.Length ? text[end] : '\0';
    }
}
