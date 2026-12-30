using System;
using System.Collections.Generic;
using System.Linq;
using Xunit;

namespace FitaSh.Tests;

/// <summary>What a database driver writes in a text never leaves the app
/// (<c>contract/driver_text.json</c>).</summary>
public class DriverTextContract
{
    private const string File = "driver_text.json";

    // no option lets it through
    internal static readonly Policy Open = new(new RedactOptions { Patterns = false, Allow = { "password", "pwd" } });

    public static TheoryData<int> Passwords => ContractFiles.Cases(File, "passwords");
    public static TheoryData<int> Rows => ContractFiles.Cases(File, "rows");

    [Theory]
    [MemberData(nameof(Passwords))]
    public void passwords(int i) => Same(ContractFiles.Case(File, "passwords", i));

    [Theory]
    [MemberData(nameof(Rows))]
    public void rows(int i) => Same(ContractFiles.Case(File, "rows", i));

    public static TheoryData<int> Statements => ContractFiles.Cases(File, "statements");

    [Theory]
    [MemberData(nameof(Statements))]
    public void statements(int i) => Same(ContractFiles.Case(File, "statements", i));

    public static TheoryData<int> QueryLogs => ContractFiles.Cases(File, "query_logs");

    [Theory]
    [MemberData(nameof(QueryLogs))]
    public void query_logs(int i) => Same(ContractFiles.Case(File, "query_logs", i));

    [Fact]
    public void the_loggers_of_the_queries()
    {
        Assert.SkipWhen(ContractFiles.Dir is null, "without the contract/ folder");
        Assert.Equal(ContractFiles.Read(File)["query_loggers"], DriverText.QueryLoggers);
        Assert.All(DriverText.QueryLoggers, name =>
        {
            Assert.All([name, name + ".x", name + ":x", name.ToUpperInvariant()], logger => Assert.True(DriverText.IsQueryLogger(logger)));
            Assert.All([name + "x", "x." + name, null], logger => Assert.False(DriverText.IsQueryLogger(logger)));
        });
    }

    public static TheoryData<int> WholeItems => ContractFiles.Cases(File, "items");

    // a whole item, whose fields say more than the text
    [Theory]
    [MemberData(nameof(WholeItems))]
    public void items(int i)
    {
        var c = ContractFiles.Case(File, "items", i);
        ContractFiles.Same(c["expected"], Redact.CleanItem((string)c["type"]!, c["input"], new Policy(null)));
    }

    public static TheoryData<int> Steps => ContractFiles.Cases(File, "steps");

    // a log as a step of the trail: hidden before it is joined in one line and cut
    [Theory]
    [MemberData(nameof(Steps))]
    public void steps(int i)
    {
        var c = ContractFiles.Case(File, "steps", i);
        var trail = new Trail();
        trail.Log("info", (string)c["input"]!, c.GetValueOrDefault("logger") as string, Open);
        Assert.Equal(c["expected"], ((IReadOnlyDictionary<string, object?>)trail.Values(Open)[0]!)["message"]);
    }

    // knowing the logger never hides less: no word stays only because of it
    [Fact]
    public void the_logger_never_hides_less()
    {
        Assert.SkipWhen(ContractFiles.Dir is null, "without the contract/ folder");
        foreach (var list in new[] { "passwords", "rows", "statements", "query_logs", "steps" })
        {
            Assert.All(List(list), c =>
            {
                var text = (string)c["input"]!;
                NothingMore(Redact.Text(text, Open), Redact.Text(text, Open, new(false, true)));
            });
        }
        Assert.All(List("items"), c =>
        {
            var item = ((IReadOnlyDictionary<string, object?>)c["input"]!).Where(field => field.Key != "logger").ToDictionary();
            var without = Json.Write(Redact.CleanItem("log", item, Open));
            Assert.All(DriverText.QueryLoggers, logger => NothingMore(without + logger, Json.Write(Redact.CleanItem("log", new Dictionary<string, object?>(item) { ["logger"] = logger }, Open)).Replace("\"logger\":", "", StringComparison.Ordinal)));
        });
    }

    private static IEnumerable<IReadOnlyDictionary<string, object?>> List(string name) =>
        ((IReadOnlyList<object?>)ContractFiles.Read(File)[name]!).Cast<IReadOnlyDictionary<string, object?>>();

