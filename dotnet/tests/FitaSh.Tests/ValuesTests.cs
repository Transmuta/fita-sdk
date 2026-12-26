using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Net;
using System.Text;
using System.Text.RegularExpressions;
using Xunit;

namespace FitaSh.Tests;

/// <summary>The JSON the SDK writes and reads.</summary>
public class JsonText
{
    [Theory]
    [InlineData(0.0, "0")]
    [InlineData(30.0, "30")]
    [InlineData(-2.5, "-2.5")]
    [InlineData(0.000001, "0.000001")]
    [InlineData(0.0000001, "1e-7")]
    [InlineData(-1.25e-9, "-1.25e-9")]
    [InlineData(123456789012345680000.0, "123456789012345680000")]
    [InlineData(1e21, "1e+21")]
    [InlineData(1.5e300, "1.5e+300")]
    [InlineData(double.NaN, "null")]
    [InlineData(double.PositiveInfinity, "null")]
    public void a_number_is_written_like_in_javascript(double value, string expected) => Assert.Equal(expected, Json.Write(value));

    [Fact]
    public void the_special_characters_are_escaped_and_come_back_equal()
    {
        const string text = "quote \" backslash \\ line \n\r tab \t \b\f \u0001 accent é emoji 😀";
        var json = Json.Write(text);
        Assert.Equal("\"quote \\\" backslash \\\\ line \\n\\r tab \\t \\b\\f \\u0001 accent é emoji 😀\"", json);
        Assert.Equal(text, Received.Parse(json));
    }

    [Fact]
    public void the_values_of_the_model_go_and_come_back()
    {
        const string json = "{\"a\":[1,2.5,true,false,null,\"x\"],\"b\":{}}";
        Assert.Equal(json, Json.Write(Received.Parse(json)));
        Assert.Equal("\"00:00:01\"", Json.Write(TimeSpan.FromSeconds(1)));
        Assert.Equal("7", Json.Write(7));
    }

    [Fact]
    public void an_endless_depth_stops()
    {
        var cycle = new Dictionary<string, object?>();
        cycle["me"] = cycle;
        Assert.EndsWith("null" + new string('}', 65), Json.Write(cycle));
    }
}

/// <summary>.NET's types in redaction, one by one.</summary>
public class RedactedTypes
{
    private static object? Clean(object? value) => Redact.Clean(value, new Policy(null));

    private static IEnumerable<int> Endless()
    {
        for (var i = 0; ; i++) yield return i;
    }

    [Fact]
    public void each_type_has_its_text()
    {
        Assert.Equal("x", Clean('x'));
        Assert.Equal(7L, Clean((byte)7));
        Assert.Equal(1234567890123456789L, Clean(1234567890123456789UL));
        Assert.Equal(1.8446744073709552E+19, Clean(ulong.MaxValue));
        Assert.Equal(1.5, Clean(1.5f));
        Assert.Equal(("NaN", "Infinity", "-Infinity"), (Clean(double.NaN), Clean(double.PositiveInfinity), Clean(double.NegativeInfinity)));
        Assert.Equal("2026-12-16T10:00:00Z", Clean(new DateTime(2026, 12, 16, 10, 0, 0, DateTimeKind.Utc)));
        Assert.Equal("2026-12-16T10:00:00.5", Clean(new DateTime(2026, 12, 16, 10, 0, 0, 500, DateTimeKind.Local)));
        Assert.Equal("2026-12-16", Clean(new DateOnly(2026, 12, 16)));
        Assert.Equal("10:30:00", Clean(new TimeOnly(10, 30)));
        Assert.Equal("00:00:02", Clean(TimeSpan.FromSeconds(2)));
        Assert.Equal("https://x.example/?token=[redacted]", Clean(new Uri("https://x.example/?token=abc")));
        Assert.Equal("127.0.0.1", Clean(IPAddress.Loopback));
        Assert.Equal("1.2", Clean(new Version(1, 2)));
        Assert.Equal("System.Int32", Clean(typeof(int)));
        Assert.Equal("pt-BR", Clean(new CultureInfo("pt-BR")));
        Assert.Equal("[3 bytes]", Clean(new ReadOnlyMemory<byte>([1, 2, 3])));
        Assert.Equal("[3 bytes]", Clean(new Memory<byte>([1, 2, 3])));
        Assert.Null(Clean(() => 1));
        ContractFiles.Same(new List<object?> { 1L, null }, Clean(new object[] { 1, () => 1 }));
    }

    [Fact]
    public void an_endless_list_stops_at_the_limit() => Assert.Equal(100, ((IReadOnlyList<object?>)Clean(Endless())!).Count);

    [Fact]
    public void an_error_goes_with_its_type_message_and_stack()
    {
        var error = (IReadOnlyDictionary<string, object?>)Clean(new InvalidOperationException("cpf 529.982.247-25"))!;
        Assert.Equal(("System.InvalidOperationException", "cpf [redacted]"), (error["name"], error["message"]));
        Assert.StartsWith("System.InvalidOperationException: cpf [redacted]", (string)error["stack"]!);
    }

