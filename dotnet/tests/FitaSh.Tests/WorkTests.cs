using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Xunit;
using Map = System.Collections.Generic.IReadOnlyDictionary<string, object?>;

namespace FitaSh.Tests;

/// <summary>What wraps a function of the app: what it gives and throws comes back as it is, whatever its
/// shape, and it is followed to its end.</summary>
[Collection("global")]
public sealed class Work : IDisposable
{
    private readonly FakeIngest _ingest = new();
    private readonly ActivityListener _listener;
    private readonly List<Activity> _spans = [];

    public Work()
    {
        Fita.Init(new FitaOptions { Key = ClientBase.TestKey, Host = _ingest.Url, Release = "r1", CaptureUnhandled = false, FlushOnExit = false, Metrics = "off" });
        _listener = new ActivityListener
        {
            ShouldListenTo = source => source.Name == "FitaSh",
            Sample = (ref ActivityCreationOptions<ActivityContext> _) => ActivitySamplingResult.AllDataAndRecorded,
            ActivityStopped = span =>
            {
                lock (_spans) _spans.Add(span);
            },
        };
        ActivitySource.AddActivityListener(_listener);
    }

    private List<Map> Beats()
    {
        Assert.True(Fita.Flush(TimeSpan.FromSeconds(5)));
        return [.. _ingest.At("/api/1/envelope/").Select(r => r.Body.Split('\n')).Where(l => l[1].Contains("check_in", StringComparison.Ordinal)).Select(l => (Map)Received.Parse(l[2])!)];
    }

    [Fact]
    public async Task every_shape_of_function_gives_back_what_it_gives()
    {
        var ran = 0;
        Fita.WithHeartbeat("job", () => { ran++; });
        Assert.Equal(7, Fita.WithHeartbeat("job", () => 7));
        Assert.Equal(8, await Fita.WithHeartbeat("job", async () => { await Task.Yield(); return 8; }));
        await Fita.WithHeartbeat("job", new Func<ValueTask>(async () => await Task.Yield()));
        Assert.Equal(9, await Fita.WithHeartbeat("job", () => new ValueTask<int>(9)));
        // two that are still running: a function that waits, and a Task that only shows as an object
        var end = new TaskCompletionSource();
        var hidden = new TaskCompletionSource();
        var running = Fita.WithHeartbeat("job", async () => { await end.Task; ran++; });
        Assert.Same(hidden.Task, Fita.WithHeartbeat<object>("job", () => hidden.Task));
        var watch = Stopwatch.StartNew();
        Assert.Equal(5, Beats().Count);
        Assert.Equal(1, ran);
        var held = watch.Elapsed.TotalSeconds;
        // each one beats when it ends, and says all the time it took
        end.SetResult();
        await running;
        hidden.SetResult();
        Assert.Equal(2, ran);
        var beats = Beats();
        Assert.Equal(7, beats.Count);
        Assert.All(beats, beat => Assert.Equal("ok", beat["status"]));
        // rounded to the millisecond
        Assert.All(beats.Skip(5), beat => Assert.True(Convert.ToDouble(beat["duration"]) >= held - 0.001));
    }

