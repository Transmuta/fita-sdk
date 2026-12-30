using System.Collections.Generic;
using Xunit;

namespace FitaSh.Tests;

/// <summary>What redaction does beyond the contract: .NET types and the details of the search in text.</summary>
public class RedactTests
{
    [Theory]
    [InlineData("id_52998224725", "id_[redacted]")]
    [InlineData("order=52998224725", "order=[redacted]")]
    [InlineData("x52998224725", "x52998224725")]
    public void the_underscore_is_not_a_letter_for_the_document_search(string input, string expected) =>
        Assert.Equal(expected, Redact.Text(input, new Policy(null)));

    /// <summary>The ones a text gets from a page, a document or a phone.</summary>
    [Fact]
    public void the_parameters_around_an_unusual_space()
    {
        static string Clean(string text) => Redact.Text(text, new Policy(null));
        Assert.All("\t\v\f\u0085\u00a0\ufeff\u1680\u2000\u200a\u2028\u2029\u202f\u205f\u3000", space =>
        {
            Assert.Equal($"a{space}token=[redacted]", Clean($"a{space}token=abc"));
            Assert.Equal($"{space}id=7&token=[redacted]", Clean($"{space}id=7&token=abc"));
            Assert.Equal($"{{token{space}:{space}[redacted]}}", Clean($"{{token{space}:{space}abc}}"));
            Assert.Equal($"{{{space}token: [redacted]}}", Clean($"{{{space}token: abc}}"));
            Assert.Equal($"Bearer{space}[redacted]", Clean($"Bearer{space}abc123def456"));
        });
        // in the middle of a value they are part of it: nobody knows which side of them the secret is on
        Assert.All("\v\f\u0085\u001c\u001f\u00a0\u200b\u2003\ufeff", other =>
        {
            Assert.Equal("token=[redacted] x", Clean($"token=abc{other}def x"));
            Assert.Equal("token=[redacted] x", Clean($"token=[redacted]{other}def x"));
        });
    }

    [Fact]
    public void dotnet_types_become_json_values()
    {
        var clean = (IReadOnlyDictionary<string, object?>)Redact.Clean(new
        {
            when = new System.DateTimeOffset(2026, 12, 16, 10, 0, 0, System.TimeSpan.FromHours(-3)),
            id = System.Guid.Empty,
            price = 129.90m,
            day = System.DayOfWeek.Monday,
            list = new[] { 1, 2 },
            nothing = (string?)null,
        }, new Policy(null))!;
        Assert.Equal("2026-12-16T13:00:00Z", clean["when"]);
        Assert.Equal("00000000-0000-0000-0000-000000000000", clean["id"]);
        Assert.Equal(129.9, clean["price"]);
        Assert.Equal("Monday", clean["day"]);
        ContractFiles.Same(new List<object?> { 1L, 2L }, clean["list"]);
        Assert.Null(clean["nothing"]);
    }
}