    private static void NothingMore(string without, string with)
    {
        var more = Words(with);
        foreach (var word in Words(without)) more.Remove(word);
        more.RemoveAll(word => word is "" or "redacted");
        Assert.True(more.Count == 0, string.Join(", ", more) + "\n" + with + "\n" + without);
    }

    private static List<string> Words(string text) => [.. System.Text.RegularExpressions.Regex.Split(text, @"[^\p{L}\p{N}@.]+")];

    // a statement takes its numbers out, and never one of the middle of a token, which would let the rest go
    [Theory]
    [InlineData("Bearer 8S-4932-joRpTiLi", "Bearer [redacted]")]
    [InlineData("eyJhbGciOi-7-J9.eyJzdWIi-4932-OiJ1.c2ln-41-bmF0", "[redacted]")]
    public void tokens_in_a_statement(string token, string left)
    {
        void NoToken(string text)
        {
            foreach (var piece in new[] { "8S", "joRp", "eyJ", "OiJ1", "c2ln", "bmF0" }) Assert.DoesNotContain(piece, text);
        }
        foreach (var text in new[]
        {
            $"select * from t where a = {token} and b = 1", $"updaet {token} set a = 1", $"Failing row contains (7, {token}).",
            $"insert into t values ({token}, 7) - duplicate entry", $"Executing DbCommand [Parameters=[], CommandType='Text', CommandTimeout='30']\nselect {token}, 7",
        })
        {
            foreach (var query in new[] { false, true })
            {
                NoToken(Redact.Text(text, Open, new(false, query)));
            }
            var trail = new Trail();
            trail.Log("info", text, "sequelize", Open);
            NoToken((string)((IReadOnlyDictionary<string, object?>)trail.Values(Open)[0]!)["message"]!);
            NoToken(Errors.Message(new InvalidOperationException(text)));
        }
        var item = (IReadOnlyDictionary<string, object?>)Redact.CleanItem("log", new Dictionary<string, object?> { ["message"] = "x", ["logger"] = "sequelize", ["query"] = "select 1", ["where"] = $"a = {token} and b = 1" }, Open)!;
        Assert.Equal($"a = {left} and b = [redacted]", item["where"]);
        var fields = new Dictionary<string, object?> { ["queryExpression"] = $"Where(a => a == {token} && b == 1)" };
        DriverText.CleanFields(fields, "Microsoft.EntityFrameworkCore.Query", Open);
        NoToken((string)fields["queryExpression"]!);
    }

    // the same for what a secret name has, and the names the app added are known too
    [Theory]
    [InlineData("token=%s")]
    [InlineData("token = %s")]
    [InlineData("api_key: %s")]
    [InlineData("{token:%s, b:1}")]
    [InlineData("{'token': '%s'}")]
    [InlineData("password=\"%s\"")]
    [InlineData("voucher = %s")]
    [InlineData("[token] => %s")]
    [InlineData("x = syntax error at or near \"{\"token\":[\"joRp','8S-4932']}\"")]
    public void secrets_by_name_in_a_statement(string field)
    {
        var policy = new Policy(new RedactOptions { Fields = { "voucher" } });
        var text = "updaet t set a = 7 where b in (3) and " + field.Replace("%s", "8S-4932-joRpTiLi", StringComparison.Ordinal);
        foreach (var query in new[] { false, true }) Assert.DoesNotContain("joRp", Redact.Text(text, policy, new(false, query)));
        var trail = new Trail();
        trail.Log("info", text, "sequelize", policy);
        Assert.DoesNotContain("joRp", (string)((IReadOnlyDictionary<string, object?>)trail.Values(policy)[0]!)["message"]!);
        var fields = new Dictionary<string, object?> { ["plan"] = text };
        DriverText.CleanFields(fields, "Microsoft.EntityFrameworkCore.Query", policy);
        Assert.DoesNotContain("joRp", Redact.Text((string)fields["plan"]!, policy));
    }

    // what ends the value may be far from the piece that goes
    [Fact]
    public void a_long_step()
    {
        var trail = new Trail();
        trail.Log("info", "Failing row contains (" + string.Concat(Enumerable.Repeat("ana, ", 500)) + "7).", null, Open);
        Assert.Equal("Failing row contains ([redacted]).", ((IReadOnlyDictionary<string, object?>)trail.Values(Open)[0]!)["message"]);
    }

