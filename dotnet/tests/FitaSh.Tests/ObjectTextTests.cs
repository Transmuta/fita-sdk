using System;
using System.Collections;
using System.Collections.Generic;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Nodes;
using Xunit;

namespace FitaSh.Tests;

/// <summary>An object the app turned into text, through every door a text can leave by, and the limit on the
/// fields of a log. The cases of the rule are in <c>contract/redact.json</c>; here, how .NET writes its
/// own.</summary>
public class ObjectInText : ClientBase
{
    private const string Secret = "s3cret";

    private sealed record Login(string User, string Password, int Id);

    private static readonly Login Someone = new("ana", Secret, 7);

    private static string Clean(string text) => Redact.Text(text, new Policy(null));

    [Fact]
    public void the_ways_dotnet_writes_an_object()
    {
        Assert.Equal("Login { User = ana, Password = [redacted], Id = 7 }", Clean(Someone.ToString()));
        Assert.Equal("{ Password = [redacted] }", Clean(new { Password = Secret }.ToString()!));
        Assert.Equal("(Login { User = ana, Password = [redacted], Id = 7 }, 1)", Clean((Someone, 1).ToString()));
        Assert.Equal("[senha, 1]", Clean(new KeyValuePair<string, int>("senha", 1).ToString())); // without the name written as a field
        Assert.Equal("{\"User\":\"ana\",\"Password\":\"[redacted]\",\"Id\":7}", Clean(JsonSerializer.Serialize(Someone)));
    }

    [Fact]
    public void the_password_of_an_object_does_not_leave_by_any_door()
    {
        var text = $"login {Someone} {JsonSerializer.Serialize(Someone)}";
        var c = Start();
        c.Write("info", text, new { body = Someone, text = text, list = new[] { text }, error = new InvalidOperationException(text) });
        c.Write("info", "fields", new Dictionary<string, object?> { [text] = 1 });
        c.FromLogger("info", text, [new("body", Someone)], "app", new InvalidOperationException(text), "login {body}");
        c.CaptureError(new InvalidOperationException(text, new ArgumentException(text)), new { body = Someone });
        c.Track(text, new { text = text });
        c.Metric("logins " + text, 1, new Dictionary<string, object?> { ["body"] = text }, MetricType.Counter, null);
        Assert.True(c.Flush(TimeSpan.FromSeconds(5)));
        foreach (var path in new[] { "/v1/logs", "/api/1/envelope/", "/v1/events", "/v1/metrics" })
        {
            Assert.NotEmpty(Ingest.At(path));
            Assert.All(Ingest.At(path), r => Assert.DoesNotContain(Secret, r.Body));
        }
    }

    // ASP.NET Core's headers and JObject are like this: pairs with another type of value, without the old
    // IDictionary.
    private sealed class Headers : IEnumerable<KeyValuePair<string, string[]>>
    {
        public IEnumerator<KeyValuePair<string, string[]>> GetEnumerator()
        {
            yield return new("Cookie", ["session=" + Secret]);
            yield return new("Accept", ["text/html"]);
        }

        IEnumerator IEnumerable.GetEnumerator() => GetEnumerator();
    }

    private sealed class OtherTree : IEnumerable<KeyValuePair<string, int>>
    {
        public IEnumerator<KeyValuePair<string, int>> GetEnumerator() => throw new NotSupportedException();

        IEnumerator IEnumerable.GetEnumerator() => new[] { "password", Secret }.GetEnumerator();

        public override string ToString() => "{ \"password\": \"" + Secret + "\" }";
    }

    [Fact]
    public void a_list_of_pairs_hides_by_the_name_whatever_the_type_of_the_value()
    {
        static object? Field(object value) => Redact.Clean(value, new Policy(null));
        ContractFiles.Same(
            new Dictionary<string, object?> { ["Cookie"] = "[redacted]", ["Accept"] = new List<object?> { "text/html" } },
            Field(new Headers()));
        ContractFiles.Same(new Dictionary<string, object?> { ["password"] = "[redacted]", ["id"] = "7" }, Field(new JsonObject { ["password"] = Secret, ["id"] = 7 }));
        ContractFiles.Same(new List<object?> { new Dictionary<string, object?> { ["password"] = "[redacted]" } }, Field(new JsonArray(new JsonObject { ["password"] = Secret })));
        // what declares itself a list of pairs and does not deliver pairs goes by its text
        Assert.Equal("{ \"password\": \"[redacted]\" }", Field(new OtherTree()));
        Assert.Equal("{\"password\":\"[redacted]\"}", Field(JsonSerializer.SerializeToElement(new { password = Secret })));
    }

    [Fact]
    public void the_limit_of_200_fields_is_only_for_the_apps_fields()
    {
        Ingest.Rules = [Toggle("everyone", [Everyone])];
        var c = Start(o => o.Release = "1.2.3");
        Assert.True(c.Ready(TimeSpan.FromSeconds(5)));
        var fields = Enumerable.Range(0, 250).ToDictionary(i => "a" + i, i => (object?)i);
        fields["level"] = "from the app";
        using (c.WithUser("u_1"))
        {
            c.Flag("everyone", false);
            c.FromLogger("info", "the message", fields, "app", null);
        }
        Assert.True(c.Flush(TimeSpan.FromSeconds(5)));
        var log = Assert.Single(Ingest.Items("/v1/logs"));
        Assert.Equal(("the message", "info", "1.2.3"), (log["message"], log["level"], log["release"]));
        Assert.Equal(("u_1", "app", "on"), (log["user_id"], log["logger"], log["flag.everyone"]));
        Assert.True(log.ContainsKey("dt") && log.ContainsKey("service") && log.ContainsKey("env"));
        Assert.Equal(200, log.Keys.Count(k => k.StartsWith('a') && k.Length > 1 && char.IsAsciiDigit(k[1])));
        Assert.Equal(209, log.Count);
    }

    [Fact]
    public void the_limit_inside_a_field_counts_every_name()
    {
        var inner = Enumerable.Range(0, 250).ToDictionary(i => "a" + i, i => (object?)i);
        inner["message"] = "from the app";
        var clean = (IReadOnlyDictionary<string, object?>)Redact.CleanItem("log", new Dictionary<string, object?> { ["body"] = inner }, new Policy(null))!;
        Assert.Equal(200, ((IReadOnlyDictionary<string, object?>)clean["body"]!).Count);
    }
}
