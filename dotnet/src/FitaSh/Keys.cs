using System;
using System.Diagnostics;
using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;

namespace FitaSh;

/// <summary>The key, already read: the region and the kind (<c>secret</c> or <c>public</c>). Its text only
/// comes out through <see cref="Reveal"/>, at sending time.</summary>
/// <remarks>Not a record, on purpose: a record's <c>ToString</c> writes every property, and the whole key
/// would go to any log that carried the configuration.</remarks>
[DebuggerDisplay("Key({Region,nq}, {Kind,nq})")]
internal sealed class Key(string value, string region, string kind)
{
    [DebuggerBrowsable(DebuggerBrowsableState.Never)]
    private readonly string _value = value;

    public string Region { get; } = region;

    public string Kind { get; } = kind;

    /// <summary>The whole key, for the request header and nothing else.</summary>
    public string Reveal() => _value;

    public override string ToString() => "Key(" + Region + ", " + Kind + ")";
}

/// <summary>
/// The project's key and the ingest URL (https://fita.sh/docs/sdk, "Configuration").
/// </summary>
/// <remarks>
/// The key says the region and the kind: <c>fita_&lt;region&gt;_sec_…</c> (the secret one, only on the
/// server) and <c>fita_&lt;region&gt;_pub_…</c> (the public one). The public API key (<c>_api_</c>) does not
/// send data, and is rejected here so that it does not end up in the wrong place. The URL is that of the
/// region or the <c>Host</c> of the configuration, which can only be HTTPS; HTTP is only accepted for the
/// machine itself (<c>localhost</c>, <c>127.0.0.1</c>, <c>[::1]</c>), because the key goes in every request
/// and cannot cross the network unencrypted. The rules are those of <c>contract/keys.json</c>.
/// </remarks>
internal static partial class Keys
{
    [GeneratedRegex("^fita_([a-z]{2})_(sec|pub)_[A-Za-z0-9_-]{8,200}\\z", RegexOptions.CultureInvariant)]
    private static partial Regex KeyPattern();

    [GeneratedRegex("^fita_[a-z]{2}_api_", RegexOptions.CultureInvariant)]
    private static partial Regex ApiKeyPattern();

    [GeneratedRegex("^[a-z0-9.-]+\\z", RegexOptions.CultureInvariant)]
    private static partial Regex HostnamePattern();

    /// <summary>The key, already read, or why it cannot be used (in <paramref name="problem"/>).</summary>
    public static Key? Parse(string? raw, out string problem)
    {
        problem = "";
        if (string.IsNullOrWhiteSpace(raw))
        {
            problem = "no key";
            return null;
        }
        var value = raw.Trim();
        if (ApiKeyPattern().IsMatch(value))
        {
            problem = "the public API key does not send data: use the project's ingest key";
            return null;
        }
        var m = KeyPattern().Match(value);
        if (!m.Success)
        {
            problem = "the key is not in Fita's format (fita_br_sec_… or fita_br_pub_…)";
            return null;
        }
        return new Key(value, m.Groups[1].Value, m.Groups[2].Value == "sec" ? "secret" : "public");
    }

    /// <summary>The ingest URL, without a trailing slash, or <c>null</c> if it is not safe.</summary>
    /// <remarks>Read by hand, and not by <c>Uri</c>: that one accepts and fixes what is a rejection here (the
    /// password in the URL, the space in the middle), and the contract asks for the same answer in every
    /// language.</remarks>
    public static string? SafeHost(string raw)
    {
        var text = raw.Trim();
        foreach (var ch in text)
        {
            if (char.IsWhiteSpace(ch) || ch < 0x20) return null;
        }
        var sep = text.IndexOf("://", StringComparison.Ordinal);
        if (sep <= 0) return null;
        var scheme = text[..sep].ToLowerInvariant();
        if (scheme != "http" && scheme != "https") return null;
        var rest = text[(sep + 3)..];
        if (rest.Contains('?') || rest.Contains('#')) return null;
        var slash = rest.IndexOf('/');
        var authority = slash >= 0 ? rest[..slash] : rest;
        var path = slash >= 0 ? rest[slash..] : "";
        if (Authority(authority) is not var (host, port)) return null;

        var local = host is "localhost" or "127.0.0.1" or "::1";
        if (scheme == "http" && !local) return null;
        if (Hostname(host) is not { } netloc) return null;
        var defaultPort = scheme == "https" ? 443 : 80;
        if (port is { } given && given != defaultPort) netloc += ":" + given.ToString(CultureInfo.InvariantCulture);
        return (scheme + "://" + netloc + path).TrimEnd('/');
    }

    // The name and the port of "name:port" or "[ipv6]:port", or null if it does not have that shape (the user
    // and the password before the @, for example).
    private static (string Host, int? Port)? Authority(string authority)
    {
        if (authority.Contains('@')) return null;
        string host;
        string port;
        if (authority.StartsWith('['))
        {
            var close = authority.IndexOf(']');
            if (close < 0) return null;
            host = authority[1..close];
            var after = authority[(close + 1)..];
            if (after.Length > 0 && !after.StartsWith(':')) return null;
            port = after.Length > 0 ? after[1..] : "";
        }
        else
        {
            var colon = authority.LastIndexOf(':');
            host = colon >= 0 ? authority[..colon] : authority;
            port = colon >= 0 ? authority[(colon + 1)..] : "";
        }
        if (host.Length == 0) return null;
        host = host.ToLowerInvariant();
        if (port.Length == 0) return (host, null);
        return int.TryParse(port, NumberStyles.None, CultureInfo.InvariantCulture, out var number) && number <= 65535 ? (host, number) : null;
    }

    // The name as it goes in the URL: one with accents in punycode, and of IPv6 only the machine itself.
    private static string? Hostname(string host)
    {
        if (host.Contains(':')) return host == "::1" ? "[::1]" : null;
        try
        {
            var ascii = Ascii.IsValid(host) ? host : new IdnMapping().GetAscii(host);
            return HostnamePattern().IsMatch(ascii) ? ascii : null;
        }
        catch (ArgumentException)
        {
            return null;
        }
    }

    /// <summary>The URL of the key's region.</summary>
    public static string RegionHost(string region) => "https://in-" + region + ".fita.sh";
}
