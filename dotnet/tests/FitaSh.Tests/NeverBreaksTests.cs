using System;
using System.Collections;
using System.Collections.Generic;
using System.IO;
using System.Text;
using System.Threading;
using Xunit;

namespace FitaSh.Tests;

/// <summary>App objects that throw when read, in every way.</summary>
public static class Hostile
{
    /// <summary>An error that throws another one when someone reads its message.</summary>
    public sealed class BrokenError : Exception
    {
        public override string Message => throw new InvalidOperationException("not even the message");
    }

    public sealed class Getter
    {
        public string Before { get; } = "a";

        public string Throws => throw new BrokenError();

        public string After { get; } = "d";
    }

    public sealed class Text
    {
        public override string ToString() => throw new BrokenError();
    }

    /// <summary>A collection that throws midway, after the first pair.</summary>
    public sealed class Pairs : IEnumerable<KeyValuePair<string, object?>>
    {
        public IEnumerator<KeyValuePair<string, object?>> GetEnumerator()
        {
            yield return new("first", 1);
            throw new BrokenError();
        }

        IEnumerator IEnumerable.GetEnumerator() => GetEnumerator();
    }

    public static object[] All => [new Getter(), new Text(), new Pairs(), new BrokenError()];
}

/// <summary>No call throws in the app, and a defect hides only its own piece.</summary>
public class NeverBreaks : ClientBase
{
    private static readonly TimeSpan Wait = TimeSpan.FromSeconds(3);

    private IReadOnlyDictionary<string, object?> OnlyLog()
    {
        Assert.True(C!.Flush(Wait));
        return Assert.Single(Ingest.Items("/v1/logs"));
    }

    [Fact]
    public void an_object_that_throws_when_read_never_reaches_the_app_and_the_item_still_goes()
    {
        var c = Start(o => o.Metrics = "app");
        foreach (var bad in Hostile.All)
        {
            c.Write("info", "direct", bad);
            c.Write("info", "in a field", new { bad });
            Assert.NotNull(c.CaptureError(new InvalidOperationException("x"), bad));
            c.Track("event", bad);
            c.Metric("queue", 1, bad, null, null);
        }
        Assert.NotNull(c.CaptureError(new Hostile.BrokenError(), null));
        Assert.True(c.Flush(Wait));
        Assert.Equal(2 * Hostile.All.Length, Ingest.Items("/v1/logs").Count);
        Assert.Equal(Hostile.All.Length + 1, Ingest.Events().Count);
        Assert.Equal(Hostile.All.Length, Ingest.Items("/v1/events").Count);
        Assert.DoesNotContain("internal error", Warnings);
    }

    [Fact]
    public void the_property_that_throws_hides_only_itself()
    {
        var c = Start(o => o.Metrics = "app");
        c.Write("info", "fields", new Hostile.Getter());
        c.Metric("queue", 1, new Hostile.Getter(), null, null);
        var log = OnlyLog();
        Assert.Equal(("a", "[unreadable]", "d"), (log["Before"], log["Throws"], log["After"]));
        Assert.Equal(new Dictionary<string, string> { ["Before"] = "a", ["Throws"] = "[unreadable]", ["After"] = "d" }, Assert.Single(Ingest.Points()).Labels);
    }

    [Fact]
    public void a_collection_that_throws_in_the_middle_keeps_what_it_gave()
    {
        var c = Start();
        c.Write("info", "pairs", new Hostile.Pairs());
        Assert.Equal(1L, OnlyLog()["first"]);
    }

    [Fact]
    public void the_fields_of_a_logging_library_that_throw_do_not_hide_the_log()
    {
        var c = Start();
        c.FromLogger("error", "failed", new Hostile.Pairs(), "app", new Hostile.BrokenError());
        var log = OnlyLog();
        Assert.Equal(("failed", 1L), (log["message"], log["first"]));
        Assert.Equal("<BrokenError>", ((IReadOnlyDictionary<string, object?>)log["error"]!)["message"]);
    }

