using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.RegularExpressions;

namespace FitaSh;

/// <summary>
/// The requests that become neither a trace nor a point of <c>http.server.request.duration</c>: the health
/// probe and the scrape of the metrics (<c>contract/routine.json</c>), and the static files
/// (<c>contract/static-assets.json</c>).
/// </summary>
internal static partial class Routine
{
    private static readonly string[] Default = ["/health", "/healthz", "/ready", "/readyz", "/livez", "/metrics"];
    private static readonly string[] BuildFolders = ["/_app/immutable/", "/_next/static/", "/_nuxt/"];

    [GeneratedRegex(@"\.(?:ico|png|jpg|jpeg|gif|svg|css|js|woff|woff2|ttf|eot|webp|avif)\z", RegexOptions.CultureInvariant)]
    private static partial Regex Extension();

    /// <summary>The list in force: the default one and the app's, or none when the app keeps the
    /// routine.</summary>
    public static string[] Paths(IEnumerable<string?> extra, bool keep) =>
        keep ? [] : [.. Default.Concat(extra.Where(p => !string.IsNullOrWhiteSpace(p)).Select(p => Normalize(p!.Trim()))).Distinct(StringComparer.Ordinal)];

    // with the leading slash and without the trailing one
    private static string Normalize(string path)
    {
        if (!path.StartsWith('/')) path = "/" + path;
        path = path.TrimEnd('/');
        return path.Length == 0 ? "/" : path;
    }

    /// <summary>Whether the path is one of the list, or under one of them.</summary>
    public static bool IsIgnored(string? path, string[] list)
    {
        if (string.IsNullOrEmpty(path) || list.Length == 0) return false;
        var bare = Normalize(Routed(Bare(path)));
        foreach (var ignored in list)
        {
            if (bare.StartsWith(ignored, StringComparison.Ordinal) && (bare.Length == ignored.Length || bare[ignored.Length] == '/')) return true;
        }
        return false;
    }

    // As the server routes it: `.` and `..` resolved (escaped too) and the %-escapes decoded. Without it,
    // /healthz/../admin would pass for the probe.
    private static string Routed(string path)
    {
        if (!path.Contains('%', StringComparison.Ordinal) && !path.Contains("/.", StringComparison.Ordinal)) return path;
        var segments = new List<string>();
        foreach (var segment in Uri.UnescapeDataString(path).Split('/').Skip(1))
        {
            if (segment == "..")
            {
                if (segments.Count > 0) segments.RemoveAt(segments.Count - 1);
            }
            else if (segment != ".")
            {
                segments.Add(segment);
            }
        }
        return "/" + string.Join('/', segments);
    }

    private static string Bare(string path)
    {
        var end = path.AsSpan().IndexOfAny('?', '#');
        return end < 0 ? path : path[..end];
    }

    /// <summary>Whether it is a <c>GET</c> to a static file or to the build of a framework.</summary>
    public static bool IsStaticAsset(string? method, string? path)
    {
        if (!string.Equals(method, "GET", StringComparison.OrdinalIgnoreCase) || string.IsNullOrEmpty(path)) return false;
        var bare = Bare(path);
        return Extension().IsMatch(bare)
            || bare is "/robots.txt" or "/sitemap.xml" or "/manifest.json" or "/browserconfig.xml" or "/_app/version.json"
            || Array.Exists(BuildFolders, folder => bare.StartsWith(folder, StringComparison.Ordinal));
    }
}
