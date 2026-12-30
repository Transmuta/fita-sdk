using System;
using System.Text.RegularExpressions;

namespace FitaSh;

/// <summary>The queries an ORM logs, without the values in them (<c>query_logs</c>, in the contract): the query stays, and
/// its parameters, written after it, go, with the values the app wrote by hand. What says that a text is one of them is
/// its shape: what the ORM writes before the query, or a whole statement at the beginning of the text or of a line.
/// <c>User Load balancer (2ms)</c> and <c>args=(1, 2)</c> are the app's own words.</summary>
internal static partial class DriverText
{
    // the edge of a word, which \b has for the letters of any language
    private const string WordStart = "(?<![A-Za-z0-9_])";

    [GeneratedRegex(@"\[[0-9;]{0,20}m", RegexOptions.CultureInvariant)]
    private static partial Regex HasColor();

    // the colours of a terminal, also written out: Rails, GORM and TypeORM put them in the middle of the query
    [GeneratedRegex(@"(?:\x1b|\\(?i:u001b|x1b|e)|\\033)\[[0-9;]{0,20}[mM]", RegexOptions.CultureInvariant)]
    private static partial Regex Color();

    // What comes before a query, and nothing else: Ecto's (QUERY OK source="users" db=0.5ms, and the query in the next
    // line), GORM's, Prisma's, TypeORM's debug, EF Core's and knex's debug.
    private const string Certain = @"QUERY (?:OK|ERROR)(?=[^\n]{0,300} db=[0-9])[^\n]{0,500}?(?:\n|\\n| (?=(?i:select|insert|update|delete|with)[" + Spaces + "]))"
        + @"|\[[0-9]{1,9}(?:\.[0-9]{1,9})?ms\] \[rows:-?[0-9]{0,18}\] "
        + "|prisma:query "
        + "|typeorm:query:(?:log|error|slow) "
        + "|CommandTimeout='[0-9]{1,9}'\\][" + Spaces + "]{0,4}"
        + @"|__knexQueryUid\\?[""']?: ?\\?[""'][A-Za-z0-9_-]{1,50}\\?[""'],[" + Spaces + @"]{0,20}\\?[""']?sql\\?[""']?: ?\\?[""'`]";

    // Sequelize, which writes the parameters after the query with nothing around them: …; "ana", 41
    private const string Sequelize = @"Execut(?:ing|ed) \((?:default|[0-9a-f-]{36})\): ";