    [Fact]
    public void a_pair_without_a_name_is_just_left_out()
    {
        var c = Start();
        c.Write("info", "pairs", new List<KeyValuePair<string, object?>> { new(null!, 1), new("after", 2) });
        Assert.Equal(2L, OnlyLog()["after"]);
    }

    [Fact]
    public void a_before_send_that_throws_an_unreadable_error_is_skipped()
    {
        var c = Start(o => o.BeforeSend = _ => throw new Hostile.BrokenError());
        c.Write("info", "carries on", null);
        Assert.Equal("carries on", OnlyLog()["message"]);
        Assert.Contains("BeforeSend threw an error, and the item was sent without it: <BrokenError>", Warnings);
    }

    [Fact]
    public void the_sdk_called_from_inside_before_send_does_not_loop()
    {
        var c = Start(o => o.BeforeSend = item =>
        {
            C!.Write("info", "from inside", null);
            return item;
        });
        c.Write("info", "from outside", null);
        Assert.Equal("from outside", OnlyLog()["message"]);
    }

    private sealed class ClosedWriter : TextWriter
    {
        public override Encoding Encoding => Encoding.UTF8;

        public override void WriteLine(string? value) => throw new ObjectDisposedException("stderr");
    }

    [Fact]
    public void a_closed_stderr_and_an_unreadable_environment_do_not_matter()
    {
        C = new Client(new ClosedWriter(), _ => throw new InvalidOperationException("no environment"));
        C.Init(new FitaOptions { Key = TestKey, Host = Ingest.Url, LogLevel = "does not exist", CaptureUnhandled = false, FlushOnExit = false });
        C.Write("info", "carries on", null);
        Assert.Equal("carries on", OnlyLog()["message"]);
    }

    [Fact]
    public void an_internal_error_is_warned_once_and_the_fallback_is_the_answer()
    {
        var guard = new Guard(Stderr);
        for (var i = 0; i < 3; i++) Assert.Equal(7, guard.Run<int>("test", 7, () => throw new Hostile.BrokenError()));
        Assert.Equal("[fita] internal error in test, the app carries on: <BrokenError>" + System.Environment.NewLine, Warnings);
    }

    [Fact]
    public void a_huge_flags_interval_does_not_end_the_process_nor_ask_nonstop()
    {
        var c = Start(o => o.FlagsInterval = TimeSpan.FromDays(30));
        Assert.True(c.Ready(Wait));
        c.Close(TimeSpan.Zero);
        c = Start(o => o.FlagsInterval = TimeSpan.MaxValue);
        Assert.True(c.Ready(Wait));
        Thread.Sleep(1500);
        Assert.Equal(2, Ingest.At("/v1/flags/rules").Count);
    }

    [Fact]
    public void the_longest_wait_waits_instead_of_giving_up()
    {
        Ingest.Delay = TimeSpan.FromMilliseconds(200);
        var c = Start();
        Assert.True(c.Ready(TimeSpan.MaxValue));
        c.Write("info", "x", null);
        Assert.True(c.Flush(TimeSpan.MaxValue));
        Assert.Single(Ingest.Items("/v1/logs"));
    }

    [Fact]
    public void a_negative_wait_is_no_wait()
    {
        Ingest.Delay = TimeSpan.FromSeconds(2);
        var c = Start();
        Assert.False(c.Ready(TimeSpan.FromSeconds(-1)));
        c.Write("info", "x", null);
        Assert.False(c.Flush(TimeSpan.FromSeconds(-1)));
    }

    [Fact]
    public void without_an_id_there_is_no_user_and_the_end_of_a_user_counts_once()
    {
        var c = Start();
        using (c.WithUser("u_1"))
        {
            var empty = c.WithUser("");
            var inner = c.WithUser("u_2");
            inner.Dispose();
            using (c.WithUser("u_3"))
            {
                // the second Dispose does not bring back the previous user again
                inner.Dispose();
                empty.Dispose();
                c.Write("info", "x", null);
            }
        }
        Assert.Equal("u_3", OnlyLog()["user_id"]);
    }
}