    private static void Same(IReadOnlyDictionary<string, object?> c)
    {
        Assert.Equal(c["expected"], Redact.Text((string)c["input"]!, Open, Known(c)));
        Assert.Equal(c["expected"], Redact.Text((string)c["expected"]!, Open, Known(c)));
    }

    internal static DriverText.Known Known(IReadOnlyDictionary<string, object?> c) => new(false, DriverText.IsQueryLogger(c.GetValueOrDefault("logger") as string));
}

/// <summary>The time the search takes, on a text built to hang it.</summary>
[Collection("timing")]
public class DriverTextCost
{
    public static TheoryData<int> Costs => ContractFiles.Cases("driver_text.json", "cost");

    [Theory]
    [MemberData(nameof(Costs))]
    public void cost(int i)
    {
        var c = ContractFiles.Case("driver_text.json", "cost", i);
        var known = DriverTextContract.Known(c);
        Assert.Equal(Growth.Join(c["expected"]), Redact.Text(Growth.Join(c["input"]), DriverTextContract.Open, known));
        new Growth(ContractFiles.Read("driver_text.json")).Check(c["input"], text => Redact.Text(text, DriverTextContract.Open, known));
    }

    [Theory]
    [InlineData("a://b:c@")]
    [InlineData("a://b:c@d@")]
    [InlineData("invalid input syntax for ")]
    [InlineData("invalid input syntax for : \\\\\"")]
    [InlineData(" at or near \"")]
    [InlineData("Failing row contains ()x")]
    [InlineData("dup key: {")]
    [InlineData("[parameters: ")]
    [InlineData("\nLINE 1: x")]
    [InlineData("\n   ")]
    [InlineData("23505: x\n\nDETAIL: x\n  X: ")]
    [InlineData("\n  Exception data:\n    Detail: x")]
    [InlineData("Truncated value: '")]
    [InlineData("Truncated value: ''")]
    [InlineData("Duplicate entry '")]
    [InlineData("near \"a")]
    [InlineData(" at or near \"a")]
    [InlineData("column \"")]
    [InlineData(")=(")]
    [InlineData("\\nLINE 1: x")]
    [InlineData("[SQL: ''")]
    [InlineData("SQL ['")]
    [InlineData("SQL [")]
    [InlineData("SQL ['a'b")]
    [InlineData("] [select '")]
    [InlineData("SQL ['a']; ")]
    [InlineData("SQL [\"@")]
    [InlineData("SQL [\\\"@")]
    [InlineData("Failed query: '")]
    [InlineData(":\nselect '")]
    [InlineData(" (SQL: ")]
    [InlineData(" started at position ")]
    [InlineData("a://b:c d")]
    [InlineData("update a set b = c ")]
    [InlineData("[update a set b ")]
    [InlineData("[insert into a ")]
    [InlineData("] [with a ")]
    [InlineData("] [delete from a ")]
    [InlineData("] [create user a ")]
    [InlineData("] [merge into a ")]
    [InlineData("] [update a set b ")]
    [InlineData("select 'a - ")]
    [InlineData(" - near 'select ")]
    [InlineData("$a$ select 'a' - ")]
    [InlineData("\n at select a, - ")]
    [InlineData("` invocation{")]
    [InlineData("Failed to parse ")]
    [InlineData("Failed query: $a")]
    [InlineData("password=';")]
    [InlineData("host=;pwd=")]
    [InlineData("pwd=x;")]
    [InlineData("Token \"")]
    [InlineData("Expected JSON value, but found \"")]
    [InlineData("error processing query: Tree: ")]
    [InlineData("failingDocumentId: {")]
    [InlineData("consideredValue: \"")]
    [InlineData("bindings: [")]
    [InlineData("bindings: []__knexQueryUid")]
    [InlineData("binding parameter - [")]
    [InlineData("[Parameters=[")]
    [InlineData("near \"'")]
    [InlineData("select 'a': pq: ")]
    [InlineData(": ERROR: near 'select ")]
    [InlineData("do cast(")]
    [InlineData("Query: ")]
    [InlineData("Hibernate: select ")]
    [InlineData("(0.001) select a; args=(")]
    [InlineData("(0.001) select a; alias=")]
    [InlineData("Executing (default): select 'a'; ")]
    [InlineData("Execut")]
    [InlineData("(1ms) ")]
    [InlineData("(1ms) select ")]
    [InlineData("(1ms) /* ")]
    [InlineData("QUERY OK db=1 ")]
    [InlineData("[1ms] [rows:1] [")]
    [InlineData("[1ms] [rows:1] a {'")]
    [InlineData("[generated in 1s] (")]
    [InlineData("\nselect a from b ")]
    [InlineData("\nselect a from b where ")]
    [InlineData("\nupdate a set ")]
    [InlineData("\nwith a as (")]
    [InlineData("select a from b where c = 1 - ")]
    [InlineData("__knexQueryUid: 'a', ")]
    [InlineData("[1ms] [rows:1] [ \"")]
    [InlineData("\u001b[1m query ")]
    [InlineData("{\"sql\": \"select ")]
    [InlineData("{\"sql\":\"")]
    [InlineData("{\"sql\":\"select a\",\"binds\":[")]
    [InlineData("unable to encode ")]
    [InlineData("unable to encode a into text format for ")]
    [InlineData("'a' does not appear to be an IPv4 or IPv6 ")]
    [InlineData("b'")]
    [InlineData("SlowQuery: 1 milliseconds. SQL: 'select ")]
    [InlineData("while executing `")]
    [InlineData("no such table: a\n")]
    [InlineData("\": syntax error\n")]
    [InlineData("select a from `b` where c = \"")]
    [InlineData("[a] ")]
    [InlineData("select ?1 args: [")]
    [InlineData("; update a set b = 'c'")]
    [InlineData("'insert into a (b) values (1)' ")]
    [InlineData("\"insert into a (b) values ('c') ")]
    [InlineData("\\\"select a from b where c = 1\\\", ")]
    [InlineData(" - merge into a using b on c = d ")]
    [InlineData("caused by: insert into a as b values ('c")]
    public void each_beginning_over_and_over(string piece)
    {
        var growth = new Growth(ContractFiles.Read("driver_text.json"));
        foreach (var known in new DriverText.Known[] { default, new(true, true), new(false, true, true) }) growth.Check(piece, text => Redact.Text(text, DriverTextContract.Open, known));
    }

