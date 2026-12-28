using System;
using System.Buffers;
using System.Text.RegularExpressions;

namespace FitaSh;

/// <summary>The statement a library repeats in its error, or in a log beside it, with the values the app wrote in it
/// by hand: the statement stays, and its values do not (<c>statements</c>, in the contract). A value is what is between
/// single quotes, between <c>$$</c> or <c>$tag$</c>, and a number; between double quotes there is the name of a column,
/// or the value of who mixed them up.</summary>
internal static partial class DriverText
{
    // What comes before a statement, and what may come after it.
    private static readonly string[][] Written =
    [
        ["[SQL: ", "]\n", "]\\n"], // SQLAlchemy
        ["Failed query: ", "\nparams: ", "\\nparams: "], // Drizzle
        ["### SQL: ", "\n###", "\\n###"], // MyBatis
        [":\n"], // Ruby's sqlite3
        [":\\n"],
    ];

    private const string Dash = " - ";

    private static readonly SearchValues<char> ValueStops = SearchValues.Create("'\\");

    private static string HideStatements(string text)
    {
        var output = text;
        foreach (var marks in Written)
        {
            if (output.Contains(marks[0], StringComparison.Ordinal)) output = HideWritten(output, marks);
        }
        if (output.Contains(Dash, StringComparison.Ordinal)) output = HideBeforeDash(output);
        return output.Contains('[') ? HideInBrackets(output) : output;
    }

    /// <summary>A text that is a statement, whole, without its values.</summary>
    public static string Statement(string text)
    {
        var output = new Copy(text);
        HideIn(text, output, 0, text.Length, _ => text.Length);
        return output.End();
    }

    // The statements after a mark, each one up to the first of its ends.
    private static string HideWritten(string text, string[] marks)
    {
        var s = new Seeker(text);
        var output = new Copy(text);
        var statements = new Statements(text);
        var start = marks[0];
        int at;
        for (var i = IndexOf(text, start, 0); i >= 0; i = IndexOf(text, start, at))
        {
            at = i + start.Length;
            // after a colon, only when it is a statement, or what SQLite did not understand
            if (marks.Length == 1 && !statements.IsAt(at) && !EndsAt(text, i, "\": syntax error")) continue;
            var end = text.Length;
            foreach (var mark in marks.AsSpan(1)) end = Math.Min(end, s.Seek(mark, at));
            at = HideIn(text, output, at, end, _ => text.Length);
        }
        return output.End();
    }

    // knex's insert into … values ('ana') - duplicate key …, anywhere in the text: the statement goes up to the last
    // dash before the stack.
    private static string HideBeforeDash(string text)
    {
        var output = new Copy(text);
        var statements = new Statements(text);
        var near = NotUnderstood().Match(text);
        var first = Find(FirstWord(), text, 0);
        for (var at = 0; at < text.Length;)
        {
            var end = Find(Frame(), text, at);
            var next = end + 1;
            var dash = text.AsSpan(at, end - at).LastIndexOf(Dash, StringComparison.Ordinal);
            if (dash < 0)
            {
                at = next;
                continue;
            }
            dash += at;
            if (near.Success && near.Index < at) near = NotUnderstood().Match(text, at);
            // with the database's word that it is a statement, its first word is enough, or the wrong one
            var sure = near.Success && near.Index <= dash;
            var start = sure ? WrongWord(text, at, near.Index, near.Groups[1].Value, dash) : dash;
            if (first < at) first = Find(FirstWord(), text, at);
            for (; first < start; first = Find(FirstWord(), text, first + 1))
            {
                if (StartsWord(text, first) && (sure || statements.IsAt(first, dash))) start = first;
            }
            at = start == dash ? next : Math.Max(next, HideIn(text, output, start, dash, from => from <= dash ? dash : text.Length));
        }
        return output.End();
    }

    // Where the word the database did not understand is, the first time and whole, or `none`.
    private static int WrongWord(string text, int from, int to, string wrong, int none)
    {
        if (wrong.Length == 0) return none;
        for (var i = IndexOf(text, wrong, from); i >= 0 && i + wrong.Length <= to; i = IndexOf(text, wrong, i + 1))
        {
            if (StartsWord(text, i) && (i + wrong.Length == to || !IsInValue(text[i + wrong.Length]))) return i;
        }
        return none;
    }

