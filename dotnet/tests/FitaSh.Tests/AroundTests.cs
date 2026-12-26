using System;
using System.Collections.Generic;
using System.Data.Common;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Net.Sockets;
using System.Threading;
using System.Threading.Tasks;
using Xunit;
using Map = System.Collections.Generic.IReadOnlyDictionary<string, object?>;

namespace FitaSh.Tests;

/// <summary>What is around a log or an error: the user, the fields and the last steps, which never cross from
/// one request to another.</summary>
public class Around : ClientBase
{
    private static readonly TimeSpan Wait = TimeSpan.FromSeconds(5);

    private static List<Map> Steps(Map evt) => evt.TryGetValue("breadcrumbs", out var b) ? [.. ((IReadOnlyList<object?>)((Map)b!)["values"]!).Cast<Map>()] : [];

    private static string? User(Map evt) => evt.TryGetValue("user", out var u) ? (string?)((Map)u!)["id"] : null;

    private static Map Extra(Map evt) => (Map)evt["extra"]!;

    [Fact]
    public void fields_go_in_every_log_and_error_and_the_closest_wins()
    {
        var c = Start();
        using (c.WithFields(new { order = 7, step = "outer", service = "x" }))
        using (c.WithFields(new { step = "inner" }))
        {
            c.Write("info", "a", null);
            c.Write("info", "b", new { step = "own" });
            c.CaptureError(new InvalidOperationException("x"), new { order = 8 });
        }
        c.Write("info", "c", null);
        Assert.True(c.Flush(Wait));
        var logs = Ingest.Items("/v1/logs");
        Assert.Equal((7L, "inner", "checkout"), (logs[0]["order"], logs[0]["step"], logs[0]["service"]));
        Assert.Equal("own", logs[1]["step"]);
        Assert.False(logs[2].ContainsKey("order"));
        var extra = Extra(Assert.Single(Ingest.Events()));
        Assert.Equal((8L, "inner"), (extra["order"], extra["step"]));
    }

    [Fact]
    public async Task parallel_requests_do_not_cross_users_fields_nor_steps()
    {
        var c = Start();
        await Task.WhenAll(Enumerable.Range(0, 50).Select(n => Task.Run(async () =>
        {
            using var request = c.Request(null, null);
            using var user = c.WithUser("u" + n);
            using var fields = c.WithFields(new { n });
            await Task.WhenAll(Enumerable.Range(0, 3).Select(async part =>
            {
                await Task.Delay(Random.Shared.Next(5));
                c.Write("info", "step of " + n, null);
            }));
            c.CaptureError(new InvalidOperationException("e" + n), null);
        })));
        Assert.True(c.Flush(Wait));
        var events = Ingest.Events();
        Assert.Equal(50, events.Count);
        foreach (var evt in events)
        {
            var n = (long)Extra(evt)["n"]!;
            Assert.Equal("u" + n, User(evt));
            var steps = Steps(evt);
            Assert.Equal(3, steps.Count);
            Assert.All(steps, step => Assert.Equal("step of " + n, step["message"]));
        }
    }

    [Fact]
    public async Task the_calls_of_the_request_are_steps_without_what_can_be_a_secret_and_fitas_are_not()
    {
        using var other = new FakeIngest();
        var c = Start();
        using var http = new HttpClient();
        var token = TestContext.Current.CancellationToken;
        using (c.WithUser("u1"))
        {
            c.Write("warn", "about to  pay\n now", new { secret_field = "x" });
            await http.GetAsync(new Uri(other.Url + "/v1/orders/7?token=abc"), token);
            await http.GetAsync(new Uri(Ingest.Url + "/x"), token);
            await Assert.ThrowsAsync<HttpRequestException>(() => http.PostAsync(new Uri("http://127.0.0.1:1/bot123:abc"), null, token));
            Assert.True(c.Flush(Wait));
            c.CaptureError(new InvalidOperationException("x"), null);
        }
        Assert.True(c.Flush(Wait));
        var steps = Steps(Assert.Single(Ingest.Events()));
        Assert.Equal(3, steps.Count);
        Assert.Equal(("log", "warning", "about to pay now"), (steps[0]["category"], steps[0]["level"], steps[0]["message"]));
        ContractFiles.Same(new Dictionary<string, object?> { ["method"] = "GET", ["url"] = other.Url + "/v1/orders/7", ["status_code"] = 200L }, steps[1]["data"] is Map ok ? With(ok, 202, 200) : null);
        ContractFiles.Same(new Dictionary<string, object?> { ["method"] = "POST", ["url"] = "http://127.0.0.1:1/[redacted]" }, steps[2]["data"]);
        Assert.Equal(("http", "http"), (steps[1]["category"], steps[1]["type"]));
        Assert.All(steps, step => Assert.True((double)step["timestamp"]! > 1.7e9));
        // without tracing, the SDK does not put a header in the app's calls
        Assert.False(other.At("/v1/orders/7")[0].Headers.ContainsKey("traceparent"));
    }