    [Fact]
    public void a_dictionary_with_other_keys_uses_their_text()
    {
        ContractFiles.Same(new Dictionary<string, object?> { ["1"] = "a", ["2"] = "b" }, Clean(new Dictionary<int, string> { [1] = "a", [2] = "b" }));
        ContractFiles.Same(new Dictionary<string, object?> { ["a"] = "b" }, Clean(new Dictionary<string, string?> { ["a"] = "b" }.AsEnumerable().Select(kv => kv)));
        ContractFiles.Same(new Dictionary<string, object?> { ["<Text>"] = 1L }, Clean(new Dictionary<object, object?> { [new Hostile.Text()] = 1 }));
    }

    private sealed class Account
    {
        public string Name { get; } = "Ana";

        internal string Inner { get; } = "does not go";

        public string Hidden { private get; set; } = "does not go";

        public string this[int i] => "does not go " + i;
    }

    [Fact]
    public void only_what_the_object_shows_goes() =>
        ContractFiles.Same(new Dictionary<string, object?> { ["Name"] = "Ana" }, Clean(new Account()));

    [Fact]
    public void the_names_the_app_hides_and_the_expression_that_takes_too_long()
    {
        var slow = new Regex("^(a+)+$", RegexOptions.None, TimeSpan.FromMilliseconds(100));
        var policy = new Policy(new RedactOptions { Fields = ["Inner-Order", " "], FieldPatterns = [new Regex("^x_"), slow], Allow = ["cpf", "", null!] });
        Assert.True(policy.IsSecretName("INNER_ORDER_2"));
        Assert.True(policy.IsSecretName("x_1"));
        Assert.False(policy.IsSecretName("CPF"));
        Assert.False(policy.IsSecretName("total"));
        // when in doubt, hide
        Assert.True(policy.IsSecretName(new string('a', 40) + "!"));
        Assert.Empty(policy.Released);
    }
}

/// <summary>The small parts of the error and of the URL.</summary>
public class SmallParts
{
    [Fact]
    public void the_chain_of_causes_stops_at_five_and_the_deepest_goes_first()
    {
        var error = new InvalidOperationException("0");
        for (var i = 1; i < 8; i++) error = new InvalidOperationException(i.ToString(), error);
        Assert.Equal(["3", "4", "5", "6", "7"], Errors.ExceptionValues(error).Select(v => (string)v["value"]!));
    }

    private static void Deep(int n)
    {
        if (n == 0) throw new InvalidOperationException("at the bottom");
        Deep(n - 1);
    }

    [Fact]
    public void a_long_stack_keeps_the_frames_near_the_error()
    {
        var error = Assert.Throws<InvalidOperationException>(() => Deep(200));
        var frames = Errors.SentryFrames(error).Cast<IReadOnlyDictionary<string, object?>>().ToList();
        Assert.Equal(50, frames.Count);
        Assert.Equal("Deep", frames[^1]["function"]);
    }

    private static IEnumerable<int> Broken()
    {
        yield return 1;
        throw new InvalidOperationException("in the iterator");
    }

    [Fact]
    public void an_iterator_shows_by_its_name()
    {
        var error = Assert.Throws<InvalidOperationException>(() => Broken().Sum());
        Assert.Contains(Errors.SentryFrames(error).Cast<IReadOnlyDictionary<string, object?>>(), f => (string?)f["function"] == "Broken");
    }

    [Theory]
    [InlineData("https://[::1]:8443", "https://[::1]:8443")]
    [InlineData("http://[::1]", "http://[::1]")]
    [InlineData("https://[::1", null)]
    [InlineData("https://[::1]8443", null)]
    [InlineData("https://[::1]::80", null)]
    [InlineData("https://[2001:db8::1]", null)]
    [InlineData("https://collector.example:443/", "https://collector.example")]
    [InlineData("https://collector.example:99999", null)]
    [InlineData("https://collector.example:8a", null)]
    [InlineData("https://coleção.example", "https://xn--coleo-dra1a.example")] // the accents are the point: punycode
    [InlineData("https://col_lector.example", null)]
    [InlineData("https://é..example", null)]
    [InlineData("https://:443", null)]
    [InlineData("collector.example", null)]
    public void the_url_is_safe_or_refused(string input, string? expected) => Assert.Equal(expected, Keys.SafeHost(input));

    [Fact]
    public void the_payload_joins_the_items_with_commas()
    {
        static byte[] B(string s) => Encoding.UTF8.GetBytes(s);
        Assert.Equal("[]", Encoding.UTF8.GetString(Payload.List([])));
        Assert.Equal("{\"x\":[1,\"é\"]}", Encoding.UTF8.GetString(Payload.Join("{\"x\":[", [B("1"), B("\"é\"")], "]}")));
    }
}
