using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Text;
using System.Threading;
using Xunit;

namespace FitaSh.Tests;

/// <summary>A queue on its own, with a fake send.</summary>
public class LaneAlone
{
    private static readonly TimeSpan Never = TimeSpan.FromMinutes(10);
    private readonly ConcurrentQueue<string> _sent = new();
    private readonly List<string> _refused = [];
    private int _dropped;

    private Lane Build(Func<int, SendResult> answer, int maxItems = 100, int maxBytes = 1000, int maxBuffer = 10_000, TimeSpan? interval = null)
    {
        var calls = 0;
        return new Lane("test", maxItems, maxBytes, maxBuffer, interval ?? Never, items =>
        {
            _sent.Enqueue(string.Join(",", items.Select(Encoding.UTF8.GetString)));
            return answer(Interlocked.Increment(ref calls));
        }, (status, code) => _refused.Add(status + " " + code), n => _dropped += n);
    }

    private static void Push(Lane lane, string item, int priority = 1) => lane.Push(Encoding.UTF8.GetBytes(item), priority);

    private static long In(double seconds) => Time.In(TimeSpan.FromSeconds(seconds));

    [Fact]
    public void the_batch_respects_the_bytes_and_a_bigger_item_goes_alone()
    {
        var lane = Build(_ => SendResult.Sent, maxBytes: 5, interval: TimeSpan.FromMilliseconds(300));
        foreach (var item in new[] { "aa", "bb", "cccccccc", "d" }) Push(lane, item);
        Assert.True(lane.Flush(In(3)));
        Assert.Equal(["aa,bb", "cccccccc", "d"], _sent);
    }

    [Fact]
    public void a_send_that_throws_is_tried_again_and_nothing_is_lost()
    {
        var lane = Build(n => n == 1 ? throw new InvalidOperationException("network") : SendResult.Sent);
        Push(lane, "a");
        Assert.True(lane.Flush(In(4)));
        Assert.Equal(["a", "a"], _sent);
    }

    [Fact]
    public void the_wait_the_server_asks_is_respected_until_someone_flushes()
    {
        var lane = Build(n => n == 1 ? new SendResult(false, true, TimeSpan.FromMinutes(1)) : SendResult.Sent, interval: TimeSpan.Zero);
        Push(lane, "a");
        Thread.Sleep(1500);
        Assert.Single(_sent);
        Assert.True(lane.Flush(In(3)));
        Assert.Equal(2, _sent.Count);
    }

    [Fact]
    public void a_refusal_drops_the_batch_and_the_rest_goes()
    {
        var lane = Build(n => n == 1 ? SendResult.Refused(413, "too big") : SendResult.Sent, maxItems: 1);
        Push(lane, "a");
        Push(lane, "b");
        Assert.True(lane.Flush(In(3)));
        Assert.Equal(["a", "b"], _sent);
        Assert.Equal(["413 too big"], _refused);
    }

    [Fact]
    public void a_warning_that_throws_does_not_stop_the_queue()
    {
        var calls = 0;
        var lane = new Lane("test", 1, 1000, 10_000, TimeSpan.Zero, _ => ++calls == 1 ? SendResult.Refused(400, "x") : SendResult.Sent, (_, _) => throw new InvalidOperationException("warning"), _ => { });
        Push(lane, "a");
        Push(lane, "b");
        Assert.True(lane.Flush(In(3)));
        Assert.Equal(2, calls);
    }

    [Fact]
    public void full_it_drops_the_oldest_of_the_lowest_level_down_to_90_percent()
    {
        var lane = Build(_ => SendResult.Again, maxItems: 1000, maxBytes: 1000, maxBuffer: 100);
        for (var i = 0; i < 5; i++) Push(lane, "error" + i + "_____", 3);
        for (var i = 0; i < 5; i++) Push(lane, "debug" + i + "_____", 0);
        // 10 items of 11 bytes go over 100: the oldest debug ones leave, down to 90
        Assert.Equal(2, _dropped);
        Assert.Equal(8, lane.Size);
        for (var i = 0; i < 5; i++) Push(lane, "warn" + i + "______", 2);
        Assert.Equal(5 + 5 + 5 - lane.Size, _dropped);
        Assert.True(lane.Size >= 5);
    }

