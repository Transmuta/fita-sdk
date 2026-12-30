using System;
using System.Collections.Generic;
using System.Linq;
using Xunit;

namespace FitaSh.Tests;

/// <summary>The commands MongoDB's drivers log (<c>contract/command_log.json</c>).</summary>
public class CommandLogTests
{
    private const string File = "command_log.json";
    private const string Lead = "commandName find requestId 7 command ";

    private static readonly Policy Open = DriverTextContract.Open;

    private static string Clean(string text) => Redact.Text(text, Open);

    private static object? Field(object? name, object? request, object? command) =>
        ((IReadOnlyDictionary<string, object?>)Redact.CleanItem("log", new Dictionary<string, object?> { ["CommandName"] = name, ["RequestId"] = request, ["Command"] = command }, Open)!)["Command"];

    public static TheoryData<int> Texts => ContractFiles.Cases(File, "texts");
    public static TheoryData<int> Items => ContractFiles.Cases(File, "items");
    public static TheoryData<int> Cuts => ContractFiles.Cases(File, "cuts");

    [Theory]
    [MemberData(nameof(Texts))]
    public void texts(int i)
    {
        var c = ContractFiles.Case(File, "texts", i);
        Assert.Equal(c["expected"], Clean((string)c["input"]!));
        Assert.Equal(c["expected"], Clean((string)c["expected"]!));
    }

    [Theory]
    [MemberData(nameof(Items))]
    public void items(int i)
    {
        var c = ContractFiles.Case(File, "items", i);
        ContractFiles.Same(c["expected"], Redact.CleanItem((string)c["type"]!, c["input"], Open));
        ContractFiles.Same(c["expected"], Redact.CleanItem((string)c["type"]!, c["expected"], Open));
    }

    [Theory]
    [MemberData(nameof(Cuts))]
    public void a_document_cut_anywhere_goes_whole(int i)
    {
        var whole = (string)((IReadOnlyList<object?>)ContractFiles.Read(File)["cuts"]!)[i]!;
        Assert.All(Enumerable.Range(1, whole.Length - 1), size =>
        {
            var cut = whole[..size] + "...";
            Assert.Equal(Redact.Redacted, Field("insert", 7, cut));
            Assert.All([cut, Json.Write(cut)], text => Assert.Equal(Lead + Redact.Redacted, Clean(Lead + text + " serverPort 27017")));
        });
    }

    [Fact]
    public void the_commands_are_the_contracts()
    {
        Assert.SkipWhen(ContractFiles.Dir is null, "without the contract/ folder");
        var c = ContractFiles.Read("driver_text.json");
        string[] Of(string name) => [.. ((IReadOnlyList<object?>)c[name]!).Cast<string>().Order(StringComparer.Ordinal)];
        Assert.Equal(Of("mongodb_commands"), CommandDocument.Commands.Order(StringComparer.Ordinal));
        Assert.Equal(Of("mongodb_on_collection"), CommandDocument.OnCollection.Order(StringComparer.Ordinal));
    }

    // what the cases of the contract do not say
    [Theory]
    [InlineData("""{"a":[-1.5,2e-7,3E5,0.1,true,null]}""", """{"a":["?","?","?","?",true,null]}""")]
    [InlineData("""{"find":"a@b","x":""}""", """{"find":"?","x":"?"}""")]
    [InlineData("""{"":1,"a b":"c"}""", """{"?":"?","a b":"?"}""")]
    [InlineData("""{"a":"\x"}""", """{"a":"?"}""")]
    [InlineData("""{a:1}""", "[redacted]")]
    [InlineData("""{'a':1}""", "[redacted]")]
    [InlineData("""{"a":1,}""", "[redacted]")]
    [InlineData("""{"a":1/**/}""", "[redacted]")]
    // a text of JSON inside another, with its letters written as numbers
    [InlineData(""" "{\u0022a\":\"b\x41\"}" """, """ "{\"a\":\"?\"}" """)]
    [InlineData(""" "{\u00zza\":\x4""", " [redacted]")]
    [InlineData(""" "{\"a\":\u00zz\x4\"}" """, " [redacted]")]
    public void the_ends(string text, string expected) => Assert.Equal((Lead + expected).TrimEnd(), Clean((Lead + text).TrimEnd()));

    [Fact]
    public void a_name_that_is_too_long() => Assert.Equal(Lead + """{"?":"?"}""", Clean(Lead + "{\"" + new string('a', 301) + "\":1}"));

    // only the two names together, the second with a whole number, say that it is this log
    [Fact]
    public void which_fields_are_the_log()
    {
        const string command = """{"find":"people","filter":{"name":"ana"}}""";
        const string hidden = """{"find":"people","filter":{"name":"?"}}""";
        Assert.All([7, 7L, (byte)7, 7UL, "-7", 7.0, 7f, 7m], (object request) => Assert.Equal(hidden, Field("find", request, command)));
        Assert.All([null, "7a", "-", 7.5, 7.5f, 7.5m, double.NaN, "", true, new[] { 7 }], (object? request) => Assert.Equal(command, Field("find", request, command)));
        Assert.Equal(command, Field(7, 7, command));
    }

