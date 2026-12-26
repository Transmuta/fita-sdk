using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using Xunit;

namespace FitaSh.Tests;

public abstract class ClientBase : IDisposable
{
    public const string TestKey = "fita_br_sec_test1234567890";
    protected readonly FakeIngest Ingest = new();
    protected readonly StringWriter Stderr = new();
    protected readonly Dictionary<string, string> Environment = [];
    private protected Client? C;

    public static Dictionary<string, object?> Toggle(string key, List<object?> rules, bool on = true) => new()
    {
        ["key"] = key,
        ["kind"] = "toggle",
        ["variants"] = new List<object?>
        {
            new Dictionary<string, object?> { ["key"] = "off", ["value"] = "false" },
            new Dictionary<string, object?> { ["key"] = "on", ["value"] = "true" },
        },
        ["fallback"] = "off",
        ["on"] = on,
        ["rules"] = rules,
        ["rest"] = "off",
    };

    public static Dictionary<string, object?> Everyone => new()
    {
        ["who"] = new Dictionary<string, object?> { ["kind"] = "everyone" },
        ["percent"] = 100L,
        ["split"] = new Dictionary<string, object?> { ["on"] = 100L },
    };

    private protected Client Start(Action<FitaOptions>? configure = null)
    {
        C = new Client(TextWriter.Synchronized(Stderr), name => Environment.GetValueOrDefault(name), shortestFlagsInterval: TimeSpan.FromMilliseconds(1));
        var options = new FitaOptions
        {
            Key = TestKey,
            Host = Ingest.Url,
            Service = "checkout",
            Release = "r1",
            CaptureUnhandled = false,
            FlushOnExit = false,
        };
        configure?.Invoke(options);
        C.Init(options);
        return C;
    }

    protected string Warnings => Stderr.ToString();

    public void Dispose()
    {
        C?.Close(TimeSpan.FromMilliseconds(500));
        Ingest.Dispose();
        GC.SuppressFinalize(this);
    }
}

public class Logs : ClientBase
{
    [Fact]
    public void go_in_batches_with_the_key_in_the_header_and_never_in_the_url()
    {
        var c = Start();
        c.Write("info", "first", new Fields { ["order"] = 1 });
        c.Write("warn", "second", new { order = 2 });
        Assert.True(c.Flush(TimeSpan.FromSeconds(2)));
        var req = Assert.Single(Ingest.WaitFor("/v1/logs"));
        Assert.Equal("Bearer " + TestKey, req.Headers["authorization"]);
        Assert.Equal("fita-sh-dotnet/" + Fita.Version, req.Headers["user-agent"]);
        Assert.StartsWith("application/json", req.Headers["content-type"]);
        Assert.DoesNotContain(TestKey, req.Path + req.Query);
        var logs = Ingest.Items("/v1/logs");
        Assert.Equal(2, logs.Count);
        Assert.Equal("first", logs[0]["message"]);
        Assert.Equal("info", logs[0]["level"]);
        Assert.Equal(1L, logs[0]["order"]);
        Assert.Equal("checkout", logs[0]["service"]);
        Assert.Equal("production", logs[0]["env"]);
        Assert.Matches(@"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$", (string)logs[0]["dt"]!);
        Assert.Equal("warn", logs[1]["level"]);
        Assert.Equal(2L, logs[1]["order"]);
    }

    [Fact]
    public void password_and_cpf_do_not_leave_even_if_before_send_puts_them_back()
    {
        var c = Start(o => o.BeforeSend = item =>
        {
            item.Data["password"] = "put back";
            item.Data["note"] = "cpf 529.982.247-25";
            return item;
        });
        c.Write("info", "charging", new { password = "x", cpf = "529.982.247-25", token = "t" });
        c.Flush(TimeSpan.FromSeconds(2));
        var log = Assert.Single(Ingest.Items("/v1/logs"));
        Assert.Equal("[redacted]", log["password"]);
        Assert.Equal("[redacted]", log["cpf"]);
        Assert.Equal("[redacted]", log["token"]);
        Assert.Equal("cpf [redacted]", log["note"]);
        Assert.DoesNotContain("529", Ingest.At("/v1/logs")[0].Body);
    }