    // Whether there is no other word right before `at`. A \n written out ends with a letter.
    private static bool StartsWord(string text, int at) =>
        at == 0 || !IsInValue(text[at - 1]) || (at > 1 && text[at - 2] == '\\' && text[at - 1] is 'n' or 'r' or 't');

    // Spring's and jOOQ's SQL […] and bad SQL grammar […], and Hibernate's [ERROR: …] [select …].
    private static string HideInBrackets(string text)
    {
        var output = new Copy(text);
        var statements = new Statements(text);
        int at;
        for (var open = text.IndexOf('['); open >= 0; open = IndexOf(text, "[", at))
        {
            at = open + 1;
            // Hibernate has the error there, and the statement in the next ones
            var opens = EndsAt(text, open, "SQL grammar ")
                || (EndsAt(text, open, "SQL ") && !EndsAt(text, open, "executing SQL "))
                || (EndsAt(text, open, "] ") && statements.IsAt(at));
            if (opens) at = HideIn(text, output, at, text.Length, from => LastBracket(text, from), true);
        }
        return output.End();
    }

    private static bool EndsAt(string text, int end, string mark) => end >= mark.Length && At(text, end - mark.Length, mark);

    // The first of the characters from `from` on, or the end of the text.
    private static int Next(string text, SearchValues<char> any, int from)
    {
        var at = from >= text.Length ? -1 : text.AsSpan(from).IndexOfAny(any);
        return at < 0 ? text.Length : from + at;
    }

    private static int Find(Regex pattern, string text, int from) =>
        from <= text.Length && pattern.Match(text, from) is { Success: true } m ? m.Index : text.Length;

    // ----- the values -----

    // Hides the values up to `to`, or to the bracket that closes, and says where it stopped. `unclosed`: where a value that
    // never closes ends.
    private static int HideIn(string text, Copy output, int from, int to, Func<int, int> unclosed, bool bracket = false)
    {
        var depth = 1;
        var at = from;
        while (at <= text.Length && Piece().Match(text, at) is { Success: true } piece && piece.Index < to)
        {
            var open = piece.Index;
            at = open + piece.Length;
            switch (text[open])
            {
                case '[':
                    depth++;
                    break;
                case ']':
                    if (--depth == 0 && bracket) return at;
                    break;
                case '\'' or '"':
                    at = HideQuoted(text, output, open, unclosed);
                    break;
                case '$' when at - open > 1 && text[at - 1] == '$':
                    var close = IndexOf(text, piece.Value, at);
                    at = close < 0 ? unclosed(at) : close + piece.Length;
                    output.Hide(open, at);
                    break;
                default:
                    // of a[1:3], the 3 is a number, and :3 is a placeholder
                    var slice = text[open] == ':' && open > from && IsInValue(text[open - 1]);
                    var number = slice || text[open] == '#' ? open + 1 : open;
                    if (!slice && !IsNumber(text, number)) break;
                    at = NumberEnd(text, number);
                    output.Hide(number, at);
                    break;
            }
        }
        return Math.Max(to, output.Done);
    }

    // Hides the value of the quote at `open`, and says what comes after it.
    private static int HideQuoted(string text, Copy output, int open, Func<int, int> unclosed)
    {
        var from = open + 1;
        var single = text[open] == '\'';
        var end = single ? SingleEnd(text, from) : DoubleEnd(text, from);
        if (end == text.Length)
        {
            // the quote that ends a text shown as code, with nothing after it
            if (OnlySigns(text, from)) return end;
            end = unclosed(from);
        }
        var name = !single && end - from <= ShortPiece && IsName(text.AsSpan(from, end - from));
        if (end > from && !name) output.Hide(from, end);
        if (At(text, end, "\\\"")) end++;
        return end < text.Length && text[end] == text[open] ? end + 1 : end;
    }

    // '' and \' are part of the value, and so is a quote before a letter ('O'Brien', which nobody escaped).
    private static int SingleEnd(string text, int from)
    {
        for (var at = Next(text, ValueStops, from); at < text.Length; at = Next(text, ValueStops, at))
        {
            if (text[at] == '\\' || At(text, at, "''")) at += 2;
            else if (at + 1 < text.Length && IsInValue(text[at + 1])) at++;
            else return at;
        }
        return text.Length;
    }

