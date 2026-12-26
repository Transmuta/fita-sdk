using System;
using System.Collections.Generic;
using System.Linq;

namespace FitaSh;

/// <summary>
/// The address of a call the app makes, as it can be kept (<c>contract/breadcrumbs.json</c>): without the
/// query, the fragment, the user and the password, and without what in the path can be a secret. A Slack
/// webhook and a Telegram bot have the secret there.
/// </summary>
internal static class Address
{
    private const int MinMixed = 16;
    private const int MinAny = 32;

    // The hosts that carry the secret in the path; "*." takes the subdomains.
    private static readonly string[] SecretHosts =
        ["hooks.slack.com", "discord.com", "discordapp.com", "api.telegram.org", "webhook.office.com", "*.webhook.office.com", "outlook.office.com"];

    /// <summary>The clean address; of another scheme, only its name; of what is not an address,
    /// nothing.</summary>
    public static string Clean(string raw, bool fullPaths) =>
        Uri.TryCreate(raw, UriKind.Absolute, out var url) ? Clean(url, fullPaths) : "";

    /// <summary>The clean address of <paramref name="url"/>.</summary>
    public static string Clean(Uri url, bool fullPaths)
    {
        if (!url.IsAbsoluteUri) return "";
        if (url.Scheme is not ("http" or "https")) return url.Scheme + ":";
        var origin = url.Scheme + "://" + (url.HostNameType == UriHostNameType.IPv6 ? url.Host : url.IdnHost) + (url.IsDefaultPort ? "" : ":" + url.Port);
        return origin + CleanPath(url.IdnHost, url.AbsolutePath, fullPaths);
    }

    /// <summary>The path of a call to <paramref name="host"/>.</summary>
    public static string CleanPath(string host, string path, bool fullPaths)
    {
        if (fullPaths || path is "" or "/") return path;
        if (Array.Exists(SecretHosts, h => h.StartsWith('*') ? host.EndsWith(h[1..], StringComparison.OrdinalIgnoreCase) : host.Equals(h, StringComparison.OrdinalIgnoreCase)))
            return "/" + Redact.Redacted;
        return string.Join('/', path.Split('/').Select(segment => IsSecret(segment) ? Redact.Redacted : segment));
    }

    /// <summary>The address in the attributes of a call's span: the same as in the steps, with the query, which
    /// goes through the redaction by name.</summary>
    public static void CleanCall(Dictionary<string, object?> attributes)
    {
        string? path = null;
        foreach (var name in new[] { "url.full", "http.url" })
        {
            if (attributes.GetValueOrDefault(name) is not string raw || !Uri.TryCreate(raw, UriKind.Absolute, out var url)) continue;
            attributes[name] = Clean(url, false) + url.Query;
            path = CleanPath(url.IdnHost, url.AbsolutePath, false);
        }
        foreach (var name in new[] { "url.path", "http.target" })
        {
            if (attributes.GetValueOrDefault(name) is not string raw) continue;
            var query = raw.IndexOf('?', StringComparison.Ordinal);
            var host = (attributes.GetValueOrDefault("server.address") ?? attributes.GetValueOrDefault("net.peer.name")) as string ?? "";
            attributes[name] = (path ?? CleanPath(host, query < 0 ? raw : raw[..query], false)) + (query < 0 ? "" : raw[query..]);
        }
    }

    // A token, a key, a signature, an email or an id that can stand for a person.
    private static bool IsSecret(string segment)
    {
        if (segment.Length >= MinAny || segment.Contains('@', StringComparison.Ordinal) || segment.Contains(':', StringComparison.Ordinal) || segment.Contains("%40", StringComparison.Ordinal)) return true;
        return segment.Length >= MinMixed && segment.Any(char.IsAsciiDigit) && segment.Any(char.IsAsciiLetter);
    }
}