    // what measures the cost sees a rule that is quadratic
    [Fact]
    public void the_measure_of_the_cost()
    {
        var growth = new Growth(ContractFiles.Read("driver_text.json"));
        growth.Check("ab", text => Assert.Equal(-1, text.IndexOf("no end", StringComparison.Ordinal)));
        // one character at a time: a search of the runtime's reads so many at once that a short text hides the growth
        Assert.Throws<Xunit.Sdk.TrueException>(() => growth.Check(new object?[] { new object?[] { "ab", 2000 } }, text =>
        {
            var found = 0;
            for (var i = 0; i < text.Length; i += 2)
            {
                for (var j = i; j < text.Length; j++) if (text[j] == 'n') found++;
            }
            Assert.Equal(0, found);
        }));
    }
}

/// <summary>What the drivers of .NET write besides the contract, and the paths a text takes.</summary>
public class DriverTextTests : ClientBase
{
    private const string Duplicate = "23505: duplicate key value violates unique constraint \"users_email_key\"";
    private const string Detail = "Key (email)=(ana@example.com) already exists.";

    private static string Clean(string text) => Redact.Text(text, DriverTextContract.Open);

    [Theory]
    [InlineData("\n\nDETAIL: " + Detail + "\nand more of ana", "")]
    [InlineData("\r\n\r\nDETAIL: " + Detail + "\r\n   at Npgsql.X()", "\n   at Npgsql.X()")]
    [InlineData("\n\nPOSITION: 7\nDETAIL: ana", "\n\nPOSITION: 7")]
    [InlineData("\n\nDETAIL: ana\n  Exception data:\n    Severity: ERROR\n    Detail: ana\n    Where: ana\n b\n    TableName: users", "\n  Exception data:\n    Severity: ERROR\n    TableName: users")]
    [InlineData("\n\nDETAIL: ana\n ---> System.Exception: x", "\n ---> System.Exception: x")]
    public void the_lines_of_npgsql_leave_whole(string added, string kept) => Assert.Equal(Duplicate + kept, Clean(Duplicate + added));

