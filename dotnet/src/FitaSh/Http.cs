using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Threading;

namespace FitaSh;

/// <summary>What to do after a request: it worked, try again, or give up (rejection).</summary>
internal readonly record struct SendResult(bool Ok, bool Retry = false, TimeSpan? RetryAfter = null, int Status = 0, string Code = "")
{
    /// <summary>It worked.</summary>
    public static readonly SendResult Sent = new(true);

    /// <summary>It failed on the way: try again.</summary>
    public static readonly SendResult Again = new(false, true);

    /// <summary>Fita rejected it: repeating does not fix it.</summary>
    public static SendResult Refused(int status, string code) => new(false, false, null, status, code);
}

/// <summary>
/// Sending over the network: .NET's <c>HttpClient</c>, with the default TLS verification, a 10 s timeout,
/// gzip from 1 KB up and without following redirects.
/// </summary>
/// <remarks>
/// Returns what to do: it worked, try again (network, 408, 429, 5xx, with the <c>Retry-After</c> when there
/// is one) or give up (the rest of the 4xx and redirects: rejected key, plan without the product, invalid
/// body). Giving up means warning once and dropping it: repeating a 401 does not fix it and would waste the
/// app's network. A redirect is not followed, so that the key does not go to another address.
/// </remarks>
internal static class Http
{
    private const int GzipFrom = 1024;

    // of each request, from the start of the connection to the end of the response
    private static readonly TimeSpan Deadline = TimeSpan.FromSeconds(10);
    private static readonly TimeSpan MaxBackoff = TimeSpan.FromMinutes(5);

    /// <summary>The next wait of whoever tries again: 1 s, 2 s, 4 s… up to 5 min.</summary>
    public static TimeSpan Doubled(TimeSpan wait) =>
        wait == TimeSpan.Zero ? TimeSpan.FromSeconds(1) : TimeSpan.FromTicks(Math.Min(MaxBackoff.Ticks, wait.Ticks * 2));

    private static readonly HttpClient Client = new(new SocketsHttpHandler
    {
        AllowAutoRedirect = false,
        AutomaticDecompression = DecompressionMethods.None,
        PooledConnectionLifetime = TimeSpan.FromMinutes(5),
        ConnectTimeout = Deadline,
        // the SDK's requests do not carry the app's traceparent to Fita
        ActivityHeadersPropagator = DistributedContextPropagator.CreateNoOutputPropagator(),
    })
    {
        Timeout = Timeout.InfiniteTimeSpan,
    };

    // The content-type belongs to the body (Body), and not to the request: .NET keeps them apart.
    private static HttpRequestMessage Request(HttpMethod method, string url, IReadOnlyDictionary<string, string> headers)
    {
        var request = new HttpRequestMessage(method, url);
        foreach (var (name, value) in headers)
        {
            if (!name.Equals("content-type", StringComparison.OrdinalIgnoreCase)) request.Headers.TryAddWithoutValidation(name, value);
        }
        return request;
    }

    private static ByteArrayContent Body(byte[] body, IReadOnlyDictionary<string, string> headers, bool gzip)
    {
        var payload = body;
        var compressed = false;
        if (gzip && body.Length >= GzipFrom)
        {
            try
            {
                using var buffer = new MemoryStream();
                using (var zip = new GZipStream(buffer, CompressionLevel.Fastest, leaveOpen: true)) zip.Write(body);
                payload = buffer.ToArray();
                compressed = true;
            }
            catch (Exception)
            {
                payload = body;
            }
        }
        var content = new ByteArrayContent(payload);
        content.Headers.TryAddWithoutValidation("Content-Type", headers["content-type"]);
        if (compressed) content.Headers.ContentEncoding.Add("gzip");
        return content;
    }

