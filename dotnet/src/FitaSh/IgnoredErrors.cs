using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.RegularExpressions;

namespace FitaSh;

/// <summary>The errors the app chose not to send, by the type or the message
/// (<c>contract/ignore_errors.json</c>).</summary>
/// <param name="texts">What appears in the message or in <c>Type: message</c>, with the same case.</param>
/// <param name="expressions">Expressions over either.</param>
internal sealed class IgnoredErrors(IEnumerable<string?> texts, IEnumerable<Regex?> expressions)
{
    // an empty text would ignore every error
    private readonly string[] _texts = [.. texts.Where(t => !string.IsNullOrEmpty(t)).Select(t => t!)];
    private readonly Regex[] _expressions = [.. expressions.Where(e => e is not null).Select(e => e!)];

    /// <summary>Whether this error is one of them.</summary>
    public bool Has(string type, string message)
    {
        if (_texts.Length == 0 && _expressions.Length == 0) return false;
        var whole = type + ": " + message;
        return Array.Exists(_texts, t => whole.Contains(t, StringComparison.Ordinal))
            || Array.Exists(_expressions, e => Finds(e, message) || Finds(e, whole));
    }

    private static bool Finds(Regex expression, string text)
    {
        try
        {
            return expression.IsMatch(text);
        }
        catch (RegexMatchTimeoutException)
        {
            return false;
        }
    }
}
