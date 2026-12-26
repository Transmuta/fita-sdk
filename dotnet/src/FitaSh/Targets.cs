using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.RegularExpressions;

namespace FitaSh;

/// <summary>
/// Which addresses get the <c>traceparent</c> in the app's HTTP calls (<c>contract/targets.json</c>); none by
/// default, so that the trace's id does not go to another company.
/// </summary>
/// <param name="texts">Hosts (with or without the port), <c>*.domain</c>, beginnings of a URL, or
/// <c>*</c>.</param>
/// <param name="expressions">Expressions over the whole URL.</param>
internal sealed class Targets(IEnumerable<string?> texts, IEnumerable<Regex?> expressions)
{
    private readonly Regex[] _expressions = [.. expressions.Where(e => e is not null).Select(e => e!)];

    /// <summary>The targets in text, as they are compared.</summary>
    public IReadOnlyList<string> Texts { get; } =
        [.. texts.Where(t => !string.IsNullOrWhiteSpace(t)).Select(t => t!.Trim().ToLowerInvariant())];

    /// <summary>Whether the <c>traceparent</c> goes to this URL.</summary>
    public bool Match(Uri? url)
    {
        if (url is not { IsAbsoluteUri: true } || (Texts.Count == 0 && _expressions.Length == 0)) return false;
        var whole = url.AbsoluteUri;
        var host = url.IdnHost.ToLowerInvariant();
        foreach (var target in Texts)
        {
            if (Matches(target, whole, host, url.IsDefaultPort ? host : host + ":" + url.Port)) return true;
        }
        foreach (var expression in _expressions)
        {
            if (Finds(expression, whole)) return true;
        }
        return false;
    }

    private static bool Matches(string target, string url, string host, string hostAndPort)
    {
        if (target == "*") return true;
        if (target.StartsWith("*.", StringComparison.Ordinal)) return host.EndsWith(target[1..], StringComparison.Ordinal);
        if (!target.Contains("://", StringComparison.Ordinal)) return target == host || target == hostAndPort;
        // the beginning ends where a part of the URL ends: /v2 is not /v2x, nor example.com, example.com.other
        return url.StartsWith(target, StringComparison.OrdinalIgnoreCase)
            && (url.Length == target.Length || target.EndsWith('/') || url[target.Length] is '/' or '?' or '#');
    }

    private static bool Finds(Regex expression, string url)
    {
        try
        {
            return expression.IsMatch(url);
        }
        catch (RegexMatchTimeoutException)
        {
            return false;
        }
    }
}