    [Fact]
    public void a_broken_emoji_does_not_take_the_rest_of_the_batch_with_it()
    {
        const string half = "hi \ud83d";
        var long_id = new string('i', 63) + "😀" + new string('i', 63) + "😀";
        var c = Start(o =>
        {
            o.Service = "shop \ud83d";
            o.Metrics = "app";
        });
        var fields = new Fields { [half] = half };
        c.Write("info", "good", null);
        c.Write("info", half, fields);
        c.Write("info", new string('a', Redact.MaxString - 1) + "😀", null);
        c.Track("purchased", new { order = 1 });
        using (c.WithUser(long_id)) c.Track(new string('a', 199) + "😀", fields);
        c.CaptureError(new InvalidOperationException(half), fields);
        c.Metric("queue " + half, 1, fields, null, null);
        Assert.True(c.Flush(TimeSpan.FromSeconds(3)));
        Assert.All(Ingest.All(), r => Assert.DoesNotContain("\\ud", r.Body));
        // nothing was lost on the way: in the cut, the emoji leaves whole, and does not become U+FFFD
        var logs = Ingest.Items("/v1/logs");
        Assert.Equal(["good", "hi \ufffd", new string('a', Redact.MaxString - 1) + "…"], logs.Select(l => (string)l["message"]!));
        Assert.Equal("hi \ufffd", logs[1]["hi \ufffd"]);
        Assert.Equal("shop \ufffd", logs[0]["service"]);
        var cut = Ingest.Items("/v1/events")[1];
        Assert.Equal(new string('a', 199), cut["name"]);
        Assert.Equal(new string('i', 63), cut["visitor_id"]);
        Assert.Equal(new string('i', 63) + "😀" + new string('i', 63), cut["person_id"]);
        var values = (IReadOnlyList<object?>)((IReadOnlyDictionary<string, object?>)Assert.Single(Ingest.Events())["exception"]!)["values"]!;
        Assert.Equal("hi \ufffd", ((IReadOnlyDictionary<string, object?>)values[0]!)["value"]);
        var point = Assert.Single(Ingest.Points());
        Assert.Equal("queue hi \ufffd", point.Name);
        Assert.Equal(new Dictionary<string, string> { ["hi \ufffd"] = "hi \ufffd" }, point.Labels);
    }

    [Fact]
    public void before_send_can_drop_and_a_failing_one_is_skipped()
    {
        var c = Start(o => o.BeforeSend = item => (string?)item.Data["message"] switch
        {
            "out" => null,
            "breaks" => throw new InvalidOperationException("app defect"),
            _ => item,
        });
        c.Write("info", "out", null);
        c.Write("info", "breaks", null);
        c.Write("info", "stays", null);
        c.Flush(TimeSpan.FromSeconds(2));
        Assert.Equal(["breaks", "stays"], Ingest.Items("/v1/logs").Select(l => (string)l["message"]!));
        Assert.Contains("BeforeSend threw an error", Warnings);
    }

    [Fact]
    public void the_minimum_level_comes_from_the_environment_before_the_code()
    {
        Environment["FITA_LOG_LEVEL"] = "warn";
        var c = Start(o => o.LogLevel = "debug");
        c.Write("debug", "no", null);
        c.Write("info", "no", null);
        c.Write("error", "yes", null);
        c.Flush(TimeSpan.FromSeconds(2));
        Assert.Equal(["yes"], Ingest.Items("/v1/logs").Select(l => (string)l["message"]!));
    }

    [Fact]
    public void the_environment_wins_over_the_code()
    {
        Environment["FITA_SERVICE"] = "from-environment";
        Environment["FITA_ENV"] = "staging";
        Environment["FITA_RELEASE"] = "abc123";
        var c = Start(o =>
        {
            o.Service = "from-code";
            o.Env = "production";
            o.Release = "zzz";
        });
        c.Write("info", "hi", null);
        c.Flush(TimeSpan.FromSeconds(2));
        var log = Assert.Single(Ingest.Items("/v1/logs"));
        Assert.Equal(("from-environment", "staging", "abc123"), ((string)log["service"]!, (string)log["env"]!, (string)log["release"]!));
    }

