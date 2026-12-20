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
