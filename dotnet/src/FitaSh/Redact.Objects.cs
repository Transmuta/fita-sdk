using System;
using System.Text;

namespace FitaSh;

/// <summary>An object the app turned into text before sending it: the <c>ToString</c> of a record (<c>Login {
/// Password = x, Id = 7 }</c>), a <c>JsonSerializer.Serialize</c> in the message, the dump another language
/// wrote.</summary>
/// <remarks>The field name is there, in the middle of the text, and the value disappears by the same rule as
/// fields (<see cref="Policy.IsSecretName(string)"/>). The rule is the one in <c>contract/redact.json</c>, under
/// <c>objects_about</c>. It is a single pass, forward, without regular expressions: the cost is linear in a
/// text that comes from outside.</remarks>
internal static partial class Redact
{
    // A value that was found: where it starts, and what ends it when it is loose.
    private readonly record struct FieldValue(int Start, string Stop);

    private static string HideFields(string text, Policy policy)
    {
        StringBuilder? output = null;
        var from = 0;
        var i = 0;
        while (i < text.Length)
        {
            if (!IsName(text[i]))
            {
                i++;
                continue;
            }
            var start = i;
            while (i < text.Length && IsName(text[i])) i++;
            // the name last: it is what costs the most, and almost no word in a text is a field
            if (FindValue(text, start, i) is not { } value) continue;
            var name = text[start..i];
            if (!policy.IsSecretName(name)) continue;
            var (end, hidden) = HideValue(text, value, name, policy);
            if (end == value.Start) continue;
            output ??= new StringBuilder(text.Length);
            output.Append(text, from, value.Start - from).Append(hidden);
            from = i = end;
        }
        return output is null ? text : output.Append(text, from, text.Length - from).ToString();
    }

    // The value of the field whose name is text[start..end], or null when the word is not the name of a
    // field: this is what tells an object from prose ("the token: expired yesterday").
    private static FieldValue? FindValue(string text, int start, int end)
    {
        var before = start > 0 ? text[start - 1] : '\0';
        var quote = QuoteAt(text, end);
        var quoted = quote >= 0 && before == text[quote];
        var bracket = before == '[' && end < text.Length && text[end] == ']'; // PHP's [name] =>
        var at = SkipBlanks(text, quoted ? quote + 1 : bracket ? end + 1 : end);
        var colon = false;
        if (string.CompareOrdinal(text, at, "=>", 0, 2) == 0)
        {
            at += 2;
        }
        else if (at < text.Length && text[at] is ':' or '=' && !bracket)
        {
            colon = text[at] == ':';
            at++;
        }
        else
        {
            return null;
        }
        // Token::New is a name in code, and token == x, a comparison
        if (at < text.Length && text[at] is ':' or '=') return null;
        var value = SkipBlanks(text, at);
        if (value == text.Length) return null;
        if (bracket) return new(value, "\r\n");
        // name:value stuck together is how Go writes a map; name://, a URL
        var glued = colon && value == at && string.CompareOrdinal(text, value, "//", 0, 2) != 0;
        if (quoted || glued) return new(value, ",}] \r\n");
        var opened = OpensField(before) || (before == ' ' && start >= 2 && OpensField(text[start - 2]));
        return opened || QuoteAt(text, value) >= 0 ? new(value, ",}])\r\n") : null;
    }

    // Where the value ends and what goes in its place; it ends where it starts when it cannot be a secret
    // (true, a count of tokens).
    private static (int End, string Hidden) HideValue(string text, FieldValue value, string name, Policy policy)
    {
        var start = value.Start;
        var quote = QuoteAt(text, start);
        if (quote >= 0)
        {
            var mark = text[start..(quote + 1)];
            var close = ClosingQuote(text, start, quote);
            // without the closing quote, the text was cut in the middle of the value
            return close < 0 ? (text.Length, mark + Redacted) : (close, mark + Redacted + mark);
        }
        if (text[start] is '{' or '[') return (ClosingBracket(text, start), Redacted);
        var length = text.AsSpan(start).IndexOfAny(value.Stop);
        var end = length < 0 ? text.Length : start + length;
        while (end > start && text[end - 1] == ' ') end--;
        return (policy.IsSecretField(name, text.AsSpan(start, end - start)) ? end : start, Redacted);
    }

    private static bool IsName(char c) => char.IsAsciiLetterOrDigit(c) || c is '-' or '_';

    // What comes before the name of a field.
    private static bool OpensField(char c) => c is '{' or '[' or '(' or ',';

    private static int SkipBlanks(string text, int i)
    {
        while (i < text.Length && text[i] == ' ') i++;
        return i;
    }

    private static int SkipBars(string text, int i)
    {
        while (i < text.Length && text[i] == '\\') i++;
        return i;
    }

    // Where the quote that starts at i is, after the backslashes of a JSON inside another, or -1.
    private static int QuoteAt(string text, int i)
    {
        i = SkipBars(text, i);
        return i < text.Length && text[i] is '"' or '\'' ? i : -1;
    }

    // After the quote that closes the one at quote (with the backslashes, from start): the same one, with the
    // same number of backslashes before it. -1 without it.
    private static int ClosingQuote(string text, int start, int quote)
    {
        var bars = quote - start;
        var from = quote + 1;
        while (true)
        {
            var i = text.IndexOf(text[quote], from);
            if (i < 0) return -1;
            var first = i;
            while (first > from && text[first - 1] == '\\') first--;
            if (i - first == bars) return i + 1;
            from = i + 1;
        }
    }

    // After the end of the list or object that starts at start, not counting what is between quotes; without
    // one, the end of the text.
    private static int ClosingBracket(string text, int start)
    {
        var depth = 0;
        var i = start;
        while (i < text.Length)
        {
            switch (text[i])
            {
                case '{' or '[':
                    depth++;
                    break;
                case '}' or ']':
                    if (--depth == 0) return i + 1;
                    break;
                case '"' or '\'' or '\\':
                    var quote = QuoteAt(text, i);
                    // backslashes without a quote: skip them all at once, or each one would read again the
                    // ones that are left
                    i = quote < 0 ? SkipBars(text, i) : ClosingQuote(text, i, quote);
                    if (i < 0) return text.Length;
                    continue;
                default:
                    break;
            }
            i++;
        }
        return text.Length;
    }
}