    // the fake answers 202 to a path it does not know
    private static Dictionary<string, object?> With(Map data, long from, long to) => data.ToDictionary(p => p.Key, p => p.Value is long n && n == from ? to : p.Value);

    [Fact]
    public void without_breadcrumbs_or_outside_a_request_the_error_goes_without_steps()
    {
        var c = Start(o => o.Breadcrumbs = false);
        using (c.WithUser("u1"))
        {
            c.Write("info", "a", null);
            c.CaptureError(new InvalidOperationException("x"), null);
        }
        Assert.True(c.Flush(Wait));
        Assert.Empty(Steps(Assert.Single(Ingest.Events())));
    }

    [Fact]
    public async Task an_error_caught_outside_keeps_the_user_the_fields_and_the_steps_of_where_it_was_thrown()
    {
        var c = Start();
        async Task Job()
        {
            using var user = c.WithUser("u_4932", new Traits { Email = "ana@example.com" });
            using var fields = c.WithFields(new { order = 7 });
            c.Write("info", "charging", null);
            await Task.Yield();
            throw new InvalidOperationException("declined");
        }
        try
        {
            await Job();
        }
        catch (InvalidOperationException error)
        {
            c.CaptureError(error, null);
        }
        Assert.True(c.Flush(Wait));
        var evt = Assert.Single(Ingest.Events());
        Assert.Equal("u_4932", User(evt));
        Assert.Equal("ana@example.com", ((Map)evt["user"]!)["email"]);
        Assert.Equal(7L, Extra(evt)["order"]);
        Assert.Equal("charging", Assert.Single(Steps(evt))["message"]);
    }

    [Fact]
    public void an_error_instance_the_app_keeps_belongs_to_whoever_threw_it_last()
    {
        var kept = new InvalidOperationException("kept");
        var c = Start();
        void Throw(string id)
        {
            try
            {
                using var user = c.WithUser(id);
                throw kept;
            }
            catch (InvalidOperationException)
            {
                // the app's own handling
            }
        }
        Throw("u1");
        Throw("u2");
        c.CaptureError(kept, null);
        Assert.True(c.Flush(Wait));
        Assert.Equal("u2", User(Assert.Single(Ingest.Events())));
    }

    [Theory]
    [InlineData(null), InlineData(""), InlineData("  "), InlineData("undefined"), InlineData("null")]
    public void nobody_signed_in_is_nobody(string? id)
    {
        var c = Start();
        using (c.WithUser(id)) c.Write("info", "a", null);
        c.Identify(id, new Traits { Email = "ana@example.com" });
        Assert.True(c.Flush(Wait));
        Assert.False(Assert.Single(Ingest.Items("/v1/logs")).ContainsKey("user_id"));
        Assert.Empty(Ingest.Items("/v1/events"));
        Assert.Contains("Identify needs the user's id", Warnings);
    }