    [Fact]
    public void fields_that_cannot_be_read_never_break_the_app()
    {
        var c = Start();
        var cycle = new Dictionary<string, object?>();
        cycle["me"] = cycle;
        c.Write("info", "strange", new Fields { ["cycle"] = cycle, ["throws"] = new Throws(), ["fn"] = (Func<int>)(() => 1), ["bytes"] = new byte[] { 1, 2 } });
        c.Flush(TimeSpan.FromSeconds(2));
        var log = Assert.Single(Ingest.Items("/v1/logs"));
        Assert.Equal("[circular]", ((IReadOnlyDictionary<string, object?>)log["cycle"]!)["me"]);
        Assert.Equal("[unreadable]", log["throws"]);
        Assert.False(log.ContainsKey("fn"));
        Assert.Equal("[2 bytes]", log["bytes"]);
    }

    private sealed class Throws
    {
        public string Value => throw new InvalidOperationException("cannot be read");
    }

    [Fact]
    public void a_record_goes_by_its_properties_and_never_by_the_text_that_shows_the_password()
    {
        var c = Start();
        c.Write("info", "person", new { customer = new Customer("Ana", "secret-123") });
        c.Flush(TimeSpan.FromSeconds(2));
        var body = Ingest.At("/v1/logs")[0].Body;
        Assert.DoesNotContain("secret-123", body);
        var log = Assert.Single(Ingest.Items("/v1/logs"));
        Assert.Equal("[redacted]", ((IReadOnlyDictionary<string, object?>)log["customer"]!)["Password"]);
    }

    public sealed record Customer(string Name, string Password);

    [Fact]
    public void in_development_nothing_is_sent_and_it_goes_to_stderr()
    {
        Environment["FITA_ENV"] = "development";
        var c = Start();
        c.Write("info", "local", new { password = "x" });
        c.Flush(TimeSpan.FromSeconds(1));
        Assert.Empty(Ingest.At("/v1/logs"));
        Assert.Contains("(development, not sent) log", Warnings);
        Assert.DoesNotContain("\"password\":\"x\"", Warnings);
        Assert.False(c.Ready(TimeSpan.FromMilliseconds(10)));
    }
}

public class Starting : ClientBase
{
    [Theory]
    [InlineData(null, "no key")]
    [InlineData("fita_br_api_abc12345", "the public API key does not send data")]
    [InlineData("sk_live_x", "is not in Fita's format")]
    public void without_a_usable_key_it_stays_off_and_warns_once(string? key, string warning)
    {
        var c = Start(o => o.Key = key);
        c.Write("info", "nothing", null);
        c.Write("info", "nothing", null);
        c.Flush(TimeSpan.FromMilliseconds(200));
        Assert.Empty(Ingest.All());
        Assert.Single(Regex.Matches(Warnings, Regex.Escape(warning)));
    }

    [Fact]
    public void http_outside_this_machine_is_refused()
    {
        var c = Start(o => o.Host = "http://collector.example");
        c.Write("info", "nothing", null);
        Assert.Contains("the host must use HTTPS", Warnings);
        Assert.Equal(0, c.Pending);
    }

    [Fact]
    public void fita_enabled_false_turns_it_off()
    {
        Environment["FITA_ENABLED"] = "false";
        var c = Start();
        c.Write("info", "nothing", null);
        c.Flush(TimeSpan.FromMilliseconds(200));
        Assert.Empty(Ingest.All());
        Assert.Equal("", Warnings);
    }