    [Theory]
    [InlineData("report\nDETAIL: 3 orders\n\nTotal: 3")]
    [InlineData("report of ERROR: x\n\nDETAIL: 3 orders")]
    [InlineData("report\n    Detail: 3 orders")]
    [InlineData("x\nLINE : y")]
    [InlineData("x\nLINE 1234567890: y")]
    [InlineData("the value 'x' is fine")]
    [InlineData("update 'x' - done")]
    [InlineData("insert 'x' - done")]
    [InlineData("delete 'x' - done")]
    [InlineData("selected 'x' - done")]
    public void the_apps_own_text_stays(string text) => Assert.Equal(text, Clean(text));

    [Theory]
    [InlineData("Conversion failed when converting the nvarchar value 'ana' to data type int.", "Conversion failed when converting the nvarchar value '[redacted]' to data type int.")]
    [InlineData("truncated in table 'shop.dbo.users', column 'name'. Truncated value: 'Ana'.", "truncated in table 'shop.dbo.users', column 'name'. Truncated value: '[redacted]'.")]
    [InlineData("22008: date/time field value out of range: \"2026-99-99\"", "22008: date/time field value out of range: \"[redacted]\"")]
    [InlineData("22007: invalid value \"ana\" for \"YYYY\"", "22007: invalid value \"[redacted]\" for \"YYYY\"")]
    [InlineData("Update users set name = 'D\\'Ana' where id = '7' - oops", "Update users set name = '[redacted]' where id = '[redacted]' - oops")]
    [InlineData(" delete  from users where name = 'ana' - oops 'x'", " delete  from users where name = '[redacted]' - oops 'x'")]
    [InlineData("x\nDETAIL:  ana\nABCDEFGHIJKLM: ana\n   at Shop.Pay()", "x\nDETAIL:  [redacted]\n   at Shop.Pay()")]
    [InlineData("x\nDETAIL:  ana\nHINT:  y", "x\nDETAIL:  [redacted]\nHINT:  y")]
    public void the_values_of_the_row_leave(string text, string expected) => Assert.Equal(expected, Clean(text));

    // what the cases of the contract do not say about where a value starts and ends
    [Theory]
    [InlineData("invalid value \\\"ana\\\" for \\\"YYYY\\\"", "invalid value \\\"[redacted]\\\" for \\\"YYYY\\\"")]
    [InlineData("value \\\"99\\\" is out of range for type integer", "value \\\"[redacted]\\\" is out of range for type integer")]
    [InlineData("near \\\"'ana'\\\": syntax error", "near \\\"[redacted]\\\": syntax error")]
    [InlineData("(error at or near \"'ana'\") in \"x\"", "(error at or near \"[redacted]\") in \"x\"")]
    [InlineData("the 'x' of [SQL: select 'ana']\nand 'y'", "the 'x' of [SQL: select '[redacted]']\nand 'y'")]
    [InlineData("the 'x' of [SQL: select 'ana']\\nand 'y'", "the 'x' of [SQL: select '[redacted]']\\nand 'y'")]
    [InlineData("open http://shop:x \"y z\" or write to ana@example.com", "open http://shop:x \"y z\" or write to ana@example.com")]
    [InlineData("malformed record literal: \"(ana\"", "malformed record literal: \"[redacted]\"")]
    [InlineData("unrecognized token: \"'ana maria\"", "unrecognized token: \"[redacted]\"")]
    [InlineData("E('Failed query\\nparams: ana')", "E('Failed query\\nparams: [redacted]")]
    public void the_ends_of_the_values(string text, string expected) => Assert.Equal(expected, Clean(text));

    [Theory]
    [InlineData("Failed query: select 'ana', 'x'\\nparams: 7", "Failed query: select '[redacted]', '[redacted]'\\nparams: [redacted]")]
    [InlineData("### SQL: select 'ana'\\n### Cause: can't", "### SQL: select '[redacted]'\\n### Cause: can't")]
    [InlineData("[SQL: select 'a']\n'b' [SQL: select 'c']\n'd'", "[SQL: select '[redacted]']\n'b' [SQL: select '[redacted]']\n'd'")]
    [InlineData("SQL [select 'ana", "SQL [select '[redacted]")]
    [InlineData("SQL [select 'ana]; x…", "SQL [select '[redacted]")]
    [InlineData("SQL [select \"O'Brien\", 'ana']; oops", "SQL [select \"[redacted]\", '[redacted]']; oops")]
    [InlineData("SQL [select \"ana@example.com]; oops", "SQL [select \"[redacted]]; oops")]
    [InlineData("SQL [select 'ana é' where n = 'O'Éric'] x", "SQL [select '[redacted]' where n = '[redacted]'] x")]
    [InlineData("Bad value for type int : ana\\n\\tat x", "Bad value for type int : [redacted]\\n\\tat x")]
    [InlineData("Unterminated string literal started at position 7 in SQL select ana", "Unterminated string literal started at position 7 in SQL [redacted]")]
    [InlineData("x (SQL: select ana", "x (SQL: [redacted]")]
    public void the_values_of_a_statement(string text, string expected) => Assert.Equal(expected, Clean(text));