    [Fact]
    public void only_the_properties_the_app_names_are_kept_and_all_decide_the_flags()
    {
        Ingest.Rules = [Toggle("pro", [new Dictionary<string, object?>
        {
            ["who"] = new Dictionary<string, object?> { ["kind"] = "property", ["prop"] = "plan", ["op"] = "=", ["value"] = "pro" },
            ["percent"] = 100L,
            ["split"] = new Dictionary<string, object?> { ["on"] = 100L },
        }])];
        var c = Start(o => o.KeepProperties = ["seats"]);
        Assert.True(c.Ready(Wait));
        using (c.WithUser("u1", new Traits { Properties = new { plan = "pro", seats = 3 } })) Assert.True(c.Flag("pro", false));
        using (c.WithUser("u2"))
        {
            Assert.False(c.Flag("pro", false));
            c.Identify("u2", new Traits { Properties = new { plan = "pro", seats = 3 } });
            Assert.True(c.Flag("pro", false));
        }
        Assert.True(c.Flush(Wait));
        var identify = Ingest.Items("/v1/events").Single(e => (string)e["type"]! == "identify");
        ContractFiles.Same(new Dictionary<string, object?> { ["properties"] = new Dictionary<string, object?> { ["seats"] = 3L } }, identify["traits"]);
    }

    [Fact]
    public void the_properties_of_the_user_go_as_texts_numbers_and_booleans()
    {
        var c = Start(o => o.KeepProperties = ["plan", "seats", "big", "price", "rate", "ok", "tags", "nan"]);
        c.Identify("u1", new Traits { Properties = new { plan = DayOfWeek.Friday, seats = (short)3, big = 5UL, price = 1.5m, rate = 0.1f, ok = true, tags = new[] { 1 }, nan = double.NaN } });
        Assert.True(c.Flush(Wait));
        ContractFiles.Same(
            new Dictionary<string, object?> { ["plan"] = "Friday", ["seats"] = 3L, ["big"] = 5.0, ["price"] = 1.5, ["rate"] = 0.1, ["ok"] = true },
            ((Map)Assert.Single(Ingest.Items("/v1/events"))["traits"]!)["properties"]);
    }

    [Fact]
    public async Task the_device_and_the_route_of_the_request()
    {
        Ingest.Rules = [Toggle("phone", [new Dictionary<string, object?>
        {
            ["who"] = new Dictionary<string, object?> { ["kind"] = "device", ["value"] = "mobile" },
            ["percent"] = 100L,
            ["split"] = new Dictionary<string, object?> { ["on"] = 100L },
        }])];
        var c = Start();
        Assert.True(c.Ready(Wait));
        string? route = "/orders/{id}";
        using var later = new ManualResetEventSlim();
        Task task;
        using (c.Request("Mozilla/5.0 (iPhone; CPU iPhone OS 18_2 like Mac OS X) Mobile/15E148", () => route))
        {
            Assert.True(c.Flag("phone", false));
            c.Track("viewed", null);
            task = Task.Run(() =>
            {
                later.Wait();
                c.Track("later", null);
            }, TestContext.Current.CancellationToken);
            using (c.WithUser("u1", new Traits { Device = "app" })) Assert.False(c.Flag("phone", false));
            c.Track("last", null);
        }
        // the request ended, and its context went to another one
        route = "/other";
        later.Set();
        await task;
        c.Track("outside", null);
        Assert.True(c.Flush(Wait));
        var events = Ingest.Items("/v1/events").Where(e => (string)e["type"]! == "event").ToDictionary(e => (string)e["name"]!, e => e.GetValueOrDefault("path"));
        Assert.Equal(("/orders/{id}", "/orders/{id}", null), (events["viewed"], events["last"], events["outside"]));
        Assert.Equal("/orders/{id}", events["later"]);
    }
}

/// <summary>What an error says, once, and what never goes with it.</summary>
public class WhatAnErrorSays : ClientBase
{
    private static readonly TimeSpan Wait = TimeSpan.FromSeconds(5);

    private static List<Map> Values(Map evt) => [.. ((IReadOnlyList<object?>)((Map)evt["exception"]!)["values"]!).Cast<Map>()];

    private Map Only() => Assert.Single(Ingest.Events());

    [Fact]
    public void the_same_error_goes_once_and_answers_the_same_id()
    {
        var c = Start();
        var error = new InvalidOperationException("x");
        var id = c.CaptureError(error, null);
        Assert.NotNull(id);
        Assert.Equal(id, c.CaptureUnhandled(error, "aspnetcore"));
        Assert.NotEqual(id, c.CaptureError(new InvalidOperationException("x"), null));
        Assert.True(c.Flush(Wait));
        Assert.Equal(2, Ingest.Events().Count);
    }