    [Fact]
    public void an_allow_that_releases_a_credential_warns()
    {
        var c = Start(o => o.Redact.Allow = ["password", "cpf"]);
        c.Write("info", "x", new { password = "p", cpf = "1" });
        c.Flush(TimeSpan.FromSeconds(2));
        var log = Assert.Single(Ingest.Items("/v1/logs"));
        Assert.Equal(("p", "1"), (log["password"], log["cpf"]));
        Assert.Contains("Redact.Allow lets password through: the value goes to Fita in the clear.", Warnings);
    }

    [Fact]
    public void calls_before_init_and_after_close_do_nothing_and_never_throw()
    {
        var c = new Client(TextWriter.Null, _ => null);
        c.Write("info", "before", null);
        Assert.Null(c.CaptureError(new InvalidOperationException("x"), null));
        Assert.True(c.Flag("x", true));
        Assert.Equal("b", c.Variant("x", "b"));
        Assert.False(c.Ready(TimeSpan.Zero));
        using (c.WithUser("u1")) c.Track("e", null);
        Assert.True(c.Close(TimeSpan.Zero));
        c.Write("info", "after", null);
    }
}

public class Transport : ClientBase
{
    [Fact]
    public void a_5xx_is_tried_again_respecting_retry_after()
    {
        Ingest.Status["/v1/logs"] = 503;
        Ingest.ResponseHeaders["/v1/logs"] = new() { ["Retry-After"] = "1" };
        var c = Start();
        c.Write("info", "again", null);
        Ingest.WaitFor("/v1/logs");
        Ingest.Status.TryRemove("/v1/logs", out _);
        Assert.True(c.Flush(TimeSpan.FromSeconds(4)));
        var tries = Ingest.At("/v1/logs");
        Assert.True(tries.Count >= 2);
        Assert.Equal(tries[0].Body, tries[^1].Body);
    }

    [Fact]
    public void a_4xx_is_dropped_with_one_warning_and_not_repeated()
    {
        Ingest.Status["/v1/logs"] = 401;
        var c = Start();
        c.Write("info", "rejected", null);
        Assert.True(c.Flush(TimeSpan.FromSeconds(2)));
        c.Write("info", "rejected again", null);
        Assert.True(c.Flush(TimeSpan.FromSeconds(2)));
        Assert.Equal(2, Ingest.At("/v1/logs").Count);
        Assert.Single(Regex.Matches(Warnings, "the key was rejected"));
    }

    [Fact]
    public void a_redirect_is_not_followed_and_counts_as_a_refusal()
    {
        using var other = new FakeIngest();
        Ingest.Status["/v1/logs"] = 307;
        Ingest.ResponseHeaders["/v1/logs"] = new() { ["Location"] = other.Url + "/v1/logs" };
        var c = Start();
        c.Write("info", "where to?", null);
        Assert.True(c.Flush(TimeSpan.FromSeconds(2)));
        Thread.Sleep(200);
        Assert.Empty(other.All());
        Assert.Single(Ingest.At("/v1/logs"));
        Assert.Contains("redirect", Warnings);
    }

    [Fact]
    public void a_big_batch_goes_compressed()
    {
        var c = Start();
        for (var i = 0; i < 50; i++) c.Write("info", "line " + i + new string('x', 100), null);
        c.Flush(TimeSpan.FromSeconds(2));
        var req = Ingest.WaitFor("/v1/logs")[0];
        Assert.Equal("gzip", req.Headers["content-encoding"]);
        Assert.Equal(50, Ingest.Items("/v1/logs").Count);
    }

    [Fact]
    public void the_full_queue_drops_debug_first_and_the_error_last()
    {
        Ingest.Status["/v1/logs"] = 503;
        var c = Start(o =>
        {
            o.BufferBytes = 4000;
            o.LogLevel = "debug";
        });
        for (var i = 0; i < 10; i++) c.Write("error", "error " + i + new string('e', 100), null);
        for (var i = 0; i < 40; i++) c.Write("debug", "debug " + i + new string('d', 100), null);
        Ingest.Status.TryRemove("/v1/logs", out _);
        c.Flush(TimeSpan.FromSeconds(5));
        var logs = Ingest.Items("/v1/logs").Select(l => (string)l["message"]!).Distinct().ToList();
        Assert.Equal(10, logs.Count(m => m.StartsWith("error", StringComparison.Ordinal)));
        Assert.True(logs.Count(m => m.StartsWith("debug", StringComparison.Ordinal)) < 40);
        Assert.Contains("the logs queue is full", Warnings);
    }
}