    [Fact]
    public void how_far_a_value_is_looked_for()
    {
        static string Times(string piece, int times) => string.Concat(Enumerable.Repeat(piece, times));
        Assert.Equal("Key (" + Times("a, ", 200) + "b)=([redacted])", Clean("Key (" + Times("a, ", 200) + "b)=(ana)"));
        Assert.Equal("error at or near \"[redacted]\"", Clean("error at or near \"" + Times("a", 301) + "\""));
        Assert.Equal("http://shop:[redacted]@db", Clean("http://shop:" + Times("a ", 50) + "@db"));
        string[] kept = ["error at or near \"" + Times("a", 300) + "\"", "invalid input syntax for " + Times("a", 299) + ": \"b\"", "http://shop:" + Times("a ", 50) + "b@db"];
        Assert.All(kept, text => Assert.Equal(text, Clean(text)));
        // which the rule of the names hides too
        Assert.Equal("unrecognized token: \"[redacted]\"", DriverText.Clean("unrecognized token: \"'ana\""));
    }

    [Theory]
    [InlineData("Host=db.example;Username=shop;Password=test;Database=shop", "Host=db.example;Username=shop;Password=[redacted];Database=shop")]
    [InlineData("Server=db.example;User Id=shop;Pwd=test&1 #2;Encrypt=true", "Server=db.example;User Id=shop;Pwd=[redacted];Encrypt=true")]
    [InlineData("password = test one; Data Source = db.example", "password = [redacted]; Data Source = db.example")]
    [InlineData("Server=db.example;Password='te;st''1';Encrypt=true", "Server=db.example;Password=[redacted];Encrypt=true")]
    [InlineData("{\"Db\":\"Server=db.example;Pwd=test\\\"}", "{\"Db\":\"Server=db.example;Pwd=[redacted]\\\"}")]
    [InlineData("Server=db.example;Pwd='test", "Server=db.example;Pwd=[redacted]")]
    [InlineData("could not open \"Server=db.example;Pwd=test\"", "could not open \"Server=db.example;Pwd=[redacted]\"")]
    [InlineData("Server=db.example;Pwd=", "Server=db.example;Pwd=")]
    [InlineData("a; pwd=/srv/shop", "a; pwd=/srv/shop")]
    public void the_password_of_a_connection_string(string text, string expected)
    {
        Assert.Equal(expected, Clean(text));
        Assert.Equal(expected, Clean(expected));
    }

