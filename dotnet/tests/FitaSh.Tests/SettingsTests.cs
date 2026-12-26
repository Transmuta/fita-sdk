using System;
using System.Linq;
using System.Reflection;
using System.Threading.Tasks;
using Xunit;

namespace FitaSh.Tests;

/// <summary>The region, the batch, sampling, the service that is found by itself, the log level and development.</summary>
public class Settings : ClientBase
{
    [Fact]
    public void the_end_of_the_process_does_not_wait_again_for_what_a_flush_already_waited_in_vain()
    {
        var c = Start(o => o.Metrics = "off");
        Assert.True(c.Ready(TimeSpan.FromSeconds(5)));
        Assert.Equal(ExitBudget.Whole, c.ExitLeft());
        Ingest.Delay = TimeSpan.FromSeconds(5);
        c.Write("info", "x", null);
        Assert.False(c.Flush(TimeSpan.FromSeconds(0.5)));
        Assert.InRange(c.ExitLeft(), TimeSpan.FromSeconds(0.5), TimeSpan.FromSeconds(1.6));
        Assert.False(c.Flush(TimeSpan.FromSeconds(1.6)));
        Assert.Equal(TimeSpan.Zero, c.ExitLeft());
    }

    [Fact]
    public void without_a_host_the_url_is_that_of_the_keys_region_and_a_different_region_only_warns()
    {
        var c = Start(o =>
        {
            o.Host = null;
            o.Region = "us";
        });
        Assert.Equal("https://in-br.fita.sh", c.Current!.Host);
        Assert.Contains("region us is not the key's (br): using the key's", Warnings);
    }

    [Fact]
    public void the_region_from_the_environment_is_checked_too_and_an_unknown_one_warns()
    {
        Environment["FITA_REGION"] = "xx";
        var c = Start(o => o.Region = "br");
        Assert.NotNull(c.Current);
        Assert.Contains("region \"xx\" does not exist (br, us or de)", Warnings);
    }

    [Fact]
    public void the_second_init_warns_and_the_first_configuration_stays()
    {
        var c = Start();
        c.Init(new FitaOptions { Key = TestKey, Service = "other" });
        Assert.Equal("checkout", c.Current!.Service);
        Assert.Contains("Fita.Init was called again; the first configuration stays.", Warnings);
    }

    [Fact]
    public void after_a_key_that_could_not_be_used_init_can_be_called_again()
    {
        var c = Start(o => o.Key = null);
        Assert.Null(c.Current);
        c.Init(new FitaOptions { Key = TestKey, Host = Ingest.Url, CaptureUnhandled = false, FlushOnExit = false });
        Assert.NotNull(c.Current);
    }

    [Fact]
    public void the_release_comes_from_the_provider_when_nobody_says_it()
    {
        Environment["GITHUB_SHA"] = "abc123";
        Assert.Equal("abc123", Start(o => o.Release = null).Current!.Release);
    }

    [Fact]
    public void a_sample_rate_from_the_environment_that_is_not_a_number_is_ignored()
    {
        Environment["FITA_SAMPLE_RATE"] = "half";
        Assert.Equal(0.3, Start(o => o.SampleRate = 0.3).Current!.SampleRate);
        Assert.Contains("FITA_SAMPLE_RATE \"half\" is not a number between 0 and 1: it is ignored.", Warnings);
    }

    [Fact]
    public void the_same_region_as_the_key_says_nothing()
    {
        var c = Start(o => o.Region = "BR");
        Assert.NotNull(c.Current);
        Assert.DoesNotContain("region", Warnings);
    }

    [Fact]
    public void the_batch_sends_when_it_reaches_the_maximum_number_of_items()
    {
        var c = Start(o =>
        {
            o.Batch.MaxItems = 2;
            o.Batch.Interval = TimeSpan.FromSeconds(30);
        });
        for (var i = 0; i < 4; i++) c.Write("info", "log " + i, null);
        // with 2 items the batch goes out without waiting for the 30 s
        var requests = Ingest.WaitFor("/v1/logs", 2, 3);
        Assert.Equal(2, requests.Count);
        Assert.All(requests, r => Assert.Equal(2, ((System.Collections.Generic.IReadOnlyList<object?>)r.Json()!).Count));
        Assert.DoesNotContain("Batch", Warnings);
    }

    [Theory]
    [InlineData(10_000, 500)]
    [InlineData(0, 1)]
    public void the_maximum_number_of_items_never_goes_over_the_default(int given, int used)
    {
        var c = Start(o => o.Batch.MaxItems = given);
        Assert.Equal(used, c.Current!.Batch.MaxItems);
        Assert.Contains("Batch is outside the limits (the maximum number of items goes from 1 to 500): using the limit.", Warnings);
    }