    [Fact]
    public void an_ignored_error_does_not_go()
    {
        var c = Start(o =>
        {
            o.IgnoreErrors = ["OperationCanceledException: "];
            o.IgnoreErrorPatterns = [new("^Timeout after")];
        });
        Assert.Null(c.CaptureError(new OperationCanceledException("the user left"), null));
        Assert.Null(c.CaptureUnhandled(new InvalidOperationException("Timeout after 3 s"), "x"));
        Assert.NotNull(c.CaptureError(new InvalidOperationException("other", new OperationCanceledException()), null));
        Assert.True(c.Flush(Wait));
        Only();
    }

    [Fact]
    public void capturing_nothing_says_so()
    {
        var c = Start();
        Assert.NotNull(c.CaptureError(null, new { order = 7 }));
        Assert.True(c.Flush(Wait));
        Assert.Equal(("Error", "No error was given (null)"), (Values(Only())[0]["type"], Values(Only())[0]["value"]));
    }

    [Fact]
    public void a_group_goes_with_the_errors_inside_once_each()
    {
        var c = Start();
        var first = new InvalidOperationException("first", new TimeoutException("why"));
        c.CaptureError(new AggregateException("all failed", first, new InvalidOperationException("second")), null);
        Assert.True(c.Flush(Wait));
        Assert.Equal(["why", "second", "first", "all failed (first) (second)"], Values(Only()).Select(v => (string)v["value"]!));
    }

    [Fact]
    public async Task the_code_of_the_connection_goes()
    {
        var c = Start();
        using var http = new HttpClient();
        try
        {
            await http.GetAsync(new Uri("http://127.0.0.1:1/"), TestContext.Current.CancellationToken);
        }
        catch (HttpRequestException error)
        {
            c.CaptureError(error, null);
        }
        Assert.True(c.Flush(Wait));
        var extra = (Map)Only()["extra"]!;
        Assert.Equal("ConnectionError", extra["error.code"]);
        Assert.Equal((long)new SocketException((int)SocketError.ConnectionRefused).NativeErrorCode, extra["error.errno"]);
    }

    [Fact]
    public void a_name_that_does_not_resolve_has_a_code_and_no_errno()
    {
        var details = ErrorDetails.Of(new SocketException((int)SocketError.HostNotFound));
        Assert.Equal("HostNotFound", details["code"]);
        Assert.Equal(OperatingSystem.IsWindows(), details.ContainsKey("errno"));
    }

    private sealed class OddDriverException : Exception
    {
        public DayOfWeek Code => DayOfWeek.Friday;
        public string Errno => throw new InvalidOperationException("no");
        public double Port => double.NaN;
        public System.Net.HttpStatusCode Status => System.Net.HttpStatusCode.NotFound;
        public object Table => new List<int> { 1 };
        public string Constraint => new('c', 300);
    }

    [Fact]
    public void a_detail_is_a_text_or_a_number_and_a_property_that_throws_is_left_out()
    {
        var details = ErrorDetails.Of(new OddDriverException());
        Assert.Equal(["code", "constraint", "status"], details.Keys.Order(StringComparer.Ordinal));
        Assert.Equal(("Friday", 404L), (details["code"], details["status"]));
        Assert.True(((string)details["constraint"]!).Length <= 201);
    }

    /// <summary>The shape of Npgsql's PostgresException.</summary>
    private sealed class PostgresException() : DbException("23505: duplicate key value violates unique constraint \"users_email_key\"\n\nDETAIL: Key (email)=(ana@example.com) already exists.\nand more of ana@example.com")
    {
        public override string SqlState => "23505";
        public string ConstraintName => "users_email_key";
        public string TableName => "users";
        public string SchemaName => "public";
        public string? ColumnName => null;
        public string Severity => "ERROR";
        public string Detail => "Key (email)=(ana@example.com) already exists.";
        public int Position => 7;
    }