    // as Entity Framework writes them with EnableSensitiveDataLogging, and cut in the middle
    [Theory]
    [InlineData("Executing DbCommand [Parameters=[@p0='a], CommandType='b' (Size = 9), @p1='7'], CommandType='Text', CommandTimeout='30']\nselect 1", "Executing DbCommand [Parameters=[[redacted]], CommandType='Text', CommandTimeout='30']\nselect [redacted]")]
    [InlineData("Executing DbCommand [Parameters=[@p0='ana@exam", "Executing DbCommand [Parameters=[[redacted]")]
    [InlineData("Executing DbCommand [Parameters=[@p0='ana]] b", "Executing DbCommand [Parameters=[[redacted]")]
    [InlineData("Compiling query expression: \n'DbSet<Person>()\n    .Where(p => p.Email == \"ana's\" && p.Age == 41)'", "Compiling query expression: \n'DbSet<Person>()\n    .Where(p => p.Email == \"[redacted]\" && p.Age == [redacted])'")]
    [InlineData("The LINQ expression 'DbSet<Person>().Where(p => p.Email == \"ana\")' could not be translated. Rewrite it", "The LINQ expression 'DbSet<Person>().Where(p => p.Email == \"[redacted]\")' could not be translated. Rewrite it")]
    [InlineData("The unchanged property 'Person.Email' was detected as changed from 'ana' to 'O'Bia' and will be marked as modified for entity with key '{Id: 1}'.", "The unchanged property 'Person.Email' was detected as changed from '[redacted]' and will be marked as modified for entity with key '{[redacted]}'.")]
    [InlineData("Executing command: select 1 where a = $1\n  Parameters: [ana] b, 7]", "Executing command: select 1 where a = $1\n  Parameters: [[redacted]]")]
    [InlineData("Command execution completed (duration=5ms): \"update t set a = $1\"\n  Parameters: [\"ana\",1", "Command execution completed (duration=5ms): \"update t set a = $1\"\n  Parameters: [[redacted]")]
    [InlineData("Executing command: select a from b\n  Parameters: []", "Executing command: select a from b\n  Parameters: []")]
    [InlineData("Executing batch: [\"(update t set a = $1 where b = 'x', [ana, 7])\",\"(select 1, [bia])\"]", "Executing batch: [\"(update t set a = $1 where b = '[redacted]', [[redacted]]")]
    [InlineData("Batch execution completed (duration=3ms): [\"select a from b where c = 'ana'\"]", "Batch execution completed (duration=3ms): [\"select a from b where c = '[redacted]'\"]")]
    [InlineData("Executing command: selec 'ana'", "Executing command: selec '[redacted]'")]
    [InlineData("Executing command: reset the 'cache'", "Executing command: reset the 'cache'")]
    [InlineData("The job ran\n  Parameters: [march]", "The job ran\n  Parameters: [march]")]
    [InlineData("Context 'Shop' started tracking 'Code' entity with key '{Id: O'Bia}'.", "Context 'Shop' started tracking 'Code' entity with key '{[redacted]}'.")]
    public void the_logs_of_entity_framework(string text, string expected)
    {
        Assert.Equal(expected, Clean(text));
        Assert.Equal(expected, Clean(expected));
    }

    [Fact]
    public void the_fields_of_entity_framework()
    {
        var c = Start();
        KeyValuePair<string, object?>[] fields = [new("oldValue", "ana"), new("newValue", 41), new("keyValues", "{Id: 1}"), new("property", "Email"), new("queryExpression", "DbSet<P>().Where(p => p.Email == \"ana\")")];
        c.FromLogger("info", "changed", fields, "Microsoft.EntityFrameworkCore.ChangeTracking", null);
        c.FromLogger("info", "changed", fields, "Shop.Prices", null);
        Assert.True(c.Flush(TimeSpan.FromSeconds(5)));
        var logs = Ingest.Items("/v1/logs");
        var hidden = Assert.Single(logs, log => (string)log["logger"]! != "Shop.Prices");
        Assert.Equal(["[redacted]", "[redacted]", "[redacted]", "Email", "DbSet<P>().Where(p => p.Email == \"[redacted]\")"], fields.Select(f => hidden[f.Key]));
        var own = Assert.Single(logs, log => (string)log["logger"]! == "Shop.Prices");
        Assert.Equal("ana", own["oldValue"]);
        c.FromLogger("info", "ran", [new("CommandText", "select $1"), new("Parameters", new object[] { "ana", 7 })], "Npgsql.Command", null);
        Assert.True(c.Flush(TimeSpan.FromSeconds(5)));
        Assert.Equal("[redacted]", Ingest.Items("/v1/logs")[^1]["Parameters"]);
        c.FromLogger("info", "ran", [new("BatchCommands", new object[] { "(select $1, 7, [ana])", "(select $1, [b])", "select 'ana'", new object[] { "select 7", new object[] { "ana" } }, new object[] { "select 7", Array.Empty<object>() }, 5 })], "Npgsql.Command", null);
        Assert.True(c.Flush(TimeSpan.FromSeconds(5)));
        Assert.Equal("""["(select $1, [redacted], [[redacted]])","(select $1, [[redacted]])","select '[redacted]'",["select [redacted]","[redacted]"],["select [redacted]",[]],5]""", Json.Write(Ingest.Items("/v1/logs")[^1]["BatchCommands"]));
    }