public class ErrorEvents : ClientBase
{
    private static void Charge(string run)
    {
        try
        {
            throw new TimeoutException("database timeout");
        }
        catch (TimeoutException cause)
        {
            throw new InvalidOperationException("gateway down " + run, cause);
        }
    }

    [Fact]
    public void the_error_goes_in_the_sentry_envelope_with_the_chain_and_the_stack()
    {
        var c = Start();
        string? id = null;
        try
        {
            Charge("r1");
        }
        catch (InvalidOperationException e)
        {
            using (c.WithUser("u_1")) id = c.CaptureError(e, new { order = 88231, password = "x" });
        }
        Assert.Matches("^[0-9a-f]{32}$", id!);
        c.Flush(TimeSpan.FromSeconds(2));
        var req = Ingest.WaitFor("/api/1/envelope/")[0];
        Assert.Equal(
            "Sentry sentry_version=7, sentry_key=" + TestKey + ", sentry_client=fita-sh-dotnet/" + Fita.Version,
            req.Headers["x-sentry-auth"]);
        Assert.False(req.Headers.ContainsKey("authorization"));
        var lines = req.Body.Split('\n');
        var header = (IReadOnlyDictionary<string, object?>)Received.Parse(lines[0])!;
        Assert.Equal(id, header["event_id"]);
        var evt = Ingest.Events()[0];
        Assert.Equal(id, evt["event_id"]);
        Assert.Equal("csharp", evt["platform"]);
        Assert.Equal("production", evt["environment"]);
        var values = ((IReadOnlyList<object?>)((IReadOnlyDictionary<string, object?>)evt["exception"]!)["values"]!).Cast<IReadOnlyDictionary<string, object?>>().ToList();
        Assert.Equal(["System.TimeoutException", "System.InvalidOperationException"], values.Select(v => (string)v["type"]!));
        Assert.Equal("gateway down r1", values[^1]["value"]);
        ContractFiles.Same(new Dictionary<string, object?> { ["type"] = "generic", ["handled"] = true }, values[^1]["mechanism"]);
        var frames = ((IReadOnlyList<object?>)((IReadOnlyDictionary<string, object?>)values[^1]["stacktrace"]!)["frames"]!).Cast<IReadOnlyDictionary<string, object?>>().ToList();
        Assert.Equal("Charge", frames[^1]["function"]);
        Assert.Equal("FitaSh.Tests.ErrorEvents", frames[^1]["module"]);
        Assert.True(frames[^1].ContainsKey("lineno"));
        var extra = (IReadOnlyDictionary<string, object?>)evt["extra"]!;
        Assert.Equal(88231L, extra["order"]);
        Assert.Equal("[redacted]", extra["password"]);
        Assert.Equal("u_1", ((IReadOnlyDictionary<string, object?>)evt["user"]!)["id"]);
        Assert.Equal("checkout", ((IReadOnlyDictionary<string, object?>)evt["tags"]!)["service"]);
    }

    [Fact]
    public void the_stack_has_file_line_and_function_and_never_the_source_nor_values()
    {
        var secret = "value-that-must-not-leak";
        Exception? caught = null;
        try
        {
            ThrowWith(secret);
        }
        catch (Exception e)
        {
            caught = e;
        }
        var text = FitaSh.Errors.StackText(caught!);
        Assert.Contains("ThrowWith", text);
        Assert.Contains(":line ", text);
        Assert.DoesNotContain(secret, text);
        Assert.DoesNotContain("throw new", text);
        var json = Json.Write(FitaSh.Errors.ExceptionValues(caught!).Cast<object?>().ToList());
        Assert.DoesNotContain(secret, json);
    }

    private static void ThrowWith(string value)
    {
        _ = value.Length;
        throw new InvalidOperationException("broke");
    }