    [Fact]
    public void the_drivers_code_and_names_go_and_the_values_of_the_row_never()
    {
        var c = Start();
        Exception? thrown = null;
        try
        {
            try
            {
                throw new PostgresException();
            }
            catch (PostgresException inner)
            {
                throw new InvalidOperationException("An error occurred while saving", inner);
            }
        }
        catch (InvalidOperationException error)
        {
            thrown = error;
        }
        c.CaptureError(thrown, null);
        c.Write("error", "failed", thrown);
        c.FromLogger("error", "An exception occurred:\n" + thrown, null, "ef", thrown);
        Assert.True(c.Flush(Wait));
        var extra = (Map)Only()["extra"]!;
        ContractFiles.Same(
            new Dictionary<string, object?>
            {
                ["error.code"] = "23505",
                ["error.severity"] = "ERROR",
                ["error.schema"] = "public",
                ["error.table"] = "users",
                ["error.constraint"] = "users_email_key",
            },
            extra);
        Assert.Equal("23505: duplicate key value violates unique constraint \"users_email_key\"", Values(Only())[0]["value"]);
        var logs = Ingest.Items("/v1/logs");
        var cause = (Map)((Map)logs[0]["error"]!)["cause"]!;
        Assert.Equal(("23505", "users_email_key"), (cause["code"], cause["constraint"]));
        Assert.Contains("   at FitaSh.Tests", (string)logs[1]["message"]!);
        Assert.DoesNotContain("ana@", string.Concat(Ingest.All().Select(r => r.Body)));
    }
}

/// <summary>The logs a client sends or holds back.</summary>
public class LogRules : ClientBase
{
    private static readonly TimeSpan Wait = TimeSpan.FromSeconds(5);

    [Fact]
    public void a_flood_is_capped_said_and_does_not_bury_the_warnings()
    {
        var c = Start(o => o.Burst = new BurstOptions { Max = 3, Period = TimeSpan.FromMinutes(1) });
        for (var n = 0; n < 10; n++) c.Write("info", "i" + n, null);
        c.Write("warn", "w", null);
        Assert.True(c.Flush(Wait));
        var logs = Ingest.Items("/v1/logs");
        Assert.Equal(["i0", "i1", "i2", "w", "fita: 7 logs dropped by the burst cap"], logs.Select(l => (string)l["message"]!));
        Assert.Equal((7L, "warn", "checkout"), (logs[^1]["fita.dropped"], logs[^1]["level"], logs[^1]["service"]));
        Assert.Contains("7 logs dropped by the burst cap", Warnings);
    }

    [Fact]
    public void max_zero_turns_the_cap_off()
    {
        var c = Start(o => o.Burst.Max = 0);
        for (var n = 0; n < 10_050; n++) c.Write("info", "x", null);
        Assert.True(c.Flush(Wait));
        Assert.Equal(10_050, Ingest.Items("/v1/logs").Count);
    }

    [Fact]
    public void a_json_line_from_a_logger_becomes_a_log_with_its_own_level_and_fields()
    {
        var c = Start(o => o.LogLevel = "warn");
        c.FromLogger("info", "{\"level\":50,\"msg\":\"charge failed\",\"gateway\":\"pix\",\"password\":\"x\"}", [new("scope", 1)], "app", null);
        c.FromLogger("error", "{\"level\":\"debug\",\"msg\":\"noise\"}", null, "app", null);
        c.FromLogger("error", "{not json}", null, "app", null);
        Assert.True(c.Flush(Wait));
        var logs = Ingest.Items("/v1/logs");
        Assert.Equal(["charge failed", "{not json}"], logs.Select(l => (string)l["message"]!));
        Assert.Equal(("error", "pix", "[redacted]", 1L, "app"), (logs[0]["level"], logs[0]["gateway"], logs[0]["password"], logs[0]["scope"], logs[0]["logger"]));
    }

    [Fact]
    public void an_iloggers_object_hole_is_redacted_in_the_text_too()
    {
        var c = Start();
        c.FromLogger("info", "login { Password = abc }", [new("@Login", new { password = "abc" })], "app", null, "login {@Login}", false);
        Assert.True(c.Flush(Wait));
        Assert.Equal("login {\"password\":\"[redacted]\"}", Ingest.Items("/v1/logs")[0]["message"]);
    }