    [Fact]
    public void closed_it_takes_nothing_more_and_what_was_in_it_still_goes()
    {
        var lane = Build(_ => SendResult.Sent);
        Push(lane, "before");
        lane.Close();
        Push(lane, "after");
        Assert.True(lane.Flush(In(3)));
        Assert.Equal(["before"], _sent);
    }

    [Fact]
    public void the_wait_after_a_failure_doubles_up_to_five_minutes()
    {
        var waits = new List<double>();
        var wait = TimeSpan.Zero;
        for (var i = 0; i < 11; i++) waits.Add((wait = Http.Doubled(wait)).TotalSeconds);
        Assert.Equal([1, 2, 4, 8, 16, 32, 64, 128, 256, 300, 300], waits);
    }
}

/// <summary>What each of Fita's answers says to do.</summary>
public sealed class HttpAnswers : IDisposable
{
    private static readonly Dictionary<string, string> Json = new() { ["content-type"] = "application/json" };
    private readonly FakeIngest _ingest = new();

    private SendResult Send(int status, Dictionary<string, string>? headers = null)
    {
        _ingest.Status["/x"] = status;
        if (headers is not null) _ingest.ResponseHeaders["/x"] = headers;
        return Http.Send(_ingest.Url + "/x", Json, [1]);
    }

    [Theory]
    [InlineData(200, true, false, 0, "")]
    [InlineData(202, true, false, 0, "")]
    [InlineData(302, false, false, 302, "redirect")]
    [InlineData(400, false, false, 400, "forced")]
    [InlineData(408, false, true, 0, "")]
    [InlineData(429, false, true, 0, "")]
    [InlineData(500, false, true, 0, "")]
    [InlineData(501, false, false, 501, "forced")]
    [InlineData(503, false, true, 0, "")]
    public void each_status(int status, bool ok, bool retry, int refused, string code) =>
        Assert.Equal(new SendResult(ok, retry, null, refused, code), Send(status));

    [Fact]
    public void the_retry_after_comes_in_seconds_or_as_a_date_and_has_a_limit()
    {
        Assert.Equal(TimeSpan.FromSeconds(7), Send(429, new() { ["Retry-After"] = "7" }).RetryAfter);
        Assert.Equal(TimeSpan.FromMinutes(5), Send(429, new() { ["Retry-After"] = "86400" }).RetryAfter);
        Assert.Null(Send(429, new() { ["Retry-After"] = "0" }).RetryAfter);
        var wait = Send(503, new() { ["Retry-After"] = DateTimeOffset.UtcNow.AddSeconds(60).ToString("R") }).RetryAfter;
        Assert.InRange(wait!.Value, TimeSpan.FromSeconds(50), TimeSpan.FromSeconds(61));
        Assert.Null(Send(503, new() { ["Retry-After"] = DateTimeOffset.UtcNow.AddSeconds(-60).ToString("R") }).RetryAfter);
    }

    [Fact]
    public void without_anyone_listening_it_tries_again()
    {
        var nobody = "http://127.0.0.1:" + FakeIngest.FreePort();
        Assert.Equal(SendResult.Again, Http.Send(nobody, Json, [1]));
    }

    // FakeIngest always answers JSON: here the answer is that of a proxy on the way
    [Theory]
    [InlineData("<html>forbidden</html>")]
    [InlineData("[]")]
    [InlineData("{\"error\":\"text\"}")]
    public void a_refusal_without_fitas_code_uses_the_status(string body)
    {
        using var listener = new HttpListener();
        var url = "http://127.0.0.1:" + FakeIngest.FreePort() + "/";
        listener.Prefixes.Add(url);
        listener.Start();
        var server = new Thread(() =>
        {
            var answer = listener.GetContext().Response;
            answer.StatusCode = 403;
            answer.Close(Encoding.UTF8.GetBytes(body), true);
        })
        { IsBackground = true };
        server.Start();
        Assert.Equal(SendResult.Refused(403, "http_403"), Http.Send(url, Json, [1]));
    }

    public void Dispose() => _ingest.Dispose();
}
