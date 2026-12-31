using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;

namespace FitaSh.Tests;

public sealed record Received(string Method, string Path, string Query, Dictionary<string, string> Headers, string Body)
{
    public object? Json() => Parse(Body);

    public static object? Parse(string json) => FitaSh.Json.Parse(Encoding.UTF8.GetBytes(json));
}

/// <summary>A metric point that arrived, without OTLP's nesting. <c>Kind</c>: <c>gauge</c>, <c>sum</c> or
/// <c>histogram</c>.</summary>
public sealed record MetricSent(
    string Name,
    string Kind,
    string Unit,
    Dictionary<string, string> Labels,
    IReadOnlyDictionary<string, object?> Data,
    IReadOnlyDictionary<string, object?> Metric,
    Dictionary<string, string> Resource);

/// <summary>A fake ingest server, on the machine itself: it keeps what arrives and answers like
/// Fita.</summary>
public sealed class FakeIngest : IDisposable
{
    private readonly HttpListener _listener;
    private readonly object _lock = new();
    private readonly List<Received> _received = [];
    private readonly Thread _thread;

    public string Url { get; }
    public List<object?> Rules { get; set; } = [];
    public string ETag { get; set; } = "\"v1\"";
    public ConcurrentDictionary<string, int> Status { get; } = new();
    public ConcurrentDictionary<string, Dictionary<string, string>> ResponseHeaders { get; } = new();
    public TimeSpan Delay { get; set; } = TimeSpan.Zero;

    /// <summary>The body of the 200 response of a path, in place of the usual one.</summary>
    public ConcurrentDictionary<string, string> Bodies { get; } = new();

    // HttpListener and HttpClient use the pool to open the connection, and the tests, which are synchronous,
    // take up its threads: without slack, the first request of each test waited for the pool to grow.
    static FakeIngest() => ThreadPool.SetMinThreads(64, 64);

    public FakeIngest()
    {
        (_listener, Url) = Listen();
        _thread = new Thread(Serve) { IsBackground = true };
        _thread.Start();
    }

    // Another test, or another program, may take the port between finding it free and listening on it.
    private static (HttpListener Listener, string Url) Listen()
    {
        for (var tries = 1; ; tries++)
        {
            var listener = new HttpListener();
            var url = "http://127.0.0.1:" + FreePort();
            listener.Prefixes.Add(url + "/");
            try
            {
                listener.Start();
                return (listener, url);
            }
            catch (HttpListenerException) when (tries < 10)
            {
                listener.Close();
            }
        }
    }

    public static int FreePort()
    {
        using var socket = new TcpListener(IPAddress.Loopback, 0);
        socket.Start();
        return ((IPEndPoint)socket.LocalEndpoint).Port;
    }

    private void Serve()
    {
        while (_listener.IsListening)
        {
            HttpListenerContext ctx;
            try
            {
                ctx = _listener.GetContext();
            }
            catch (Exception)
            {
                return;
            }
            // outside the pool: the tests run on it, and with all of them busy the response would wait for
            // one to finish
            new Thread(() => Handle(ctx)) { IsBackground = true }.Start();
        }
    }