    // In a text shown as code, both quotes have a backslash before.
    private static int DoubleEnd(string text, int from)
    {
        var end = IndexOf(text, from > 1 && text[from - 2] == '\\' ? "\\\"" : "\"", from);
        return end < 0 ? text.Length : end;
    }

    // For a quote that never closes: the statement goes up to the last bracket, and what the database said stays.
    private static int LastBracket(string text, int from)
    {
        // in a text that was cut, the bracket may be the value's
        if (text.EndsWith('…')) return text.Length;
        var at = text.LastIndexOf("]; ", StringComparison.Ordinal);
        if (at < from) at = text.LastIndexOf(']');
        var hidden = At(text, from, Redact.Redacted) && at == from + Redact.Redacted.Length - 1;
        return at < from || hidden ? text.Length : at;
    }

    private static bool OnlySigns(string text, int from)
    {
        foreach (var c in text.AsSpan(from))
        {
            if (IsInValue(c)) return false;
        }
        return true;
    }

    // Whether there is a digit at `at`, or a dot and a digit.
    private static bool IsNumber(string text, int at)
    {
        if (at < text.Length && text[at] == '.') at++;
        return at < text.Length && char.IsAsciiDigit(text[at]);
    }

    // The end of the number at `at`: 1.5, 0xFF, 1e-5.
    private static int NumberEnd(string text, int at)
    {
        var end = at + 1;
        while (end < text.Length && (IsWordLetter(text[end]) || text[end] == '.')) end++;
        var exponent = text[end - 1] is 'e' or 'E' && !(At(text, at, "0x") || At(text, at, "0X"));
        if (!exponent || end + 1 >= text.Length || text[end] is not ('+' or '-') || !char.IsAsciiDigit(text[end + 1])) return end;
        end++;
        while (end < text.Length && char.IsAsciiDigit(text[end])) end++;
        return end;
    }

    private static bool IsWordLetter(char c) => char.IsAsciiLetterOrDigit(c) || c == '_';

    private static bool IsInValue(char c) => IsWordLetter(c) || c >= '\u0080';

    // ----- what a statement is -----

    // what JavaScript, where the rule comes from, has as a space
    private const string Spaces = @"\t-\r \u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff";
    // a space, or one written out, as in a text shown as code
    private const string Space = "(?:[" + Spaces + @"]|\\[nrtNRT])";
    private const string Gap = Space + "{1,20}";
    private const string Maybe = Space + "{0,20}";
    private const string WordEnd = "(?![A-Za-z0-9_])";
    // "public"."full name", users, `shop`.`users`, [users]
    private const string Table = "(?:\"[^\"\\n]{1,100}\"|`[^`\\n]{1,100}`|\\[[^\\]\\n]{1,100}\\]|[^" + Spaces + "\"`(\\[]){1,300}";
    private const string Alias = "(?:" + Gap + "(?:(?i:as)" + Gap + ")?[A-Za-z0-9_]{1,60})?";
    private const string Column = "(?i:set)" + Gap + "[^" + Spaces + "=]{1,300}" + Maybe + "=";

    // how far from the start of an update its set is, at most: the table and three spaces of 20 pieces
    private const int ToSet = 300 + (3 * 40) + 6;

    [GeneratedRegex(@"\G" + Maybe + "(?:"
        + "(?:(?i:insert)(?:" + Gap + "[A-Za-z0-9_]{1,20}){0,3}|(?i:replace))" + Gap + "(?i:into)" + Gap + Table + Maybe
        + @"(?:\(|(?i:as|values|select|with|default|set|overriding)" + WordEnd + ")"
        + "|(?i:merge)" + Gap + "(?i:into)" + Gap + Table + Alias + Gap + "(?i:using)" + WordEnd
        + "|(?i:delete)" + Gap + "(?i:from)" + Gap + Table + Alias + Gap + "(?i:where|using|order|limit|returning)" + WordEnd
        + "|(?i:with)" + Gap + "(?:(?i:recursive)" + Gap + ")?" + Table + Maybe + @"(?:\([^()]{1,1000}\)" + Maybe + ")?(?i:as)" + Maybe
        + "(?:(?:(?i:not)" + Gap + ")?(?i:materialized)" + Maybe + @")?\("
        + "|(?i:call)" + Gap + @"[A-Za-z0-9_.]{1,300}\("
        + "|(?i:create|alter)" + Gap + "(?i:user|role)" + Gap + @"[^\n]{1,300}?(?i:password|identified)" + WordEnd
        + "|((?i:select))(?=" + Space + "))", RegexOptions.CultureInvariant)]
    private static partial Regex StatementStart();

