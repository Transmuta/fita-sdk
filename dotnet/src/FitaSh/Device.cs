using System;
using System.Text.RegularExpressions;

namespace FitaSh;

/// <summary>The device in a <c>User-Agent</c>, in the words Analytics shows and a flag rule by device compares
/// with (<c>contract/devices.json</c>).</summary>
internal static partial class Device
{
    // what is past this is junk or an attack
    private const int Max = 512;

    [GeneratedRegex(@"bot|crawl|spider|slurp|headless|curl/|wget/|python-requests|go-http-client|httpclient|java/|lighthouse|pingdom|uptime|facebookexternalhit", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex Bot();

    /// <summary>The device, or <c>null</c> without a <c>User-Agent</c>.</summary>
    public static string? Of(string? userAgent)
    {
        if (string.IsNullOrEmpty(userAgent)) return null;
        var text = userAgent.Length > Max ? userAgent[..Max] : userAgent;
        bool Has(string word) => text.Contains(word, StringComparison.Ordinal);
        if (Bot().IsMatch(text)) return "bot";
        // the order matters: an iPad says "Mac OS X", and Android says "Linux"
        if (Has("iPad")) return "tablet";
        if (Has("iPhone") || Has("iPod")) return "mobile";
        if (Has("Android")) return Has("Mobile") ? "mobile" : "tablet";
        if (Has("Windows") || Has("CrOS") || Has("Macintosh") || Has("Mac OS X") || Has("Linux") || Has("X11")) return "desktop";
        return Has("Mobile") ? "mobile" : "other";
    }
}