    private void Handle(HttpListenerContext ctx)
    {
        try
        {
            var req = ctx.Request;
            using var buffer = new MemoryStream();
            req.InputStream.CopyTo(buffer);
            var raw = buffer.ToArray();
            if (req.Headers["content-encoding"] == "gzip")
            {
                using var zip = new GZipStream(new MemoryStream(raw), CompressionMode.Decompress);
                using var plain = new MemoryStream();
                zip.CopyTo(plain);
                raw = plain.ToArray();
            }
            var path = req.Url!.AbsolutePath;
            var headers = req.Headers.AllKeys.Where(k => k is not null).ToDictionary(k => k!.ToLowerInvariant(), k => req.Headers[k]!);
            lock (_lock) _received.Add(new Received(req.HttpMethod, path, req.Url.Query.TrimStart('?'), headers, Encoding.UTF8.GetString(raw)));
            if (Delay > TimeSpan.Zero) Thread.Sleep(Delay);
            var res = ctx.Response;
            byte[] body;
            if (Status.TryGetValue(path, out var forced))
            {
                res.StatusCode = forced;
                if (ResponseHeaders.TryGetValue(path, out var extra))
                {
                    foreach (var (k, v) in extra) res.AddHeader(k, v);
                }
                res.ContentType = "application/json";
                body = Encoding.UTF8.GetBytes("{\"error\":{\"code\":\"forced\",\"message\":\"test\"}}");
            }
            else if (Bodies.TryGetValue(path, out var fixedBody))
            {
                res.StatusCode = 200;
                res.ContentType = "application/json";
                body = Encoding.UTF8.GetBytes(fixedBody);
            }
            else if (path == "/v1/flags/rules")
            {
                if (req.Headers["if-none-match"] == ETag)
                {
                    res.StatusCode = 304;
                    res.Close();
                    return;
                }
                res.StatusCode = 200;
                res.ContentType = "application/json";
                res.AddHeader("ETag", ETag);
                body = FitaSh.Json.Bytes(new Dictionary<string, object?> { ["flags"] = Rules });
            }
            else if (path.StartsWith("/api/", StringComparison.Ordinal))
            {
                res.StatusCode = 200;
                res.ContentType = "application/json";
                body = Encoding.UTF8.GetBytes("{\"id\":\"x\"}");
            }
            else
            {
                res.StatusCode = 202;
                res.ContentType = "application/json";
                body = Encoding.UTF8.GetBytes("{\"accepted\":1}");
            }
            res.ContentLength64 = body.Length;
            res.OutputStream.Write(body);
            res.Close();
        }
        catch (Exception)
        {
            // the client went away
        }
    }

    public List<Received> At(string path)
    {
        lock (_lock) return _received.Where(r => r.Path == path).ToList();
    }

    public List<Received> All()
    {
        lock (_lock) return _received.ToList();
    }

    public List<Received> WaitFor(string path, int count = 1, double seconds = 5)
    {
        var deadline = DateTime.UtcNow.AddSeconds(seconds);
        while (DateTime.UtcNow < deadline)
        {
            var found = At(path);
            if (found.Count >= count) return found;
            Thread.Sleep(10);
        }
        throw new InvalidOperationException($"expected {count} at {path}, got {At(path).Count}");
    }

    /// <summary>The items of all the JSON lists that arrived at <paramref name="path"/>.</summary>
    public List<IReadOnlyDictionary<string, object?>> Items(string path) =>
        At(path).SelectMany(r => (IReadOnlyList<object?>)r.Json()!).Cast<IReadOnlyDictionary<string, object?>>().ToList();

    /// <summary>The events of the envelopes that arrived.</summary>
    public List<IReadOnlyDictionary<string, object?>> Events() =>
        At("/api/1/envelope/").Select(r => (IReadOnlyDictionary<string, object?>)Received.Parse(r.Body.Split('\n')[2])!).ToList();

    /// <summary>All the metric points that arrived.</summary>
    public List<MetricSent> Points()
    {
        static IEnumerable<IReadOnlyDictionary<string, object?>> List(object? list) => ((IReadOnlyList<object?>)list!).Cast<IReadOnlyDictionary<string, object?>>();
        static Dictionary<string, string> Attributes(object? list) =>
            List(list).ToDictionary(a => (string)a["key"]!, a => (string)((IReadOnlyDictionary<string, object?>)a["value"]!)["stringValue"]!);
        return (
            from r in At("/v1/metrics")
            from rm in List(((IReadOnlyDictionary<string, object?>)r.Json()!)["resourceMetrics"])
            let resource = Attributes(((IReadOnlyDictionary<string, object?>)rm["resource"]!)["attributes"])
            from sm in List(rm["scopeMetrics"])
            from m in List(sm["metrics"])
            let kind = m.ContainsKey("sum") ? "sum" : m.ContainsKey("gauge") ? "gauge" : "histogram"
            let metric = (IReadOnlyDictionary<string, object?>)m[kind]!
            from p in List(metric["dataPoints"])
            select new MetricSent((string)m["name"]!, kind, m.GetValueOrDefault("unit") as string ?? "", Attributes(p["attributes"]), p, metric, resource)).ToList();
    }

    public void Dispose()
    {
        try
        {
            _listener.Stop();
            _listener.Close();
        }
        catch (Exception)
        {
            // already stopped
        }
    }
}