    [Fact]
    public void what_is_longer_than_what_goes_out_is_not_half_read()
    {
        static string Times(string piece, int times) => string.Concat(Enumerable.Repeat(piece, times));
        // shorter than the limit, and longer than it with the ? in it
        foreach (var times in new[] { 8_500, 16_500 })
        {
            var command = """{"insert":"people","documents":[""" + Times("7,", times) + "41771]}";
            Assert.DoesNotContain("7,", Clean("commandName insert requestId 7 command " + command));
            Assert.DoesNotContain("41771", Clean("commandName insert requestId 7 command " + command));
            Assert.Equal(Redact.Redacted, Field("insert", 7, command));
        }
        // deeper than any that MongoDB takes
        Assert.Equal(Redact.Redacted, Field("insert", 7, Times("{\"a\":", 300) + "1" + Times("}", 300)));
        // half of a pair of characters
        Assert.Equal(Redact.Redacted, Field("insert", 7, "{\"a\":\"" + "\ud83d" + "\"}"));
    }

    // the other rules read the text too, which some of them give back without its colours, or without a line
    [Theory]
    [InlineData("\u001b[1m(0.5ms)  select * from people where name = 'ana'\u001b[0m commandName find requestId 7 command {\"a\":\"bia\"}", "(0.5ms)  select * from people where name = '[redacted]' commandName find requestId [redacted] command {[redacted]}")]
    [InlineData("23505: x violates y\n\nDETAIL: Key (a)=(ana) already exists.\n   at Shop.Pay()\nCommand started a b {\"a\":\"bia\"}", "23505: x violates y\n   at Shop.Pay()\nCommand started a b {\"a\":\"?\"}")]
    [InlineData("\u001b[1m(0.5ms)  select * from t where a = 'ana'\u001b[0m\n23505: x violates y\n\nDETAIL: Key (a)=(bia) already exists.\n   at Shop.Pay()", "(0.5ms)  select * from t where a = '[redacted]'\n[redacted]: x violates y\n   at Shop.Pay()")]
    [InlineData("Key (a)=(ana, Command started a b {\"c\":\"bia\"}, 7) already exists.", "Key (a)=([redacted]) already exists.")]
    [InlineData("Command started a b {\"a\":\"Key (b)=(ana\"} and Key (b)=(bia)", "Command started a b {\"a\":\"?\"} and Key (b)=([redacted])")]
    [InlineData("save insert into t values ('ana', 'Command started a b {') - duplicate", "save insert into t values ('[redacted]', '[redacted]")]
    public void beside_what_the_others_hide(string text, string expected) => Assert.Equal(expected, Clean(text));

    // each colour that goes leaves a new one, and only the first time counts
    [Fact]
    public void colours_inside_colours() =>
        Assert.Equal(Redact.Redacted, Clean("QUERY OK db=0.5ms SELECT a FROM t WHERE b = 'ana' " + new string('\u001b', 3000) + string.Concat(Enumerable.Repeat("[0m", 3000)) + " Command started find shop {\"a\": \"bia\"}"));

    // the step of the trail, which is cut after it
    [Fact]
    public void the_step()
    {
        var trail = new Trail();
        trail.Log("debug", "commandName insert requestId 7 command {\"insert\":\"people\",\"documents\":[{\"name\":\"ana\"}],\"note\":\"" + new string('x', 400) + "\"}", null, Open);
        Assert.Equal("""commandName insert requestId 7 command {"insert":"people","documents":[{"name":"?"}],"note":"?"}""", ((IReadOnlyDictionary<string, object?>)trail.Values(Open)[0]!)["message"]);
    }

    // the message of a logging library has the values of its fields, with their quotes escaped or not
    [Theory]
    [InlineData("""{"insert":"people","documents":[{"name":"ana"}]}""", """{"insert":"people","documents":[{"name":"?"}]}""")]
    [InlineData("""{"insert":"people","documents":[{"name":"an...""", "[redacted]")]
    [InlineData("""{"insert":"people","documents":[]}""", """{"insert":"people","documents":[]}""")]
    [InlineData("", "")]
    public void the_message_and_its_fields(string command, string expected)
    {
        static string Escape(string text) => text.Replace("\"", "\\\"", StringComparison.Ordinal);
        var fields = new Dictionary<string, object?> { ["CommandName"] = "insert", ["RequestId"] = 7, ["Command"] = command };
        Assert.Equal($"7 {expected} \"{Escape(expected)}\"", DriverText.CleanCommand($"7 {command} \"{Escape(command)}\"", fields));
        Assert.Equal(expected, fields["Command"]);
        fields = new() { ["Command"] = command };
        Assert.Equal(command, DriverText.CleanCommand(command, fields));
    }
}

/// <summary>The time the search takes, on a text built to hang it.</summary>
[Collection("timing")]
public class CommandLogCost
{
    public static TheoryData<int> Costs => ContractFiles.Cases("command_log.json", "cost");

    [Theory]
    [MemberData(nameof(Costs))]
    public void cost(int i)
    {
        var c = ContractFiles.Case("command_log.json", "cost", i);
        Assert.Equal(Growth.Join(c["expected"]), Redact.Text(Growth.Join(c["input"]), DriverTextContract.Open));
        new Growth(ContractFiles.Read("driver_text.json")).Check(c["input"], text => Redact.Text(text, DriverTextContract.Open));
    }
}