    [Theory]
    [InlineData("60", "error"), InlineData("50", "error"), InlineData("40", "warn"), InlineData("30", "info"), InlineData("20", "debug"), InlineData("\"WARNING\"", "warn"), InlineData("\"odd\"", "info")]
    public void the_level_of_a_json_line_is_a_name_or_pinos_number(string level, string expected)
    {
        var c = Start(o => o.LogLevel = "debug");
        c.FromLogger("info", "{\"level\":" + level + ",\"msg\":\"m\"}", null, "app", null);
        Assert.True(c.Flush(Wait));
        Assert.Equal(expected, Assert.Single(Ingest.Items("/v1/logs"))["level"]);
    }

    [Fact]
    public void in_development_a_heartbeat_is_only_written()
    {
        var c = Start(o => o.Env = "development");
        c.Heartbeat("nightly", HeartbeatStatus.Ok, null);
        Assert.True(c.Flush(Wait));
        Assert.Contains("(development, not sent) check-in nightly", Warnings);
        Assert.Empty(Ingest.At("/api/1/envelope/"));
    }

    [Fact]
    public void the_address_of_a_call_is_cleaned_in_the_old_attributes_too()
    {
        var attributes = new Dictionary<string, object?> { ["net.peer.name"] = "api.telegram.org", ["http.target"] = "/bot123:AAsecret/sendMessage?x=1" };
        Address.CleanCall(attributes);
        Assert.DoesNotContain("AAsecret", (string)attributes["http.target"]!);
        Assert.EndsWith("?x=1", (string)attributes["http.target"]!);
    }

    [Fact]
    public void a_query_among_the_fields_is_not_run()
    {
        var ran = false;
        var query = new[] { 1 }.AsQueryable().Where(n => Ran(ref ran, n));
        var c = Start();
        c.Write("info", "x", new { query });
        Assert.True(c.Flush(Wait));
        Assert.False(ran);
        Assert.Equal("[query]", Ingest.Items("/v1/logs")[0]["query"]);
    }

    private static bool Ran(ref bool ran, int n) => (ran = true) && n > 0;

    [Fact]
    public void a_call_before_init_warns_once_and_no_release_warns()
    {
        using var stderr = new StringWriter();
        var c = new Client(stderr, name => null);
        c.Early("Info");
        c.Early("Flag");
        Assert.Equal(1, stderr.ToString().Split("was used before Fita.Init").Length - 1);
        Start(o => o.Release = null);
        Assert.Contains("no release: set FITA_RELEASE", Warnings);
        using var quiet = new StringWriter();
        new Client(quiet, name => name == "FITA_ENABLED" ? "false" : null).Early("Info");
        Assert.Equal("", quiet.ToString());
    }

    [Theory]
    [InlineData(0.2, 1), InlineData(7200, 3600), InlineData(-5, 1), InlineData(60, 60)]
    public void the_flags_interval_stays_between_a_second_and_an_hour(double given, double used)
    {
        using var stderr = new StringWriter();
        var c = new ConfigReader(_ => null, new Guard(stderr), ConfigReader.ShortestFlagsInterval)
            .Read(new FitaOptions { Key = TestKey, Release = "r", FlagsInterval = TimeSpan.FromSeconds(given) })!;
        Assert.Equal(TimeSpan.FromSeconds(used), c.FlagsInterval);
        Assert.Equal(given != used, stderr.ToString().Contains("FlagsInterval goes from 1 s to 1 h", StringComparison.Ordinal));
    }

    [Fact]
    public void each_option_with_a_wrong_value_warns_and_the_default_applies()
    {
        Environment["FITA_TRACE_ROUTINE"] = "maybe";
        var c = Start(o => o.Burst = new BurstOptions { Max = -1 });
        Assert.Equal((10_000, TimeSpan.FromSeconds(5)), c.Current!.Burst);
        Assert.Contains("Burst takes a maximum", Warnings);
        Assert.Contains("FITA_TRACE_ROUTINE is neither true nor false", Warnings);
        Assert.NotEmpty(c.Current.IgnorePaths);
    }
}

/// <summary>Every flag at once, and the page that receives them.</summary>
public class AllFlags : ClientBase
{
    private static readonly TimeSpan Wait = TimeSpan.FromSeconds(5);

