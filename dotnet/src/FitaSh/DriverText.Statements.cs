using System;
using System.Text.RegularExpressions;

namespace FitaSh;

/// <summary>The statement a library repeats in its error, or in a log beside it, with the values the app wrote in it
/// by hand: the statement stays, and its values do not (<c>statements</c>, in the contract). What is a value is in
/// <see cref="Values"/>.</summary>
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

    // `mysql`: the text is about that database, or MariaDB, where double quotes have a value.
    private static string HideStatements(string text, bool mysql, AfterSentence? sentences)
    {
        var output = text;
        foreach (var marks in Written)
        {
            if (output.Contains(marks[0], StringComparison.Ordinal)) output = HideWritten(output, marks, mysql, sentences);
        }
        if (output.Contains(Dash, StringComparison.Ordinal) || (output.Contains(": ", StringComparison.Ordinal) && Said().IsMatch(output))) output = HideBeforeError(output, mysql, sentences, toLast: false);
        return output.Contains('[') ? HideInBrackets(output, mysql, sentences) : output;
    }

    /// <summary>A text that is a statement, or a piece of one, whole, without its values.</summary>
    public static string Statement(string text, bool mysql = false)
    {
        var values = new Values(text, mysql);
        values.Hide(0, text.Length, _ => text.Length);
        return values.End();
    }

    // The statements after a mark, each one up to the first of its ends.
    private static string HideWritten(string text, string[] marks, bool mysql, AfterSentence? sentences)
    {
        var s = new Seeker(text);
        var values = new Values(text, mysql);
        var statements = new Statements(text);
        var isAfter = sentences?.Invoke(text);
        var start = marks[0];
        var at = 0;
        for (var i = IndexOf(text, start, 0); i >= 0; i = IndexOf(text, start, at))
        {
            if (isAfter?.Invoke(at, i) == true) break;
            at = i + start.Length;
            // after a colon, only when it is a statement, or what SQLite did not understand
            if (marks.Length == 1 && !statements.IsAt(at) && !EndsAt(text, i, "\": syntax error")) continue;
            var end = text.Length;
            foreach (var mark in marks.AsSpan(1)) end = Math.Min(end, s.Seek(mark, at));
            at = values.Hide(at, end, _ => text.Length);
        }
        return values.End();
    }

    // knex's insert into … values ('ana') - duplicate key …, anywhere in the text: the statement goes up to the last
    // dash before the stack. And the same with a colon in the place of the dash, when what comes after it is a
    // database's error. `toLast`: up to the later of the last of both.
    private static string HideBeforeError(string text, bool mysql, AfterSentence? sentences, bool toLast)
    {
        var values = new Values(text, mysql);
        var statements = new Statements(text);
        var isAfter = sentences?.Invoke(text);
        var near = NotUnderstood().Match(text);
        var said = Find(Said(), text, 0);
        var first = Find(FirstWord(), text, 0);
        for (var at = 0; at < text.Length;)
        {
            var end = Find(Frame(), text, at);
            var next = end + 1;
            var dash = text.AsSpan(at, end - at).LastIndexOf(Dash, StringComparison.Ordinal);
            if (dash >= 0) dash += at;
            var colon = -1;
            for (; said < end; said = Find(Said(), text, said + 1))
            {
                if (said >= at) colon = said;
            }
            var last = Math.Max(dash, colon);
            if (last < 0)
            {
                at = next;
                continue;
            }
            if (near.Success && near.Index < at) near = NotUnderstood().Match(text, at);
            // with the database's word that it is a statement, its first word is enough, or the wrong one
            var isNear = near.Success && near.Index <= last;
            var sure = isNear && At(text, near.Index, Dash);
            var start = isNear ? WrongWord(text, at, near.Index, near.Groups[1].Value, last) : last;
            if (first < at) first = Find(FirstWord(), text, at);
            for (; first < start; first = Find(FirstWord(), text, first + 1))
            {
                if (StartsWord(text, first) && (sure || statements.IsAt(first, last))) start = first;
            }
            var stop = toLast || colon <= start ? last : colon;
            if (start < stop && isAfter?.Invoke(at, start) == true) break;
            at = start >= stop ? next : Math.Max(next, values.Hide(start, stop, from => from <= stop ? stop : text.Length));
        }
        return values.End();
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
    private static string HideInBrackets(string text, bool mysql, AfterSentence? sentences)
    {
        var values = new Values(text, mysql);
        var statements = new Statements(text);
        var isAfter = sentences?.Invoke(text);
        var last = 0;
        int at;
        for (var open = text.IndexOf('['); open >= 0; open = IndexOf(text, "[", at))
        {
            at = open + 1;
            // Hibernate has the error there, and the statement in the next ones
            var opens = EndsAt(text, open, "SQL grammar ")
                || (EndsAt(text, open, "SQL ") && !EndsAt(text, open, "executing SQL "))
                || (EndsAt(text, open, "] ") && statements.IsAt(at));
            if (!opens) continue;
            if (isAfter?.Invoke(last, open) == true) break;
            at = last = values.Hide(at, text.Length, from => LastBracket(text, from), bracket: true);
        }
        return values.End();
    }

    private static bool EndsAt(string text, int end, string mark) => end >= mark.Length && At(text, end - mark.Length, mark);

    private static int Find(Regex pattern, string text, int from) =>
        from <= text.Length && pattern.Match(text, from) is { Success: true } m ? m.Index : text.Length;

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

    private static bool IsWordLetter(char c) => char.IsAsciiLetterOrDigit(c) || c == '_';

    private static bool IsInValue(char c) => IsWordLetter(c) || (c >= '\u0080' && !IsSpace(c));

    // ----- what a statement is -----

    // a space, or a line break: `v2.spaces` of contract/redact.json
    private const string Spaces = @"\t-\r \u0085\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff";
    // what is not ASCII and may be part of a word, or of a value when it comes after a quote: anything but the spaces
    private const string Wide = @"\u0080-\u0084\u0086-\u009f\u00a1-\u167f\u1681-\u1fff\u200b-\u2027\u202a-\u202e\u2030-\u205e\u2060-\u2fff\u3001-\ufefe\uff00-\uffff";
    // a space, or one written out, as in a text shown as code
    private const string Space = "(?:[" + Spaces + @"]|\\[nrtNRT])";
    private const string Gap = Space + "{1,20}";
    private const string Maybe = Space + "{0,20}";
    private const string WordEnd = "(?![A-Za-z0-9_])";
    // "public"."full name", users, `shop`.`users`, [users]
    private const string Table = "(?:\"[^\"\\n]{1,100}\"|`[^`\\n]{1,100}`|\\[[^\\]\\n]{1,100}\\]|[^" + Spaces + "\"`(\\[]){1,300}";
    private const string Alias = "(?:" + Gap + "(?:(?i:as)" + Gap + ")?(?:[A-Za-z0-9_]{1,60}|\"[^\"\\n]{1,60}\"|`[^`\\n]{1,60}`|\\[[^\\]\\n]{1,60}\\]))?";
    // the functions MySQL's "do" is called with
    private const string Do = "(?i:do)" + Gap + "(?i:cast|convert|sleep|get_lock|release_lock|json_[A-Za-z0-9_]{1,30})\\(";
    // what MySQL, SQLite and Postgres take between the first word and the table: update or ignore t, delete quick from t
    private const string UpdateWords = "(?i:update)" + Gap + "(?:(?:(?i:or)" + Gap + "(?i:abort|fail|ignore|replace|rollback)|(?i:low_priority|ignore|only))" + Gap + "){0,2}";
    private const string DeleteWords = "(?i:delete)(?:" + Gap + "(?i:low_priority|quick|ignore)){0,3}" + Gap + "(?i:from)" + Gap + "(?:(?i:only)" + Gap + ")?";
    private const string ReplaceWords = "(?i:replace)(?:" + Gap + "(?i:low_priority|delayed))?";
    private const string Column = "(?i:set)" + Gap + "[^" + Spaces + "=]{1,300}" + Maybe + "=";

    // the first word of a merge, and of the statements with more words than the plain ones
    [GeneratedRegex("(?<![A-Za-z0-9_])(?:(?i:merge)(?=" + Gap + "(?i:into)" + WordEnd + ")"
        + "|(?i:update)(?=" + Gap + "(?:(?i:or|low_priority|ignore|only)" + WordEnd + @"|[^\n]{1,300}?(?<![A-Za-z0-9_])(?i:join)" + WordEnd + "))"
        + "|(?i:delete)(?=" + Gap + "(?:(?i:low_priority|quick|ignore)|(?i:from)" + Gap + "(?i:only))" + WordEnd + ")"
        + "|(?i:replace)(?=" + Gap + "(?i:low_priority|delayed)" + WordEnd + ")"
        + "|(?i:insert)(?=" + Gap + "(?:[A-Za-z0-9_]{1,20}" + Gap + "){0,3}(?i:into)" + Gap + "[^" + Spaces + "]{1,300}" + Gap + "(?i:as)" + WordEnd + "))", RegexOptions.CultureInvariant)]
    private static partial Regex MoreWords();

    // how far from the start of an update its set is, at most: the table and three spaces of 20 pieces
    private const int ToSet = 300 + (3 * 40) + 6;

    [GeneratedRegex(@"\G" + Maybe + "(?:"
        + "(?:(?i:insert)(?:" + Gap + "[A-Za-z0-9_]{1,20}){0,3}|" + ReplaceWords + ")" + Gap + "(?i:into)" + Gap + Table + Maybe
        + @"(?:\(|(?i:as|values|select|with|default|set|overriding)" + WordEnd + ")"
        + "|(?i:merge)" + Gap + "(?i:into)" + Gap + Table + Alias + Gap + "(?i:using)" + WordEnd
        + "|" + DeleteWords + Table + Alias + Gap + "(?i:where|using|order|limit|returning)" + WordEnd
        + "|(?i:with)" + Gap + "(?:(?i:recursive)" + Gap + ")?" + Table + Maybe + @"(?:\([^()]{1,1000}\)" + Maybe + ")?(?i:as)" + Maybe
        + "(?:(?:(?i:not)" + Gap + ")?(?i:materialized)" + Maybe + @")?\("
        + "|" + Do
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

    [GeneratedRegex(Space + "(?i:from)" + Gap + @"[""`\[(\\A-Za-z_" + Wide + "]", RegexOptions.CultureInvariant)]
    private static partial Regex From();

    [GeneratedRegex("(?i:insert|replace|merge|update|delete|with|do|call|create|alter|select)(?=[" + Spaces + @"]|\\[nrtNRT])", RegexOptions.CultureInvariant)]
    private static partial Regex FirstWord();

    private static readonly string[] FirstWords = ["insert", "replace", "merge", "update", "delete", "with", "do", "call", "create", "alter", "select"];

    // Whether any of them is in the text, before a space or one written out. Every text is asked, and a pattern would cost more.
    private static bool HasFirstWord(string text)
    {
        for (var i = 2; i < text.Length; i++)
        {
            if (text[i] == '\\' ? i + 1 == text.Length || !"nrtNRT".Contains(text[i + 1]) : text[i] != ' ' && !IsSpace(text[i])) continue;
            foreach (var word in FirstWords)
            {
                if (i >= word.Length && text.AsSpan(i - word.Length, word.Length).Equals(word, StringComparison.OrdinalIgnoreCase)) return true;
            }
        }
        return false;
    }

    // the first line of the stack, or another one: what the driver said ends before it
    [GeneratedRegex(@"(?:\n|\\n)[" + Spaces + "]{1,20}at ", RegexOptions.CultureInvariant)]
    private static partial Regex Frame();

    // a database that did not understand the statement repeats it from the word that is wrong
    [GeneratedRegex(@"(?= - |: (?:Error [0-9]|ERROR|pq: |near ))[^\n'""]{1,250} near \\?['""]([A-Za-z_]{0,100})", RegexOptions.CultureInvariant)]
    private static partial Regex NotUnderstood();

    // what Go puts between the statement and the error: insert …: Error 1062 (23000): Duplicate entry …
    [GeneratedRegex(@": (?=Error [0-9]{4}(?: \([A-Za-z0-9_]{5}\))?: |ERROR: |ERROR [0-9]{4} |pq: |SQLSTATE\[|SQL logic error"
        + "|near \"|no such (?:table|column): |(?:UNIQUE|NOT NULL|CHECK|FOREIGN KEY) constraint failed)", RegexOptions.CultureInvariant)]
    private static partial Regex Said();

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