    // The body, up to the limit: a huge response does not fill up the app's memory.
    private static byte[] Read(HttpResponseMessage response, int limit, CancellationToken token)
    {
        using var stream = response.Content.ReadAsStream(token);
        var buffer = new byte[Math.Min(limit, 64 * 1024)];
        using var output = new MemoryStream();
        int n;
        while (output.Length < limit && (n = stream.Read(buffer, 0, (int)Math.Min(buffer.Length, limit - output.Length))) > 0) output.Write(buffer, 0, n);
        return output.ToArray();
    }

    private static TimeSpan? RetryAfter(RetryConditionHeaderValue? header)
    {
        if (header is null) return null;
        TimeSpan? wait = header.Delta ?? (header.Date is { } date ? date - DateTimeOffset.UtcNow : null);
        if (wait is not { } w || w <= TimeSpan.Zero) return null;
        return w > MaxBackoff ? MaxBackoff : w;
    }

    // The error code Fita writes in the body ({"error":{"code":"…"}}) or, without it, the one of the status.
    private static string RefusalCode(int status, byte[] body)
    {
        try
        {
            if (Json.Parse(body) is IReadOnlyDictionary<string, object?> map
                && map.TryGetValue("error", out var error) && error is IReadOnlyDictionary<string, object?> e
                && e.TryGetValue("code", out var code) && code is string text)
            {
                return Utf16.Cut(text, 64);
            }
        }
        catch (Exception)
        {
            // no readable body: the code comes from the status
        }
        return "http_" + status;
    }

    /// <summary>A <c>POST</c> with a timeout and gzip from 1 KB up. Never throws.</summary>
    public static SendResult Send(string url, IReadOnlyDictionary<string, string> headers, byte[] body)
    {
        try
        {
            using var cts = new CancellationTokenSource(Deadline);
            using var request = Request(HttpMethod.Post, url, headers);
            request.Content = Body(body, headers, gzip: true);
            using var response = Client.Send(request, HttpCompletionOption.ResponseHeadersRead, cts.Token);
            var status = (int)response.StatusCode;
            if (status >= 200 && status < 300)
            {
                Read(response, 64 * 1024, cts.Token);
                return SendResult.Sent;
            }
            if (status >= 300 && status < 400)
            {
                // repeating does not change the destination: warn and drop, like a 4xx
                return SendResult.Refused(status, "redirect");
            }
            if (status == 408 || status == 429 || (status >= 500 && status != 501))
                return new SendResult(false, true, RetryAfter(response.Headers.RetryAfter));
            return SendResult.Refused(status, RefusalCode(status, Read(response, 4096, cts.Token)));
        }
        catch (Exception)
        {
            return SendResult.Again;
        }
    }

    /// <summary>A <c>GET</c>, for the flag rules: status, ETag and body (empty outside 2xx). Throws the
    /// network error, so that the caller decides the wait.</summary>
    public static (int Status, string? ETag, byte[] Body) Get(string url, IReadOnlyDictionary<string, string> headers)
    {
        using var cts = new CancellationTokenSource(Deadline);
        using var request = Request(HttpMethod.Get, url, headers);
        using var response = Client.Send(request, HttpCompletionOption.ResponseHeadersRead, cts.Token);
        var status = (int)response.StatusCode;
        var etag = response.Headers.ETag?.ToString();
        var body = status >= 200 && status < 300 ? Read(response, 16 * 1024 * 1024, cts.Token) : [];
        return (status, etag, body);
    }

    /// <summary>A <c>POST</c> with a response, for the cohort question: status and body (empty outside 2xx).
    /// Throws the network error.</summary>
    public static (int Status, byte[] Body) PostJson(string url, IReadOnlyDictionary<string, string> headers, byte[] body)
    {
        using var cts = new CancellationTokenSource(Deadline);
        using var request = Request(HttpMethod.Post, url, headers);
        request.Content = Body(body, headers, gzip: false);
        using var response = Client.Send(request, HttpCompletionOption.ResponseHeadersRead, cts.Token);
        var status = (int)response.StatusCode;
        return (status, status >= 200 && status < 300 ? Read(response, 1024 * 1024, cts.Token) : []);
    }
}