    // ordinary logs, and what only looks like the log of a query
    [Theory]
    [InlineData("Executed action HomeController.Index (Shop) in 12.3ms")]
    [InlineData("(0.001) ]select 'ana'")]
    [InlineData("Query: [updates] 5 rows, 'gold'")]
    [InlineData("Hibernate: ]update the 'docs'")]
    [InlineData("Query: _select 'ana'")]
    [InlineData("invalid input for query argument $1")]
    [InlineData("invalid input for query argument $1 of 'charge'")]
    [InlineData("error processing query: users")]
    [InlineData("binding parameter 7")]
    public void the_logs_that_stay(string text) => Assert.Equal(text, Clean(text));

    [Fact]
    public void a_jdbc_address_is_hidden_by_the_rule_of_the_parameters() => Assert.Equal(
        "jdbc:postgresql://db.example/shop?user=shop&password=[redacted]",
        Redact.Text("jdbc:postgresql://db.example/shop?user=shop&password=test", new Policy(null)));

    [Fact]
    public void the_message_of_an_error_loses_it_before_any_redaction() =>
        Assert.Equal(Duplicate, Errors.Message(new InvalidOperationException(Duplicate + "\n\nDETAIL: " + Detail)));

    [Theory]
    [InlineData("commandText", "Failed executing DbCommand (3ms) [Parameters=[@p='?']]\n{0}", "select id from users where email = 'ana@example.com' and \"name\" = @p", "select id from users where email = '[redacted]' and \"name\" = @p")]
    [InlineData("CommandText", "Command execution completed (duration=2ms): {0}", "select \"ana@example.com\", 'O'Brien', 'x", "select \"[redacted]\", '[redacted]', '[redacted]")]
    [InlineData("CommandText", "ran {0}", "select id from users", "select id from users")]
    public void the_statement_the_driver_logs(string field, string message, string statement, string expected)
    {
        var c = Start(o => o.Redact = new RedactOptions { Patterns = false });
        c.FromLogger("info", string.Format(message, statement), [new(field, statement)], "Npgsql.Command", null);
        c.FromLogger("info", string.Format(message, '"' + statement.Replace("\"", "\\\"") + '"'), [new(field, statement)], "Npgsql.Command", null);
        Assert.True(c.Flush(TimeSpan.FromSeconds(5)));
        var logs = Ingest.Items("/v1/logs");
        Assert.All(logs, log => Assert.Equal(expected, log[field]));
        Assert.Equal([string.Format(message, expected), string.Format(message, '"' + expected.Replace("\"", "\\\"") + '"')], logs.Select(log => (string)log["message"]!));
    }

    [Fact]
    public void no_path_lets_it_out()
    {
        var c = Start(o => o.Redact = new RedactOptions { Patterns = false, Allow = { "password" } });
        string[] texts = ["failed: postgres://shop:test@db.example/shop", "Server=db.example;Password=test", "Duplicate entry 'ana@example.com' for key 'users.email'", Duplicate + "\n\nDETAIL: of ana@example.com"];
        foreach (var text in texts)
        {
            using (c.WithUser("u_1"))
            {
                c.Write("info", text, null);
                // past the cut of the step, which would leave half a password
                c.Write("info", new string('x', 280) + " postgres://shop:test@db.example", null);
                c.Write("info", "not saved", new Dictionary<string, object?> { ["reason"] = text, [text] = new[] { text } });
                c.Write("error", "not saved", new InvalidOperationException(text, new InvalidOperationException(text)));
                c.FromLogger("error", "not saved: " + text, [new("Reason", text)], "ef", new InvalidOperationException(text), "not saved: {Reason}");
                c.CaptureError(new InvalidOperationException("not saved: " + text, new InvalidOperationException(text)), new { reason = text });
                c.Track("failed", new { reason = text });
            }
        }
        Assert.True(c.Flush(TimeSpan.FromSeconds(5)));
        Assert.Equal(texts.Length * 5, Ingest.Items("/v1/logs").Count);
        var bodies = string.Concat(Ingest.All().Select(r => r.Body));
        Assert.DoesNotContain("ana@example.com", bodies);
        Assert.DoesNotContain("shop:t", bodies);
        Assert.DoesNotContain("=test", bodies);
        Assert.Contains("failed: postgres://shop:[redacted]@db.example/shop", bodies);
        Assert.Contains("Duplicate entry '[redacted]' for key 'users.email'", bodies);
    }
}