    [Fact]
    public void the_interval_and_the_bytes_stay_inside_the_limits()
    {
        var c = Start(o =>
        {
            o.Batch.Interval = TimeSpan.FromHours(2);
            o.Batch.MaxBytes = 50 * 1024 * 1024;
        });
        Assert.Equal(TimeSpan.FromSeconds(60), c.Current!.Batch.Interval);
        Assert.Equal(1024 * 1024, c.Current.Batch.MaxBytes);
        Assert.Contains("the interval goes from 0.1 s to 60 s; the maximum number of bytes goes from 1 KB to 1 MB", Warnings);
    }

    [Fact]
    public void a_tiny_interval_becomes_a_tenth_of_a_second()
    {
        var c = Start(o => o.Batch.Interval = TimeSpan.Zero);
        Assert.Equal(TimeSpan.FromMilliseconds(100), c.Current!.Batch.Interval);
    }

    [Fact]
    public void the_default_batch_is_one_second_500_items_and_1_mb()
    {
        var c = Start();
        Assert.Equal(new Batching(TimeSpan.FromSeconds(1), 500, 1024 * 1024), c.Current!.Batch);
    }

    [Fact]
    public void the_sample_rate_comes_from_init_and_fita_sample_rate_wins()
    {
        Assert.Equal(0.3, Start(o => o.SampleRate = 0.3).Current!.SampleRate);
        C!.Close(TimeSpan.Zero);
        Environment["FITA_SAMPLE_RATE"] = "0.5";
        Assert.Equal(0.5, Start(o => o.SampleRate = 0.3).Current!.SampleRate);
    }

    [Fact]
    public void a_sample_rate_out_of_range_becomes_the_limit_with_a_warning()
    {
        Assert.Equal(1.0, Start(o => o.SampleRate = 7).Current!.SampleRate);
        Assert.Contains("SampleRate goes from 0 to 1: using 1.", Warnings);
        C!.Close(TimeSpan.Zero);
        Assert.Null(Start().Current!.SampleRate);
    }

    [Fact]
    public void the_service_comes_from_otel_service_name_without_the_option()
    {
        Environment["OTEL_SERVICE_NAME"] = "from-otel";
        Assert.Equal("from-otel", Start(o => o.Service = null).Current!.Service);
        C!.Close(TimeSpan.Zero);
        Assert.Equal("from-code", Start(o => o.Service = "from-code").Current!.Service);
        C!.Close(TimeSpan.Zero);
        Environment["FITA_SERVICE"] = "from-environment";
        Assert.Equal("from-environment", Start(o => o.Service = "from-code").Current!.Service);
    }

    [Fact]
    public void without_anything_the_service_is_the_name_of_the_entry_assembly()
    {
        var entry = Assembly.GetEntryAssembly()!.GetName().Name;
        Assert.Equal(entry, Start(o => o.Service = null).Current!.Service);
    }

    [Theory]
    [InlineData("production", new[] { "info", "warn", "error" })]
    [InlineData("staging", new[] { "debug", "info", "warn", "error" })]
    public void the_log_level_is_info_in_production_and_debug_outside(string env, string[] sent)
    {
        var c = Start(o => o.Env = env);
        foreach (var level in new[] { "debug", "info", "warn", "error" }) c.Write(level, level, null);
        c.Flush(TimeSpan.FromSeconds(2));
        Assert.Equal(sent, Ingest.Items("/v1/logs").Select(l => (string)l["message"]!));
    }

    [Fact]
    public void an_unknown_log_level_warns_and_keeps_the_default()
    {
        var c = Start(o => o.LogLevel = "verbose");
        Assert.Equal(1, c.Current!.MinLevel);
        Assert.Contains("log level \"verbose\" does not exist", Warnings);
    }

    [Fact]
    public void development_writes_what_it_would_send_and_sends_nothing()
    {
        var c = Start(o => o.Env = "development");
        c.Write("debug", "here", new { order = 1, password = "x" });
        c.Track("purchased", new { revenue = 1.5 });
        c.CaptureError(new InvalidOperationException("broke"), null);
        c.Flush(TimeSpan.FromSeconds(1));
        Assert.Empty(Ingest.All());
        Assert.Contains("(development, not sent) log {", Warnings);
        Assert.Contains("\"message\":\"here\"", Warnings);
        Assert.Contains("(development, not sent) event {", Warnings);
        Assert.Contains("(development, not sent) error {", Warnings);
        Assert.DoesNotContain("\"password\":\"x\"", Warnings);
    }
}

/// <summary>The user the framework reports (HttpContext.User, through FitaSh.AspNetCore).</summary>
public class AmbientUser : ClientBase
{
    [Fact]
    public void the_user_is_read_when_the_log_is_written_and_with_user_wins()
    {
        var c = Start();
        string? who = null;
        using (c.UseAmbient(() => who))
        {
            c.Write("info", "anonymous", null);
            who = "u_4932";
            c.Write("info", "logged in", null);
            using (c.WithUser("u_other")) c.Write("info", "explicit", null);
        }
        c.Flush(TimeSpan.FromSeconds(2));
        var logs = Ingest.Items("/v1/logs");
        Assert.False(logs[0].ContainsKey("user_id"));
        Assert.Equal("u_4932", logs[1]["user_id"]);
        Assert.Equal("u_other", logs[2]["user_id"]);
    }

