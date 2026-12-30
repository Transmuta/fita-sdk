using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using FitaSh.Tests;
using Xunit;

namespace FitaSh.Tracing.Tests;

/// <summary>The values in the query of a database span never leave the app
/// (<c>contract/driver_text.json</c>, <c>queries</c>).</summary>
public class QueryTextTests
{
    private static readonly IReadOnlyDictionary<string, object?> Contract = Read();

    private static IReadOnlyDictionary<string, object?> Read()
    {
        for (var dir = new DirectoryInfo(AppContext.BaseDirectory); dir is not null; dir = dir.Parent)
        {
            var file = Path.Combine(dir.FullName, "contract", "driver_text.json");
            if (File.Exists(file)) return (IReadOnlyDictionary<string, object?>)Json.Parse(File.ReadAllBytes(file))!;
        }
        // as in the main package's tests: without the folder (a copy of dotnet/ alone), there are no cases
        return Environment.GetEnvironmentVariable("FITA_CONTRACT") == "required"
            ? throw new InvalidOperationException("the contract/ folder was not found, and FITA_CONTRACT=required")
            : new Dictionary<string, object?>();
    }

    private static List<IReadOnlyDictionary<string, object?>> Cases(string list) =>
        (Contract.GetValueOrDefault(list) as IReadOnlyList<object?> ?? []).Cast<IReadOnlyDictionary<string, object?>>().ToList();

    private static string Text(IReadOnlyDictionary<string, object?> c, string key) => c.GetValueOrDefault(key) as string ?? "";

    [Fact]
    public void the_queries_of_the_contract() =>
        Assert.All(Cases("queries"), c => Assert.Equal(Text(c, "expected"), QueryText.HideValues(Text(c, "input"), Text(c, "system"), Text(c, "operation"))));

    [Fact]
    public void the_names_of_the_contract() => Assert.All(Cases("query_names"), c =>
        Assert.Equal(Text(c, "expected"), QueryText.HideSpan(Text(c, "span"), new() { ["db.system.name"] = Text(c, "system"), ["db.statement"] = Text(c, "query") })));

    [Fact]
    public void the_spans_of_the_contract() => Assert.All(Cases("query_spans"), c =>
    {
        var span = (IReadOnlyDictionary<string, object?>)c["span"]!;
        var expected = (IReadOnlyDictionary<string, object?>)c["expected"]!;
        var attributes = new Dictionary<string, object?>((IReadOnlyDictionary<string, object?>)span["attributes"]!);
        Assert.Equal(expected["name"], QueryText.HideSpan((string)span["name"]!, attributes));
        Assert.Equal((IReadOnlyDictionary<string, object?>)expected["attributes"]!, attributes);
    });

    [Fact]
    public void the_commands_are_the_contracts()
    {
        if (Contract.Count == 0) return;
        foreach (var (list, own) in new[] { ("redis_commands", Commands.Redis), ("redis_modules", Commands.RedisModules), ("mongodb_commands", Commands.Mongodb), ("mongodb_on_collection", Commands.OnCollection) })
        {
            Assert.Equal(((IReadOnlyList<object?>)Contract[list]!).Cast<string>().Distinct().Order(StringComparer.Ordinal), own.Order(StringComparer.Ordinal));
        }
    }

    [Fact]
    public void the_cost_of_the_contract() => Assert.All(Cases("query_cost"), c =>
    {
        Assert.Equal(Growth.Join(c["expected"]), QueryText.HideValues(Growth.Join(c["input"]), Text(c, "system")));
        new Growth(Contract).Check(c["input"], text => QueryText.HideValues(text, Text(c, "system")));
    });

    [Theory]
    [InlineData("q'[")]
    [InlineData("$a$")]
    [InlineData("\"a")]
    [InlineData("'\\")]
    [InlineData("-- ")]
    [InlineData("#")]
    [InlineData("/**/")]
    [InlineData("a:1")]
    [InlineData("\"a\" ")]
    [InlineData("E'")]
    [InlineData("GET ?\n")]
    [InlineData(" ")]
    public void each_piece_over_and_over(string piece)
    {
        foreach (var system in new[] { "", "mysql", "postgresql", "mongodb", "redis" }) new Growth(Contract).Check(piece, text => QueryText.HideValues(text, system));
    }

    // what the cases of the contract do not say
    [Theory]
    [InlineData("postgresql", "select 1e+5, 1e, 0x1e-2, a.2fa, \"a\".5", "select ?, ?, ?-?, a.2fa, \"a\".5")]
    [InlineData("postgresql", "select 'a\\\\', $a b, $", "select ?, $a b, $")]
    [InlineData("", "select 'C:\\dir', 'ana'", "select ?, ?")]
    [InlineData("postgresql", "select /*/ 7", "select /*?")]
    [InlineData("postgresql", "select /* /* 7 */", "select /*?*/")]
    [InlineData("mysql", "select 1 --", "select ? -- ?")]
    [InlineData("mysql", "select `ana@example.com`, $$ana$$", "select ?, ?")]
    [InlineData("oracle", "select q'!ana", "select ?")]
    [InlineData("", "update or ignore `people` set name = \"ana\"", "update or ignore `people` set name = ?")]
    [InlineData("", "update or ignore people set name = \"ana\"", "update or ignore people set name = \"ana\"")]
    [InlineData("oracle", "select q'", "select ?")]
    [InlineData("mongodb", "{'a\\'b': -1.5, x: .5}", "{\"?\": \"?\", x: \"?\"}")]
    [InlineData("mongodb", "{\"\":1}", "{\"?\":\"?\"}")]
    [InlineData("redis", " get  a_b-c:7 x", "get a_b-c:?")]
    [InlineData("redis", "", "?")]
    [InlineData("redis", "PING ", "PING")]
    [InlineData("postgresql", "select a from t where b = Bearer 8S-4932-joRpTiLi", "select a from t where b = Bearer [redacted]")]
    [InlineData("mysql", "select eyJhbGciOi-7-J9.eyJzdWIi-4932-OiJ1.c2ln-41-bmF0, 7", "select [redacted], ?")]
    [InlineData("postgresql", "select bearer authorization, 7", "select bearer authorization, ?")]
    public void the_ends(string system, string query, string expected) => Assert.Equal(expected, QueryText.HideValues(query, system));

    [Fact]
    public void how_long_a_command_and_a_key_are()
    {
        Assert.Equal("GET " + new string('a', 40) + ":?", QueryText.HideValues("GET " + new string('a', 40) + ":7", "redis"));
        Assert.Equal("GET ?", QueryText.HideValues("GET " + new string('a', 41) + ":7", "redis"));
        Assert.Equal("?", QueryText.HideValues(new string('a', 31), "redis"));
    }
}