    [GeneratedRegex(@"\G" + Maybe + "(?i:update)" + Gap + @"[^\n]{1,300}?" + Gap + Column, RegexOptions.CultureInvariant)]
    private static partial Regex Update();

    [GeneratedRegex(Space + Column, RegexOptions.CultureInvariant)]
    private static partial Regex Set();

    // what a select starts with when it reads from no table: a literal, a function or an operation
    [GeneratedRegex(@"\G" + Gap + @"(?:\\?['""$]"
        + @"|\(" + Maybe + "(?:['\"0-9(]|(?i:select)" + WordEnd + ")"
        + "|[0-9][A-Za-z0-9_.]{0,300}(?:" + Maybe + "(?:[,)]|::)|" + Gap + "(?:(?i:as)" + WordEnd + "|[-+*/%]" + Gap + "['\"0-9]))"
        + "|[A-Za-z0-9_.]{1,300}(?:" + Maybe + "(?:[,(=<>|]|!=|::)|" + Gap + "[+*/%~]" + Gap + "))", RegexOptions.CultureInvariant)]
    private static partial Regex Selected();

    [GeneratedRegex(Space + "(?i:from)" + Gap + @"[""`\[(\\A-Za-z_\u0080-\uffff]", RegexOptions.CultureInvariant)]
    private static partial Regex From();

    [GeneratedRegex("(?i:insert|replace|merge|update|delete|with|call|create|alter|select)(?=[" + Spaces + @"]|\\[nrtNRT])", RegexOptions.CultureInvariant)]
    private static partial Regex FirstWord();

    // the first line of the stack, or another one: what the driver said ends before it
    [GeneratedRegex(@"(?:\n|\\n)[" + Spaces + "]{1,20}at ", RegexOptions.CultureInvariant)]
    private static partial Regex Frame();

    // a database that did not understand the statement repeats it from the word that is wrong
    [GeneratedRegex(@"(?= - )[^\n'""]{2,250} near \\?['""]([A-Za-z_]{0,100})", RegexOptions.CultureInvariant)]
    private static partial Regex NotUnderstood();

    // what opens a value, a placeholder, a number, and the words, whose digits stay
    [GeneratedRegex(@"['""\[\]]|\\[nrt]|\$(?:[A-Za-z_\u0080-\uffff][A-Za-z0-9_\u0080-\uffff]*)?\$|[$?:][0-9]+|#?\.?[0-9]"
        + @"|[A-Za-z_$@#\u0080-\uffff][A-Za-z0-9_$@#\u0080-\uffff]*(?:\.[0-9][A-Za-z0-9_]*)?", RegexOptions.CultureInvariant)]
    private static partial Regex Piece();

    // Where a statement starts in a text. The first word is not enough: "select a plan" and "update the app" are not one.
    // Every repetition has a limit, and what is far is looked for only once.
    private sealed class Statements(string text)
    {
        private int _table = -1;
        private int _set = -1;

        // The table of a select comes before `end`.
        public bool IsAt(int at, int end = int.MaxValue)
        {
            var found = StatementStart().Match(text, at);
            if (!found.Success) return IsUpdate(at);
            if (!found.Groups[1].Success) return true;
            var after = at + found.Length;
            if (Selected().IsMatch(text, after)) return true;
            if (_table < after) _table = Find(From(), text, after);
            return _table < Math.Min(end, text.Length);
        }

        // Without a set and its column near it, there is nothing to read.
        private bool IsUpdate(int at)
        {
            if (_set < at) _set = Find(Set(), text, at);
            return _set < text.Length && _set <= at + ToSet && Update().IsMatch(text, at);
        }
    }
}