    // SQLite did not understand the statement, which comes in the next line, or in GRDB's error between backticks
    private const string Sqlite = @""": syntax error(?:\n|\\n)|" + WordStart + "while executing `";

    // Django: (0.001) SELECT …; args=('ana',); alias=default
    private const string Django = @"\([0-9]{1,9}\.[0-9]{3}\) ";

    // What an app may write too, only before a statement: Rails (User Load (0.5ms)  SELECT …), TypeORM and Drizzle, SQLite
    // with the statement in the next line, and Hibernate.
    private const string MaybeQuery = @"\([0-9]{1,9}(?:\.[0-9]{1,9})?ms\)[" + Spaces + "]{1,4}"
        + "|" + WordStart + "[Qq]uery(?: failed| is slow)?: "
        + "|" + WordStart + @"no such (?:function|table|column|module): [^\n\\]{1,300}(?:\n|\\n)"
        + "|Hibernate: "
        + @"|\[Hibernate\] "
        + "|" + WordStart + @"Slow query took [0-9]{1,18} milliseconds \["
        + "|" + WordStart + @"SlowQuery: [0-9]{1,18} milliseconds\. SQL: '";
    // Npgsql's, beyond the contract
    private const string NpgsqlQuery = @"(?:Executing (?:internal |replication )?command|Command execution completed \(duration=[0-9]{1,18}ms\)): (?!"")";

    [GeneratedRegex("(" + Certain + ")|(" + Sequelize + ")|(" + Sqlite + ")|(" + Django + ")|" + MaybeQuery + "|(" + NpgsqlQuery + ")", RegexOptions.CultureInvariant)]
    private static partial Regex Lead();

    // any of the words a query starts with, for a log that is known to be of one
    [GeneratedRegex(@"\G[" + Spaces + "]*(?i:select|insert|replace|merge|update|delete|with|call|do|create|alter|drop|set|show|explain"
        + "|pragma|truncate|values|exec|execute|begin)" + WordEnd, RegexOptions.CultureInvariant)]
    private static partial Regex Verb();

    // where the query was called from, in the next line (↳ app/models/user.rb:12), and the stack
    [GeneratedRegex(@"(?:\n|\\n)(?:[" + Spaces + @"]{0,20}\u21b3|[" + Spaces + "]{1,20}at )", RegexOptions.CultureInvariant)]
    private static partial Regex Caller();

    // Sequelize's parameters, and Django's
    [GeneratedRegex(@"; (?=\\*""|[0-9{\[-]|(?:null|true|false)" + WordEnd + ")", RegexOptions.CultureInvariant)]
    private static partial Regex AfterQuery();

    [GeneratedRegex(@"; args=(?=[\[({])", RegexOptions.CultureInvariant)]
    private static partial Regex Args();

    // SQLAlchemy's, in a log of their own: [generated in 0.00012s] ('ana', 41)
    [GeneratedRegex(@"\[(?:generated in|cached since|insertmanyvalues|no key|caching disabled|raw sql|dialect [^" + Spaces
        + @"]{1,100} does not support caching)(?: [^\]\n]{1,200})?\] (?=[\[({])", RegexOptions.CultureInvariant)]
    private static partial Regex Engine();

    // the same with the logger's name to say it: an older SQLAlchemy's parameters, and the rows it read
    [GeneratedRegex(@"\G[" + Spaces + @"]*(?:Row )?(?=[\[({])", RegexOptions.CultureInvariant)]
    private static partial Regex Row();

    // only that, from the start to the end: [app] (0.001) SELECT … is not
    [GeneratedRegex(@"\G[" + Spaces + @"]*(?:Row )?[\[({][" + Spaces + @"]*(?:[""'0-9\[({<-]|[A-Za-z0-9_]+\(|None|True|False|nil|null|true|false)", RegexOptions.CultureInvariant)]
    private static partial Regex WholeRow();

    private const string Condition = "(?i:where)" + Gap + @"[^\n]{0,300}?(?:[=<>]|" + WordStart + "(?:(?i:in)" + Maybe + @"\(|(?i:i?like|between)" + WordEnd
        + "|(?i:is)" + Gap + "(?:(?i:not)" + Gap + ")?(?i:null)" + WordEnd + "))";

    // left join b on
    private const string Joined = "(?:(?i:left|right|full|inner|outer|cross|natural)" + Gap + "){0,3}(?i:join)" + Gap + Table + Alias + Gap + "(?i:on|using)" + WordEnd;

    // what follows the table of a select, in a statement and not in a sentence ("select a plan from the list")
    [GeneratedRegex(@"\G" + Gap + "(?i:from)" + Gap + Table + Alias + "(?:," + Maybe + @"\(" + Maybe + "(?i:values)" + Maybe + @"\(|" + Gap + "(?:" + Condition
        + "|" + Joined
        + "|(?i:order|group)" + Gap + "(?i:by)" + WordEnd
        + "|(?i:limit|offset)" + Gap + "[0-9$?:@]))", RegexOptions.CultureInvariant)]
    private static partial Regex AfterTable();

    // the other statements, when nothing else says that the text is one
    [GeneratedRegex(@"\G(?:(?:(?i:insert)(?:" + Gap + "[A-Za-z0-9_]{1,20}){0,3}|" + ReplaceWords + ")" + Gap + "(?i:into)" + Gap + Table + "(?:" + Gap + "(?i:as)" + Gap + @"[A-Za-z0-9_""]{1,60})?" + Maybe
        + @"(?:\([^()]{1,2000}\)" + Maybe + ")?(?i:values|select|default|overriding|set)" + WordEnd
        + "|" + UpdateWords + Table + Alias + "(?:" + Gap + Joined + @"[^\n]{1,300}?)?" + Gap + "(?i:set)" + Gap + "[^" + Spaces + "=]{1,300}" + Maybe + "="
        + "|" + DeleteWords + Table + Alias + Gap + "(?:" + Condition + "|(?i:using)" + WordEnd + ")"
        + "|(?i:merge)" + Gap + "(?i:into)" + Gap + Table + Alias + Gap + "(?i:using)(?:" + Maybe + @"\(" + Maybe + "(?i:select|values|with)" + WordEnd
        + "|" + Gap + Table + Alias + Gap + "(?i:on)" + WordEnd + @"[^\n]{1,300}?=)"
        + "|(?i:with)" + Gap + "(?:(?i:recursive)" + Gap + ")?" + Table + Maybe + @"(?:\([^()]{1,1000}\)" + Maybe + ")?(?i:as)" + Maybe
        + "(?:(?:(?i:not)" + Gap + ")?(?i:materialized)" + Maybe + @")?\(" + Maybe + "(?i:select|insert|update|delete|values)" + WordEnd
        + "|" + Do + ")", RegexOptions.CultureInvariant)]
    private static partial Regex Whole();

    [GeneratedRegex(Gap + "(?i:from)" + Gap, RegexOptions.CultureInvariant)]
    private static partial Regex AnyFrom();

    // the database's name, which ends the line in the newer ones, and may be written in a value of the older ones
    [GeneratedRegex(@"\G; alias=[^" + Spaces + @"'""()\[\]{},;]+[" + Spaces + @"]*(?=\n|\z)", RegexOptions.CultureInvariant)]
    private static partial Regex AliasEnd();

    // what may be before a whole statement: the beginning, a line, or what a logger writes (DEBUG: , [db] )
    [GeneratedRegex(@"(?:^|\n|\\n|[:\])>|]|\*/)[" + Spaces + @"]{0,4}\z", RegexOptions.CultureInvariant)]
    private static partial Regex Before();

    // the same, and what a program writes between two errors, or before one that is in a list, an object or brackets
    [GeneratedRegex(@"(?:^|\n|\\n|[:\])>|;,(\[""'`]|\*/|[" + Spaces + "]-|(?i:caused by))[" + Spaces + @"]{0,4}\z", RegexOptions.CultureInvariant)]
    private static partial Regex JoinedBy();

    // " - " and what a driver says, and not the rest of a subtraction (a - b and)
    [GeneratedRegex(@" - (?![A-Za-z0-9_.""$?:]+[" + Spaces + @"]*(?:\z|[,)=<>;+*/|-]|(?i:and|or|from|as|then|where|order|group|limit)" + WordEnd + "))(?=[A-Za-z])", RegexOptions.CultureInvariant)]
    private static partial Regex ByDash();

    // the words of a statement, and what an ORM writes around one
    [GeneratedRegex("(?i:select|insert|update|delete|replace|merge|with[" + Spaces + @"]|cast\(|call[" + Spaces + "]|do[" + Spaces + "]|create[" + Spaces + "]|alter[" + Spaces
        + @"]|\] [\[({]|\[rows:|execut|syntax error|args=|query|hibernate|[0-9]ms\)|\.[0-9]{3}\) )", RegexOptions.CultureInvariant)]
    private static partial Regex MayBe();

    // a library's error, whose statement ends where it says
    private static readonly string[] Repeated = ["[SQL: ", "### SQL: ", "Failed query: "];

    // Tells, of a text, whether a sentence of a driver starts from a place on and before another, where a statement would
    // start: it may be in the value the sentence repeats, which whoever fills in a form chooses, and so the sentence is
    // read first.
    private delegate Func<int, int, bool> AfterSentence(string text);

    // The log of a query without its values. `known.Query`: the logger's name says it is one. With `sentences`, it stops
    // at the first query that comes after one. `onlyLeads`: only the ones that something before them says are a log's.
    private static string HideQueryLog(string text, Known known, bool mysql, AfterSentence? sentences, bool onlyLeads = false)
    {
        // most texts are not one, and cost one look
        if (!known.Query && !MayBe().IsMatch(text)) return text;
        // the colours leave only once the text is known to be a query's
        var plain = text.Contains('[') && HasColor().IsMatch(text) ? Color().Replace(text, "") : text;
        var log = new QueryLog(plain, known, mysql, sentences);
        log.Read(onlyLeads);
        var output = log.End();
        return log.Found || (known.Query && !ReferenceEquals(output, plain)) ? output : text;
    }

    // The values of every whole statement of the text, and not only of the first one: errors come one inside another, and a
    // log may have many. `joined`: the text has something of a database's already. Only then does a " - " or a "; " start
    // another one, as in an app's own `job 7 - insert …` it does not.
    private static string HideEachStatement(string text, Known known, bool mysql, bool joined)
    {
        if (!MayBe().IsMatch(text)) return text;
        var log = new QueryLog(text, known with { Query = false }, mysql, null);
        log.ReadEach(joined ? JoinedBy() : Before());
        return log.End();
    }

    private static bool IsWholeRow(string text, int row)
    {
        var end = text.Length;
        while (end > 0 && IsSpace(text[end - 1])) end--;
        return WholeRow().Match(text) is { Success: true } start && start.Length < end && text[end - 1] == CloserOf(text[row]);
    }

    // What the text of a query's logger has between the brackets it starts with: [db] select …. It goes after everything
    // else, or a statement and a driver's sentence that come later in the text would lose what says what they are.
    private static string HideOpening(string text) => HideBrackets(text, false) ?? text;

    // Without what is in the brackets that open the text, when no lead comes before them, or null. `isWhole`: only when the
    // text is a row and nothing else, or the parameters alone: ('ana', 41).
    private static string? HideBrackets(string text, bool isWhole)
    {
        var shown = WithoutHidden(text);
        if (Row().Match(shown) is not { Success: true, Length: var row } || (isWhole && !IsWholeRow(shown, row))) return null;
        if (new QueryLog(text, new(false, true), false, null).FirstLead() < (isWhole ? row + 1 : text.Length)) return null;
        return string.Concat(text.AsSpan(0, row + 1), Redact.Redacted, text.AsSpan(LastCloser(shown, row, text.Length)));
    }

    // The same length, without the brackets of what is already hidden, which open and close nothing.
    private static string WithoutHidden(string text) => text.Replace(Redact.Redacted, new string('x', Redact.Redacted.Length), StringComparison.Ordinal);

    // What closes the group that opens at `open`: the last one before `to`, since a value has them too.
    private static int LastCloser(string text, int open, int to)
    {
        var at = to > open ? text.AsSpan(open + 1, to - open - 1).LastIndexOf(CloserOf(text[open])) : -1;
        return at < 0 ? to : open + 1 + at;
    }

    private static char CloserOf(char open) => open switch { '[' => ']', '(' => ')', _ => '}' };

    // Where the line of `from` ends.
    private static int LineEnd(string text, int from)
    {
        var end = IndexOf(text, "\n", from);
        return end < 0 ? text.Length : end;
    }

    // What comes after a query. `Error`: nothing before the query says that it is one, and what the driver says may be there.
    private enum After
    {
        Nothing,
        Values,
        Args,
        Error,
    }

    // Where a log of a query starts: at what the ORM writes before the query, or before its parameters (SQLAlchemy).
    // `Gorm`: GORM's own, which says that it is. `IsBeyond`: one of .NET's, which the contract does not have.
    private sealed record Start(int Index, int End, After After = After.Nothing, bool IsEngine = false, bool Gorm = false, bool IsBeyond = false);

    private sealed class QueryLog(string text, Known known, bool mysql, AfterSentence? sentences)
    {
        private readonly Values _values = new(text, mysql);
        private readonly Statements _statements = new(text);
        private readonly Seeker _seek = new(text);

        public bool Found { get; private set; }

        public string End() => _values.End();

        private readonly Func<int, int, bool>? _isAfter = sentences?.Invoke(text);
        // the next ones of the text, looked for only going forward
        private Start? _query = new(-1, 0);
        private Start? _engine = new(-1, 0);

        // Where the first one of the contract is, or the end of the text.
        public int FirstLead()
        {
            var lead = Next(0);
            while (lead is { IsBeyond: true }) lead = Next(lead.End);
            return lead?.Index ?? text.Length;
        }

        // The first lead from `at` on, or null. One with no query after it, where an app may write it, is not one.
        private Start? Next(int at)
        {
            if (_query?.Index < at) _query = NextQuery(at);
            if (_engine?.Index < at) _engine = at <= text.Length && Engine().Match(text, at) is { Success: true } engine ? new(engine.Index, engine.Index + engine.Length, IsEngine: true) : null;
            return _query is null || _engine?.Index < _query.Index ? _engine : _query;
        }

        private Start? NextQuery(int at)
        {
            while (at <= text.Length && Lead().Match(text, at) is { Success: true } lead)
            {
                at = lead.Index + lead.Length;
                if (!StartsQuery(lead, at)) continue;
                var after = lead.Groups[2].Success ? After.Values : lead.Groups[4].Success ? After.Args : After.Nothing;
                return new(lead.Index, at, after, Gorm: lead.Groups[1].Success && lead.Value.Contains("[rows:", StringComparison.Ordinal), IsBeyond: lead.Groups[5].Success);
            }
            return null;
        }

        private bool StartsQuery(Match lead, int end)
        {
            if (IsRepeated(end)) return false;
            if (lead.Groups[1].Success) return true;
            var start = PastComments(end);
            var django = lead.Groups[4].Success;
            return _statements.IsAt(start) || IsMisspelt(start) || (django && _seek.Seek("; alias=", start) < text.Length)
                || ((known.Query || lead.Groups[2].Success || lead.Groups[3].Success || (django && _seek.Seek("; args=", start) < text.Length)) && Verb().IsMatch(text, start));
        }

        // Each statement ends where the driver says something, at the start of a log, or at the quote it is between.
        public void ReadEach(Regex before)
        {
            for (var at = WholeStatement(0, before); at < text.Length;)
            {
                var quote = ClosingQuote(at);
                var end = at;
                int to;
                do
                {
                    to = Math.Min(Math.Min(quote, Next(end)?.Index ?? text.Length), Math.Min(_seek.Seek(Caller(), end), Math.Min(_seek.Seek(ByDash(), end), _seek.Seek(Said(), end))));
                    if (to < end) break;
                    end = _values.Hide(end, to, _ => text.Length, log: true, start: at, texts: known.Gorm);
                } while (end > to);
                at = WholeStatement(Math.Max(to, at + 1), before);
            }
        }

        // Where the quote right before `at` closes, before its backslashes, or the end of the text without one.
        private int ClosingQuote(int at)
        {
            if (at == 0 || text[at - 1] is not ('"' or '\'' or '`')) return text.Length;
            var mark = at - 1;
            while (mark > Math.Max(0, at - 12) && text[mark - 1] == '\\') mark--;
            var past = Redact.ClosingQuote(text, mark, at - 1);
            return past < 0 ? text.Length : past - (at - mark);
        }

        public void Read(bool onlyLeads)
        {
            // what comes first is what the text is: a lead further on may be in a value, which anybody writes
            var first = Next(0)?.Index ?? text.Length;
            var at = 0;
            var start = known.Query && !onlyLeads ? PastComments(0) : 0;
            if (onlyLeads) at = 0;
            else if (known.Query && first > 0 && (Verb().IsMatch(text, start) || IsMisspelt(start))) at = HideQuery(0, After.Nothing, known.Gorm, true);
            else if (WholeStatement(0, Before()) is var whole && whole < first && _isAfter?.Invoke(0, whole) != true) at = HideQuery(whole, After.Error, known.Gorm, true);
            while (Next(at) is { } lead)
            {
                if (_isAfter?.Invoke(at, lead.Index) == true) return;
                if (!lead.IsEngine)
                {
                    at = HideQuery(lead.End, lead.After, known.Gorm || lead.Gorm, false);
                    continue;
                }
                Found = true;
                at = LastCloser(text, lead.End, LineEnd(text, lead.End));
                _values.Cover(lead.End + 1, at);
            }
        }

        // `selct 'ana'`: a database repeats it, and the ORM logs it. Only where something else says that it is a query.
        private bool IsMisspelt(int at)
        {
            var from = at;
            while (at < text.Length && at < from + 20 && IsSpace(text[at])) at++;
            var piece = text.AsSpan(at, Math.Min(8, text.Length - at));
            var length = piece.IndexOfAnyExcept(WordLetters);
            if (length is < 5 or > 7 || !IsSpace(piece[length])) return false;
            var word = piece[..length];
            if (word.Contains('_')) return false;
            foreach (var other in NotMisspelt) if (word.Equals(other, StringComparison.OrdinalIgnoreCase)) return false;
            foreach (var verb in Misspelt)
            {
                if (IsNear(word, verb)) return !(length == 7 && word.StartsWith(verb, StringComparison.OrdinalIgnoreCase) && "sdrSDR".Contains(word[6]));
            }
            return false;
        }

        private static readonly string[] Misspelt = ["select", "insert", "update", "delete"];
        // one letter away from them too, and words of an app: elect, invert 5 images; as are selects, updated and deleter
        private static readonly string[] NotMisspelt = ["elect", "invert", "inset"];

        // Whether the word is the other with one letter missing, added or changed, or with two neighbours swapped.
        private static bool IsNear(ReadOnlySpan<char> word, ReadOnlySpan<char> other)
        {
            const StringComparison Any = StringComparison.OrdinalIgnoreCase;
            var more = word.Length - other.Length;
            if (more is < -1 or > 1 || word.Equals(other, Any)) return false;
            var i = 0;
            while (i < word.Length && i < other.Length && Same(word[i], other[i])) i++;
            if (more < 0) return word[i..].Equals(other[(i + 1)..], Any);
            if (more > 0) return word[(i + 1)..].Equals(other[i..], Any);
            return word[(i + 1)..].Equals(other[(i + 1)..], Any)
                || (i + 1 < word.Length && Same(word[i], other[i + 1]) && Same(word[i + 1], other[i]) && word[(i + 2)..].Equals(other[(i + 2)..], Any));
        }

        private static bool Same(char a, char b) => char.ToLowerInvariant(a) == char.ToLowerInvariant(b);

        // Hides the values of the query that starts at `from`, up to where it was called from, and the parameters after it,
        // and says where it ends. What looks like any of them inside a value is not one. `texts`: what is between double
        // quotes is a text. `isFirst`: it is before any lead, and ends at the next one.
        private int HideQuery(int from, After after, bool texts, bool isFirst)
        {
            Found = true;
            var at = from;
            while (true)
            {
                var opens = after switch
                {
                    After.Values => _seek.Seek(AfterQuery(), at),
                    After.Args => _seek.Seek(Args(), at),
                    _ => text.Length,
                };
                var to = Math.Min(opens, _seek.Seek(Caller(), at));
                if (after == After.Error) to = Math.Min(to, Math.Min(_seek.Seek(ByDash(), at), _seek.Seek(Said(), at)));
                if (isFirst && Next(at) is { Index: > 0 } next) to = Math.Min(to, next.Index);
                at = _values.Hide(at, to, _ => text.Length, log: true, start: from, texts: texts);
                if (at > to) continue;
                if (to == text.Length || to != opens) return to;
                if (after == After.Values)
                {
                    _values.Cover(opens + "; ".Length, text.Length);
                    return text.Length;
                }
                var open = opens + "; args=".Length;
                var end = LineEnd(text, open);
                var alias = open + text.AsSpan(open, end - open).LastIndexOf("; alias=", StringComparison.Ordinal);
                var isAlias = alias > open && AliasEnd().IsMatch(text, alias);
                _values.Cover(open + 1, LastCloser(text, open, isAlias ? alias : end));
                return end;
            }
        }

        // What comes after the comments at `at`: Rails and sqlcommenter write some before the statement.
        private int PastComments(int at)
        {
            while (true)
            {
                var open = at;
                while (open < text.Length && open < at + 20 && IsSpace(text[open])) open++;
                if (!At(text, open, "/*")) return at;
                var end = _seek.Seek("*/", open + 2);
                if (end == text.Length) return at;
                at = end + 2;
            }
        }

        private bool IsRepeated(int at) => Array.Exists(Repeated, mark => EndsAt(text, at, mark));

        // The start of a whole statement from `at` on, with nothing before it that says so, or the end of the text.
        private int WholeStatement(int at, Regex before)
        {
            for (var i = Find(FirstWord(), text, at); i < text.Length; i = Find(FirstWord(), text, i + 1))
            {
                if (IsRepeated(i) || !before.IsMatch(text.AsSpan(Math.Max(0, i - 14), Math.Min(i, 14)))) continue;
                if (Whole().IsMatch(text, i)) return i;
                if (text.AsSpan(i).StartsWith("select", StringComparison.OrdinalIgnoreCase) && AfterTable().IsMatch(text, _seek.Seek(AnyFrom(), i))) return i;
            }
            return text.Length;
        }

        // Whether the text starts with a statement, after any comments. `misspelt`: its first word may be.
        public bool IsStatement(bool misspelt) => PastComments(0) is var start && (_statements.IsAt(start) || (misspelt && IsMisspelt(start)));
    }

    // ----- the logger -----

    /// <summary>The loggers that only write queries, or where the queries go, by how their name starts.</summary>
    public static readonly string[] QueryLoggers =
    [
        "django.db.backends", "sqlalchemy.engine", "org.hibernate.SQL", "org.hibernate.SQL_SLOW", "org.hibernate.type", "org.hibernate.orm.jdbc",
        "Microsoft.EntityFrameworkCore.Database.Command", "ActiveRecord", "ecto", "gorm", "prisma", "typeorm", "sequelize", "knex", "drizzle", "doctrine",
    ];

    /// <summary>Whether this is the name of the logger of an ORM's queries.</summary>
    public static bool IsQueryLogger(string? name) => name is not null && Array.Exists(QueryLoggers, logger =>
        name.StartsWith(logger, StringComparison.OrdinalIgnoreCase) && (name.Length == logger.Length || name[logger.Length] is '.' or ':'));
}