    [Fact]
    public async Task an_async_method_shows_by_its_name()
    {
        Exception? caught = null;
        try
        {
            await PayAsync();
        }
        catch (Exception e)
        {
            caught = e;
        }
        var frames = FitaSh.Errors.SentryFrames(caught!).Cast<IReadOnlyDictionary<string, object?>>().ToList();
        Assert.Contains(frames, f => (string?)f["function"] == "PayAsync" && (string?)f["module"] == "FitaSh.Tests.ErrorEvents");
    }

    private static async Task PayAsync()
    {
        await Task.Yield();
        throw new InvalidOperationException("in the async");
    }
}

public class FlagsAndPeople : ClientBase
{
    [Fact]
    public void flag_answers_the_fallback_before_the_rules_and_the_rule_after_ready()
    {
        Ingest.Rules = [Toggle("new-checkout", [Everyone]), Toggle("turned-off", [Everyone], on: false)];
        Ingest.Delay = TimeSpan.FromMilliseconds(200);
        var c = Start();
        Assert.False(c.Flag("new-checkout", false));
        Assert.True(c.Ready(TimeSpan.FromSeconds(5)));
        Assert.True(c.Flag("new-checkout", false));
        Assert.False(c.Flag("turned-off", true));
        Assert.True(c.Flag("does-not-exist", true));
        Assert.Equal("on", c.Variant("new-checkout", "x"));
        var req = Ingest.At("/v1/flags/rules")[0];
        Assert.Equal("env=production", req.Query);
        Assert.Equal("Bearer " + TestKey, req.Headers["authorization"]);
    }

    [Fact]
    public void the_rules_are_asked_again_with_if_none_match()
    {
        Ingest.Rules = [Toggle("a", [Everyone])];
        var c = Start(o => o.FlagsInterval = TimeSpan.FromMilliseconds(100));
        Assert.True(c.Ready(TimeSpan.FromSeconds(5)));
        var second = Ingest.WaitFor("/v1/flags/rules", 2)[1];
        Assert.Equal("\"v1\"", second.Headers["if-none-match"]);
        Assert.True(c.Flag("a", false));
    }

    [Fact]
    public void inside_with_user_the_variant_goes_in_every_log_error_and_the_exposure_once()
    {
        Ingest.Rules = [Toggle("new-checkout", [Everyone])];
        var c = Start();
        Assert.True(c.Ready(TimeSpan.FromSeconds(5)));
        using (c.WithUser("u_4932"))
        {
            Assert.True(c.Flag("new-checkout", false));
            Assert.True(c.Flag("new-checkout", false));
            c.Identify("u_4932", new Traits { Email = "ana@example.com", Company = "Shop X" });
            c.Track("purchased", new { revenue = 129.9, order = 88231 });
            c.Write("info", "charging", null);
            c.CaptureError(new InvalidOperationException("x"), null);
        }
        c.Write("info", "outside", null);
        c.Flush(TimeSpan.FromSeconds(2));
        var logs = Ingest.Items("/v1/logs");
        Assert.Equal("u_4932", logs[0]["user_id"]);
        Assert.Equal("on", logs[0]["flag.new-checkout"]);
        Assert.False(logs[1].ContainsKey("user_id"));
        var tags = (IReadOnlyDictionary<string, object?>)Ingest.Events()[0]["tags"]!;
        Assert.Equal("on", tags["flag.new-checkout"]);
        var user = (IReadOnlyDictionary<string, object?>)Ingest.Events()[0]["user"]!;
        Assert.Equal("ana@example.com", user["email"]);
        var events = Ingest.Items("/v1/events");
        var exposure = Assert.Single(events, e => (string?)e["type"] == "exposure");
        Assert.Equal(("new-checkout", "on", "u_4932", "u_4932", "server"), ((string)exposure["flag"]!, (string)exposure["variant"]!, (string)exposure["person_id"]!, (string)exposure["visitor_id"]!, (string)exposure["session_id"]!));
        var identify = Assert.Single(events, e => (string?)e["type"] == "identify");
        ContractFiles.Same(new Dictionary<string, object?> { ["email"] = "ana@example.com", ["company"] = "Shop X" }, identify["traits"]);
        var bought = Assert.Single(events, e => (string?)e["type"] == "event");
        Assert.Equal("purchased", bought["name"]);
        Assert.Equal(129.9, ((IReadOnlyDictionary<string, object?>)bought["properties"]!)["revenue"]);
        Assert.Equal("production", bought["env"]);
    }