    [Fact]
    public async Task after_the_request_the_context_is_no_longer_read_and_the_user_stays()
    {
        var c = Start();
        var reads = 0;
        Task later;
        var end = c.UseAmbient(() =>
        {
            reads++;
            return reads > 2 ? "u_recycled" : "u_4932";
        });
        // a task that starts in the request and writes after its end
        var go = new TaskCompletionSource();
        later = Task.Run(async () =>
        {
            await go.Task;
            c.Write("info", "after", null);
        }, TestContext.Current.CancellationToken);
        end.Dispose();
        var readsAtEnd = reads;
        go.SetResult();
        await later;
        c.Flush(TimeSpan.FromSeconds(2));
        Assert.Equal(readsAtEnd, reads);
        Assert.Equal("u_4932", Assert.Single(Ingest.Items("/v1/logs"))["user_id"]);
    }

    [Fact]
    public void a_resolver_that_throws_just_means_no_user()
    {
        var c = Start();
        using (c.UseAmbient(() => throw new InvalidOperationException("context gone")))
        {
            c.Write("info", "carries on", null);
        }
        c.Flush(TimeSpan.FromSeconds(2));
        Assert.False(Assert.Single(Ingest.Items("/v1/logs")).ContainsKey("user_id"));
    }

    [Fact]
    public void auto_user_is_on_by_default_and_can_be_turned_off()
    {
        Assert.True(Start().AutoUser);
        C!.Close(TimeSpan.Zero);
        Assert.False(Start(o => o.AutoUser = false).AutoUser);
    }
}

/// <summary>The message of a structured log without the secret the library put in the text.</summary>
public class MessageTemplates
{
    private static readonly Policy Policy = new(new RedactOptions());

    private static string? Rewrite(string template, bool quote, params (string Key, object? Value)[] fields) =>
        Templates.Rewrite(template, fields.Select(f => new System.Collections.Generic.KeyValuePair<string, object?>(f.Key, f.Value)), Policy, quote, System.Globalization.CultureInfo.InvariantCulture);

    [Fact]
    public void a_safe_message_stays_as_the_library_built_it()
    {
        Assert.Null(Rewrite("order {Order} confirmed {Name}", true, ("Order", 88231), ("Name", "Ana")));
        Assert.Null(Rewrite("no hole", false));
        Assert.Null(Rewrite("{Other}", false, ("Order", 1)));
    }

    [Fact]
    public void a_date_a_time_and_an_id_keep_the_librarys_format()
    {
        var day = new DateTime(2026, 12, 19, 10, 30, 0, DateTimeKind.Utc);
        Assert.Null(Rewrite("at {Time:HH:mm} on {Day} in {Took:g}, {Id:N}", false, ("Time", day), ("Day", DayOfWeek.Friday), ("Took", TimeSpan.FromSeconds(2)), ("Id", Guid.Empty)));
        Assert.Equal("at 10:30 with [redacted]", Rewrite("at {Time:HH:mm} with {Password}", false, ("Time", day), ("Password", day)));
        Assert.Null(Rewrite("letter {L}, URL {U}, number {N}", false, ("L", 'x'), ("U", new Uri("https://x.example/a")), ("N", double.NaN)));
        Assert.Equal("URL https://x.example/?token=[redacted]", Rewrite("URL {U}", false, ("U", new Uri("https://x.example/?token=abc"))));
    }

    [Fact]
    public void a_template_with_open_braces_and_alignment_is_read_like_the_library()
    {
        Assert.Equal("{a} [redacted] and null {open", Rewrite("{{a}} {@Password,10} and {Nothing} {open", false, ("Password", "x"), ("Nothing", null)));
    }

    [Fact]
    public void a_hole_with_a_secret_name_or_a_redacted_text_is_rebuilt()
    {
        Assert.Equal("login of \"ana\" with [redacted] in {braces}", Rewrite("login of {User} with {Password:l} in {{braces}}", true, ("User", "ana"), ("Password", "abc123")));
        Assert.Equal("cpf [redacted] and total 12.50", Rewrite("cpf {Doc} and total {Total:0.00}", false, ("Doc", "529.982.247-25"), ("Total", 12.5m)));
    }

    [Fact]
    public void an_object_in_a_hole_goes_as_redacted_json()
    {
        Assert.Equal("customer {\"Name\":\"Ana\",\"Password\":\"[redacted]\"}", Rewrite("customer {@Customer}", true, ("Customer", new Logs.Customer("Ana", "secret-123"))));
        Assert.Equal("items [1,2]", Rewrite("items {Items}", false, ("Items", new[] { 1, 2 })));
    }
}