    [Fact]
    public async Task the_error_comes_back_the_same_and_the_heartbeat_fails()
    {
        var error = new InvalidOperationException("x");
        Assert.Same(error, Assert.Throws<InvalidOperationException>(() => Fita.WithHeartbeat("job", new Action(() => throw error))));
        Assert.Same(error, await Assert.ThrowsAsync<InvalidOperationException>(() => Fita.WithHeartbeat("job", async () => { await Task.Yield(); throw error; })));
        Assert.Same(error, await Assert.ThrowsAsync<InvalidOperationException>(async () => await Fita.WithHeartbeat("job", new Func<ValueTask<int>>(async () => { await Task.Yield(); throw error; }))));
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => Fita.WithHeartbeat("job", () => Task.FromCanceled(new CancellationToken(true))));
        Assert.Equal(["error", "error", "error", "error"], Beats().Select(beat => beat["status"]));
    }

    [Fact]
    public async Task a_span_covers_the_whole_function_and_the_caller_keeps_its_own()
    {
        using var source = new ActivitySource("FitaSh");
        using var outer = source.StartActivity("outer");
        var task = Fita.Span("inner", async () =>
        {
            await Task.Delay(30);
            Assert.Equal("inner", Activity.Current?.DisplayName);
            return 1;
        }, new { items = 3 });
        Assert.Same(outer, Activity.Current);
        Assert.Equal(1, await task);
        Assert.Same(outer, Activity.Current);
        var span = Assert.Single(_spans);
        Assert.Equal((outer!.SpanId, 3), (span.ParentSpanId, span.GetTagItem("items")));
        Assert.True(span.Duration > TimeSpan.FromMilliseconds(20));
        Assert.Throws<InvalidOperationException>(() => Fita.Span("broken", int () => throw new InvalidOperationException("x")));
        Assert.Equal((ActivityStatusCode.Error, "exception"), (_spans[1].Status, _spans[1].Events.Single().Name));
        Assert.Equal(5, Fita.Span("", () => 5));
        Assert.Equal(2, _spans.Count);
    }

    [Fact]
    public async Task a_span_and_a_handler_take_every_shape_of_function()
    {
        var ran = 0;
        await Fita.Span("task", async () => { await Task.Yield(); ran++; });
        await Fita.Span("value task", new Func<ValueTask>(async () => { await Task.Yield(); ran++; }));
        Assert.Equal(3, await Fita.Span("value", new Func<ValueTask<int>>(async () => { await Task.Yield(); return 3; })));
        await Fita.WrapHandler<string, object?>(async (_, _) => { await Task.Yield(); ran++; })("x", null);
        await Fita.RunHandler(async () => { await Task.Yield(); ran++; });
        Assert.Equal(4, ran);
        Assert.Equal(["task", "value task", "value"], _spans.Select(s => s.DisplayName));
        // a Task that only shows as an object is followed too, down to its error
        var broken = new TaskCompletionSource();
        var followed = (Task)Fita.WithHeartbeat<object>("job", () => broken.Task);
        broken.SetException(new InvalidOperationException("late"));
        await Assert.ThrowsAsync<InvalidOperationException>(() => followed);
        Assert.Equal("error", Assert.Single(Beats())["status"]);
    }

    [Fact]
    public void the_public_calls_reach_the_global_client()
    {
        Fita.Heartbeat("job", HeartbeatStatus.Error, TimeSpan.FromMilliseconds(1500));
        using (Fita.WithUser("u1", new Traits { Email = "ana@example.com" }))
        using (Fita.WithFields(new { order = 7 }))
        {
            Fita.Info("a");
            Fita.CaptureError(new InvalidOperationException("x"));
        }
        Fita.Identify("u1", new Traits { Company = "X" });
        Assert.Empty(Fita.GetAllFlags());
        Assert.Empty(Fita.GetBrowserFlags());
        var beat = Assert.Single(Beats());
        Assert.Equal(("job", "error", 1.5), (beat["monitor_slug"], beat["status"], beat["duration"]));
        var log = Assert.Single(_ingest.Items("/v1/logs"));
        Assert.Equal(("u1", 7L), (log["user_id"], log["order"]));
        Assert.Equal("ana@example.com", ((Map)_ingest.Events().Single(e => e.ContainsKey("event_id"))["user"]!)["email"]);
        Assert.Contains(_ingest.Items("/v1/events"), e => (string)e["type"]! == "identify");
    }

    [Fact]
    public void a_lazy_result_is_not_read()
    {
        var ran = false;
        async IAsyncEnumerable<int> Read()
        {
            ran = true;
            await Task.Yield();
            yield return 1;
        }
        var query = new[] { 1 }.AsQueryable();
        Assert.Same(query, Fita.WithHeartbeat("job", () => query));
        Assert.NotNull(Fita.Span("job", Read));
        Assert.False(ran);
    }

    [Fact]
    public async Task a_function_handler_captures_throws_again_and_sends_before_it_freezes()
    {
        var handler = Fita.WrapHandler<string, object?, int>(async (input, _) =>
        {
            await Task.Yield();
            Fita.Info("handling " + input);
            return input == "bad" ? throw new InvalidOperationException("bad input") : input.Length;
        });
        Assert.Equal(4, await handler("good", null));
        Assert.Equal("handling good", Assert.Single(_ingest.Items("/v1/logs"))["message"]);
        await Assert.ThrowsAsync<InvalidOperationException>(() => handler("bad", null));
        var evt = Assert.Single(_ingest.Events());
        var last = (Map)((IReadOnlyList<object?>)((Map)evt["exception"]!)["values"]!)[^1]!;
        ContractFiles.Same(new Dictionary<string, object?> { ["type"] = "aws-lambda", ["handled"] = false }, last["mechanism"]);
        // the steps are only those of this call
        var steps = (IReadOnlyList<object?>)((Map)evt["breadcrumbs"]!)["values"]!;
        Assert.Equal("handling bad", ((Map)Assert.Single(steps)!)["message"]);
    }

    public void Dispose()
    {
        _listener.Dispose();
        Fita.Close(TimeSpan.FromMilliseconds(500));
        Fita.Reopen();
        _ingest.Dispose();
    }
}