    private static Dictionary<string, object?> With(Dictionary<string, object?> flag, string name, object? value)
    {
        flag[name] = value;
        return flag;
    }

    [Fact]
    public void all_and_the_browsers_without_counting_the_exposure()
    {
        Ingest.Rules = [With(Toggle("a", [Everyone]), "client_side", true), With(Toggle("b", []), "client_side", false)];
        var c = Start();
        Assert.True(c.Ready(Wait));
        using (c.WithUser("u1"))
        {
            Assert.Equal([("a", new FlagDecision("on", "true")), ("b", new FlagDecision("off", "false"))], c.Flags(false).Select(f => (f.Key, f.Value)));
            Assert.Equal(["a"], c.Flags(true).Keys);
        }
        Assert.True(c.Flush(Wait));
        Assert.Empty(Ingest.Items("/v1/events"));
    }

    [Fact]
    public void a_fita_that_does_not_say_which_are_the_browsers_gives_none()
    {
        Ingest.Rules = [Toggle("a", [Everyone])];
        var c = Start();
        Assert.True(c.Ready(Wait));
        Assert.Empty(c.Flags(true));
        Assert.Contains("GetBrowserFlags gives none", Warnings);
    }

    [Fact]
    public void the_json_of_a_page_cannot_close_its_tag()
    {
        var flags = new Dictionary<string, FlagDecision> { ["a"] = new("on", "</script><!-- &\u2028") };
        Assert.Equal("{\"a\":{\"variant\":\"on\",\"value\":\"\\u003c/script\\u003e\\u003c!-- \\u0026\\u2028\"}}", Fita.ToHtmlJson(flags));
        Assert.Equal("[1,true,null,\"x\",0.5]", Fita.ToHtmlJson(new object?[] { 1, true, new Uri("http://x"), "x", 0.5m }));
        Assert.Equal("null", Fita.ToHtmlJson(Enumerable.Range(0, 2).Select(int (_) => throw new InvalidOperationException("x"))));
        var itself = new List<object?>();
        itself.Add(itself);
        Assert.StartsWith("[[", Fita.ToHtmlJson(itself));
    }

    [Fact]
    public void rules_in_a_format_the_sdk_does_not_know_keep_the_last_ones_and_ask_again_without_the_etag()
    {
        Ingest.Rules = [Toggle("a", [Everyone])];
        var c = Start(o => o.FlagsInterval = TimeSpan.FromMilliseconds(30));
        Assert.True(c.Ready(Wait));
        Ingest.Bodies["/v1/flags/rules"] = "{\"schema\":2,\"flags\":[]}";
        var before = Ingest.At("/v1/flags/rules").Count;
        var asked = Ingest.WaitFor("/v1/flags/rules", before + 3);
        Assert.True(c.Flag("a", false));
        Assert.Contains("a format this version of the SDK does not know", Warnings);
        Assert.Equal("\"v1\"", asked[^1].Headers["if-none-match"]);
    }

    [Fact]
    public void for_a_cohort_the_exposure_waits_for_fitas_answer_and_each_variant_counts_once()
    {
        Ingest.Rules = [Toggle("vip", [new Dictionary<string, object?>
        {
            ["who"] = new Dictionary<string, object?> { ["kind"] = "cohort", ["value"] = "vip" },
            ["percent"] = 100L,
            ["split"] = new Dictionary<string, object?> { ["on"] = 100L },
        }])];
        Ingest.Bodies["/v1/flags"] = "{\"flags\":{\"vip\":{\"variant\":\"on\",\"value\":\"true\"}}}";
        var c = Start();
        Assert.True(c.Ready(Wait));
        using (c.WithUser("u1"))
        {
            Assert.False(c.Flag("vip", true));
            var deadline = DateTime.UtcNow + Wait;
            while (!c.Flag("vip", false) && DateTime.UtcNow < deadline) Thread.Sleep(5);
            c.Flag("vip", false);
        }
        Assert.True(c.Flush(Wait));
        var exposure = Assert.Single(Ingest.Items("/v1/events"));
        Assert.Equal("on", exposure["variant"]);
    }
}
