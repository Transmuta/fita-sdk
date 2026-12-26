using System;
using System.Collections.Generic;
using System.Linq;
using System.Runtime.CompilerServices;
using System.Threading;
using System.Threading.Tasks;
using FitaSh.Internal;
using Xunit;

namespace FitaSh.Tests;

/// <summary>The public calls (<c>Fita.*</c>) and the bridge for the other packages, on the global client.
/// There is a single one per process: the classes that use it run one at a time.</summary>
[Collection("global")]
public sealed class TheGlobalClient : IDisposable
{
    private static readonly TimeSpan Wait = TimeSpan.FromSeconds(3);
    private readonly FakeIngest _ingest = new();

    private void Init(Action<FitaOptions>? more = null) => Fita.Init(o =>
    {
        o.Key = ClientBase.TestKey;
        o.Host = _ingest.Url;
        o.Service = "global";
        o.Env = "staging";
        o.CaptureUnhandled = false;
        o.FlushOnExit = false;
        o.Metrics = "app";
        more?.Invoke(o);
    });

    [Fact]
    public async Task every_public_call_reaches_fita()
    {
        _ingest.Rules = [ClientBase.Toggle("everyone", [ClientBase.Everyone])];
        Init();
        Assert.True(Fita.Ready(Wait));
        using (Fita.WithUser("u_1"))
        {
            Assert.True(Fita.Flag("everyone", false));
            Assert.Equal("on", Fita.Variant("everyone", "x"));
            Fita.Identify("u_1", email: "ana@example.com", name: "Ana", company: "Shop");
            Fita.Track("purchased", new { total = 10 });
        }
        Fita.Debug("d");
        Fita.Info("i");
        Fita.Warn("w");
        Fita.Error("e");
        Fita.Metric("orders", 2, type: MetricType.Counter);
        var id = Fita.CaptureError(new InvalidOperationException("x"), new { order = 1 });
        Assert.True(await Fita.FlushAsync(Wait));
        Assert.Equal(["debug", "info", "warn", "error"], _ingest.Items("/v1/logs").Select(l => (string)l["level"]!));
        Assert.Equal(id, Assert.Single(_ingest.Events())["event_id"]);
        Assert.Equal(["exposure", "identify", "event"], _ingest.Items("/v1/events").Select(e => (string)e["type"]!));
        Assert.Equal("orders", Assert.Single(_ingest.Points()).Name);
        // the user's name stays in the app
        Assert.All(_ingest.All(), r => Assert.DoesNotContain("\"Ana\"", r.Body));
        Assert.True(Fita.Flush());
        Assert.True(Fita.Close());
        Assert.True(Fita.Close());
        Fita.Info("after");
        Assert.Equal(4, _ingest.Items("/v1/logs").Count);
    }

    [Fact]
    public void a_configuration_that_throws_turns_the_sdk_on_without_it()
    {
        // without the key, which the configuration did not get to give, it stays off; and the app carries on
        Fita.Init(_ => throw new InvalidOperationException("configuration"));
        Fita.Info("nothing");
        Fita.Init((Action<FitaOptions>)null!);
        Fita.Init();
        Assert.Empty(_ingest.All());
        Init();
        Fita.Info("now it works");
        Assert.True(Fita.Flush(Wait));
        Assert.Single(_ingest.Items("/v1/logs"));
    }

    [Fact]
    public void the_bridge_for_the_other_packages_uses_the_same_client()
    {
        Assert.Null(Bridge.Tracing);
        Init(o => o.Metrics = "all");
        Assert.Equal(Fita.Version, Bridge.Version);
        Assert.Equal("{\"a\":1}", Bridge.WriteJson(new Dictionary<string, object?> { ["a"] = 1L }));
        Assert.True(Bridge.MeasuresRequests);
        Assert.True(Bridge.AutoUser);
        Bridge.Log("warn", "from the bridge", [new("order", 1)], "app.orders", null);
        Bridge.Log("level that does not exist", "not sent", null, null, null);
        Assert.NotNull(Bridge.CaptureUnhandled(new InvalidOperationException("x"), "test"));
        Bridge.Request("GET", "/", 200, TimeSpan.FromSeconds(1));
        using (Bridge.UseAmbientUser(() => "u_1")) Fita.Info("with the user");
        Bridge.HostEndsTheProcess();
        Bridge.Warn("test", "a warning");
        Assert.True(Bridge.FlushBeforeExit());
        var logs = _ingest.Items("/v1/logs");
        Assert.Equal(["from the bridge", "with the user"], logs.Select(l => (string)l["message"]!));
        Assert.Equal(("app.orders", 1L), (logs[0]["logger"], logs[0]["order"]));
        Assert.Contains(_ingest.Points(), p => p.Name == "http.server.request.duration");
    }

    public void Dispose()
    {
        Fita.Close(TimeSpan.FromMilliseconds(500));
        Fita.Reopen();
        _ingest.Dispose();
    }
}

/// <summary>The process hooks, in the test's own process; the ones that end it are in
/// <see cref="ProcessTests"/>.</summary>
public class Hooks : ClientBase
{
    [MethodImpl(MethodImplOptions.NoInlining)]
    private static void Forget(string message)
    {
        var task = Task.Run(() => throw new InvalidOperationException(message), TestContext.Current.CancellationToken);
        while (!task.IsCompleted) Thread.Sleep(1);
    }

    private static void Collect()
    {
        GC.Collect();
        GC.WaitForPendingFinalizers();
    }

    [Fact]
    public void a_task_that_failed_and_nobody_looked_at_is_sent_until_close()
    {
        var c = Start(o =>
        {
            o.CaptureUnhandled = true;
            o.FlushOnExit = true;
        });
        Forget("nobody looked");
        for (var i = 0; i < 50 && Ingest.At("/api/1/envelope/").Count == 0; i++)
        {
            Collect();
            Thread.Sleep(20);
        }
        var evt = Ingest.Events().First();
        var last = (IReadOnlyDictionary<string, object?>)((IReadOnlyList<object?>)((IReadOnlyDictionary<string, object?>)evt["exception"]!)["values"]!)[^1]!;
        Assert.Equal("nobody looked", last["value"]);
        ContractFiles.Same(new Dictionary<string, object?> { ["type"] = "UnobservedTaskException", ["handled"] = false }, last["mechanism"]);

        c.Close(TimeSpan.FromSeconds(1));
        var before = Ingest.Events().Count;
        Forget("after Close");
        Collect();
        Thread.Sleep(100);
        Assert.Equal(before, Ingest.Events().Count);
    }

    [Fact]
    public void one_hook_that_fails_to_leave_does_not_keep_the_others()
    {
        var left = 0;
        var hooks = new ProcessHooks((_, _) => { }, () => left++);
        hooks.CaptureUnhandled();
        hooks.FlushOnExit();
        hooks.ReleaseSigterm();
        hooks.Remove();
        hooks.Remove();
        Assert.Equal(0, left);
    }
}