    [Fact]
    public async Task with_user_flows_into_the_tasks_started_inside_and_not_out()
    {
        var c = Start();
        string? inside = null;
        using (c.WithUser("u_async"))
        {
            await Task.Run(() => c.Write("info", "in the task", null));
            inside = "ok";
        }
        await Task.Run(() => c.Write("info", "outside", null));
        c.Flush(TimeSpan.FromSeconds(2));
        var logs = Ingest.Items("/v1/logs");
        Assert.Equal("ok", inside);
        Assert.Equal("u_async", logs.Single(l => (string?)l["message"] == "in the task")["user_id"]);
        Assert.False(logs.Single(l => (string?)l["message"] == "outside").ContainsKey("user_id"));
    }

    private Client WithCohort()
    {
        Ingest.Rules = [Toggle("vip", [new Dictionary<string, object?>
        {
            ["who"] = new Dictionary<string, object?> { ["kind"] = "cohort", ["value"] = "vip" },
            ["percent"] = 100L,
            ["split"] = new Dictionary<string, object?> { ["on"] = 100L },
        }])];
        var c = Start(o => o.Metrics = "off");
        Assert.True(c.Ready(TimeSpan.FromSeconds(5)));
        return c;
    }

    private static void AskFor(Client c, string prefix, int people)
    {
        for (var i = 0; i < people; i++)
        {
            using (c.WithUser(prefix + i)) Assert.False(c.Flag("vip", true));
        }
    }

    [Fact]
    public void with_fita_not_answering_the_cohort_questions_hold_few_threads_and_none_of_the_apps()
    {
        var c = WithCohort();
        Ingest.Delay = TimeSpan.FromSeconds(8);
        AskFor(c, "u_", 300);
        Thread.Sleep(1500);
        // on the app's pool, each new user tied up a thread until the timeout
        Assert.InRange(Ingest.At("/v1/flags").Count, 1, 4);
    }

    [Fact]
    public void with_fita_down_the_cohort_questions_stop_for_a_while()
    {
        var c = WithCohort();
        Ingest.Status["/v1/flags"] = 500;
        AskFor(c, "a_", 1);
        Ingest.WaitFor("/v1/flags");
        Thread.Sleep(200);
        AskFor(c, "b_", 200);
        Thread.Sleep(200);
        Assert.Single(Ingest.At("/v1/flags"));
        Ingest.Status.TryRemove("/v1/flags", out _);
        Thread.Sleep(900);
        AskFor(c, "c_", 1);
        Ingest.WaitFor("/v1/flags", 2);
    }

    [Fact]
    public void the_cohort_rule_asks_the_api_and_decides_without_it_meanwhile()
    {
        var cohort = new Dictionary<string, object?>
        {
            ["who"] = new Dictionary<string, object?> { ["kind"] = "cohort", ["value"] = "vip" },
            ["percent"] = 100L,
            ["split"] = new Dictionary<string, object?> { ["on"] = 100L },
        };
        Ingest.Rules = [Toggle("vip", [cohort])];
        var c = Start();
        Assert.True(c.Ready(TimeSpan.FromSeconds(5)));
        using (c.WithUser("u_vip")) Assert.False(c.Flag("vip", false));
        var ask = Ingest.WaitFor("/v1/flags")[0];
        var body = (IReadOnlyDictionary<string, object?>)ask.Json()!;
        Assert.Equal("production", body["env"]);
        Assert.Equal("u_vip", ((IReadOnlyDictionary<string, object?>)body["context"]!)["id"]);
    }
}
