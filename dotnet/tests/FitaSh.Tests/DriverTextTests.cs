using System;
using System.Collections.Generic;
using System.Diagnostics;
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

    public static TheoryData<int> Steps => ContractFiles.Cases(File, "steps");

    // a log as a step of the trail: hidden before it is joined in one line and cut
    [Theory]
    [MemberData(nameof(Steps))]
    public void steps(int i)
    {
        var c = ContractFiles.Case(File, "steps", i);
        var trail = new Trail();
        trail.Log("info", (string)c["input"]!);
        Assert.Equal(c["expected"], ((IReadOnlyDictionary<string, object?>)trail.Values()[0]!)["message"]);
    }

    private static void Same(IReadOnlyDictionary<string, object?> c)
    {
        Assert.Equal(c["expected"], Redact.Text((string)c["input"]!, Open));
        Assert.Equal(c["expected"], Redact.Text((string)c["expected"]!, Open));
    }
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
        var text = RedactCost.Join(c["input"]);
        Assert.Equal(RedactCost.Join(c["expected"]), Redact.Text(text, DriverTextContract.Open));
        InTime(text);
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
    public void each_beginning_over_and_over(string piece) => InTime(string.Concat(Enumerable.Repeat(piece, 32_000 / piece.Length)));

    private static void InTime(string text)
    {
        var best = Enumerable.Range(0, 3).Min(_ =>
        {
            var started = Stopwatch.GetTimestamp();
            Redact.Text(text, DriverTextContract.Open);
            return Stopwatch.GetElapsedTime(started).TotalMilliseconds;
        });
        Assert.True(best <= Convert.ToDouble(ContractFiles.Read("driver_text.json").GetValueOrDefault("cost_max_ms", 50L)), best + " ms");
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
