using System;
using System.Text;
using System.Text.RegularExpressions;

namespace FitaSh;

/// <summary>Redacting a text: credentials, always, and card, CPF and CNPJ numbers, if the policy looks for
/// them.</summary>
internal static partial class Redact
{
    // Runs of 11 to 19 digits, with a dot, hyphen, slash or space between them, that do not touch an ASCII
    // letter or a digit on either side (like \b): a SHA, a UUID or a hexadecimal id does not become a
    // document. The "_" does not count as a letter (id_52998224725 stays hidden).
    [GeneratedRegex(@"(^|[^0-9A-Za-z])([0-9](?:[ ./-]?[0-9]){10,18})(?![0-9A-Za-z])", RegexOptions.CultureInvariant)]
    private static partial Regex DigitRun();

    // A URL parameter: after ?, &, ; or a space, or at the start of the text. The start matters:
    // OpenTelemetry records the query without the ? (url.query = "token=…&id=7"), and a log writes
    // "token=abc".
    //
    // The expression matches only the name and the equals sign, and the secret word is looked for in the
    // name, in the policy. With the word inside the expression, a URL with "key" repeated and no equals sign
    // made the search backtrack on every letter: 33 KB, from a single request, stopped one of the app's
    // threads for seconds.
    [GeneratedRegex(@"(?:^|[?&;\s\ufeff])([a-z0-9_-]*)=", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex Param();

    private static readonly System.Buffers.SearchValues<char> Breaks = System.Buffers.SearchValues.Create("&#\"'");

    // "Bearer <token>": 8 characters of token or more. What is only letters, and short, is a word ("Bearer
    // authentication failed"), and stays.
    [GeneratedRegex(@"(?<![A-Za-z0-9])(bearer[ \t]+)([a-z0-9._~+/=-]{8,})", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex Bearer();

    [GeneratedRegex(@"^[A-Za-z]{1,19}\.?\z", RegexOptions.CultureInvariant)]
    private static partial Regex Word();

    // A loose JWT. What comes before it cannot be from its alphabet: without this, "eyJ" repeated would
    // restart the search every three letters.
    [GeneratedRegex(@"(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]+\.eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*", RegexOptions.CultureInvariant)]
    private static partial Regex Jwt();

    // The text with the value of each parameter that has a secret name hidden.
    private static string HideParams(string text, Policy policy)
    {
        StringBuilder? output = null;
        var from = 0;
        var m = Param().Match(text);
        while (m.Success)
        {
            var name = m.Groups[1].Value;
            var at = m.Index + m.Length;
            // the name first: a value read for each `;a=` of a long text would cost its square
            if (!Policy.MayBeSecretParameter(name) || AlreadyHidden(text, at) || !policy.IsSecretParameter(name, ParameterValue(text, at)))
            {
                m = Param().Match(text, at);
                continue;
            }
            output ??= new StringBuilder(text.Length);
            output.Append(text, from, at - from).Append(Redacted);
            from = at + ParameterValue(text, at).Length;
            // the separator of the next one is not part of the value
            m = Param().Match(text, from);
        }
        return output is null ? text : output.Append(text, from, text.Length - from).ToString();
    }

    // \u0085 is a space to .NET, and to JavaScript, where the rule comes from, it is part of the value.
    private static bool EndsValue(char c) => char.IsWhiteSpace(c) && c != '\u0085';

    private static ReadOnlySpan<char> ParameterValue(string text, int at)
    {
        var end = at;
        while (end < text.Length && !Breaks.Contains(text[end]) && !EndsValue(text[end])) end++;
        return text.AsSpan(at, end - at);
    }

    // Whether the value that starts at i was already redacted as a field of an object: it is between quotes,
    // or it is a whole [redacted]. Without this, {id=7, password=x, name=Ana} would lose the comma.
    private static bool AlreadyHidden(string text, int i)
    {
        if (QuoteAt(text, i) >= 0) return true;
        if (string.CompareOrdinal(text, i, Redacted, 0, Redacted.Length) != 0) return false;
        i += Redacted.Length;
        return i == text.Length || text[i] is ',' or '}' or ']' or ')' or '"' or '\'' or '&' or '#' || EndsValue(text[i]);
    }

    /// <summary>The text without credentials (the <c>Bearer</c>, the JWT, the field of an object written in
    /// the text and the parameter with a secret name), always, and without card, CPF and CNPJ numbers when
    /// the policy looks for them. The order matters: a document replaced in the middle of a JWT would break
    /// it up, and in <c>authorization:Bearer abc</c> the field and the parameter only go up to the
    /// space. What a database driver writes (<see cref="DriverText"/>) leaves first, whatever the policy.</summary>
    public static string Text(string value, Policy policy)
    {
        var output = value.Length > MaxString ? Utf16.Cut(value, MaxString) + "…" : value;
        output = DriverText.Clean(output);
        if (output.Contains("bearer", StringComparison.OrdinalIgnoreCase))
            output = Bearer().Replace(output, m => Word().IsMatch(m.Groups[2].ValueSpan) ? m.Value : m.Groups[1].Value + Redacted);
        if (output.Contains("eyJ", StringComparison.Ordinal)) output = Jwt().Replace(output, Redacted);
        if (output.AsSpan().ContainsAny(':', '=')) output = HideFields(output, policy);
        if (policy.Patterns && output.AsSpan().IndexOfAnyInRange('0', '9') >= 0) output = DigitRun().Replace(output, Document);
        return output.Contains('=') ? HideParams(output, policy) : output;
    }

    private static bool Luhn(string digits)
    {
        var total = 0;
        for (var i = 0; i < digits.Length; i++)
        {
            var d = digits[digits.Length - 1 - i] - '0';
            if (i % 2 == 1)
            {
                d *= 2;
                if (d > 9) d -= 9;
            }
            total += d;
        }
        return total % 10 == 0;
    }

    private static bool AllSame(string d)
    {
        foreach (var ch in d)
        {
            if (ch != d[0]) return false;
        }
        return true;
    }

    private static bool CpfOk(string d)
    {
        if (AllSame(d)) return false;
        bool Check(int size)
        {
            var total = 0;
            for (var i = 0; i < size; i++) total += (d[i] - '0') * (size + 1 - i);
            var r = total * 10 % 11;
            return (r == 10 ? 0 : r) == d[size] - '0';
        }
        return Check(9) && Check(10);
    }

    private static readonly int[] Cnpj12 = [5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2];
    private static readonly int[] Cnpj13 = [6, 5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2];

    private static bool CnpjOk(string d)
    {
        if (AllSame(d)) return false;
        bool Check(int size)
        {
            var weights = size == 12 ? Cnpj12 : Cnpj13;
            var total = 0;
            for (var i = 0; i < size; i++) total += (d[i] - '0') * weights[i];
            var r = total % 11;
            return (r < 2 ? 0 : 11 - r) == d[size] - '0';
        }
        return Check(12) && Check(13);
    }

    private static string Document(Match m)
    {
        var before = m.Groups[1].Value;
        var run = m.Groups[2].Value;
        var sb = new StringBuilder(run.Length);
        foreach (var ch in run)
        {
            if (ch >= '0' && ch <= '9') sb.Append(ch);
        }
        var digits = sb.ToString();
        var n = digits.Length;
        var secret = (n == 11 && CpfOk(digits))
            || (n == 14 && CnpjOk(digits))
            // digits that are all the same (a zeroed UUID) pass Luhn, and are not a card
            || (n >= 13 && n <= 19 && !AllSame(digits) && Luhn(digits));
        return secret ? before + Redacted : m.Value;
    }
}
