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
    [GeneratedRegex(@"(?:^|[?&;\n\r" + AnySpace + "])([a-z0-9_-]*)=", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex Param();

    // what ends the value of a parameter. An unusual space is part of it: nobody knows which side of it the secret is on
    private static readonly System.Buffers.SearchValues<char> Breaks = System.Buffers.SearchValues.Create("&# \t\n\r\"'");

    // The text with the value of each parameter that has a secret name covered.
    private static string HideParams(string text, Policy policy, Func<string, string> cover)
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
            var value = ParameterValue(text, at).ToString();
            output.Append(text, from, at - from).Append(cover(value));
            from = at + value.Length;
            // the separator of the next one is not part of the value
            m = Param().Match(text, from);
        }
        return output is null ? text : output.Append(text, from, text.Length - from).ToString();
    }

    private static ReadOnlySpan<char> ParameterValue(string text, int at)
    {
        var value = text.AsSpan(at);
        var end = value.IndexOfAny(Breaks);
        return end < 0 ? value : value[..end];
    }

    // Whether the value that starts at i was already redacted as a field of an object: it is between quotes,
    // or it is a whole [redacted]. Without this, {id=7, password=x, name=Ana} would lose the comma.
    private static bool AlreadyHidden(string text, int i)
    {
        if (QuoteAt(text, i) >= 0) return true;
        if (string.CompareOrdinal(text, i, Redacted, 0, Redacted.Length) != 0) return false;
        i += Redacted.Length;
        return i == text.Length || text[i] is ',' or '}' or ']' or ')' || Breaks.Contains(text[i]);
    }

    /// <summary>The text without credentials (the <c>Bearer</c>, the JWT, the field of an object written in
    /// the text and the parameter with a secret name), always, and without card, CPF and CNPJ numbers when
    /// the policy looks for them. The order matters: a document replaced in the middle of a JWT would break
    /// it up, and in <c>authorization:Bearer abc</c> the field and the parameter only go up to the
    /// space. What a database driver writes (<see cref="DriverText"/>) leaves first, whatever the policy, by what is <c>known</c> of it too.</summary>
    public static string Text(string value, Policy policy, DriverText.Known known = default)
    {
        var output = value.Length > MaxString ? Utf16.Cut(value, MaxString) + "…" : value;
        return HideSecrets(AroundSecrets(output, policy, text => DriverText.Clean(text, known)), policy);
    }

    // The secrets of a text, by the name of the field or of the parameter, and the documents.
    private static string HideSecrets(string text, Policy policy)
    {
        var output = text;
        if (output.AsSpan().ContainsAny(':', '=')) output = HideFields(output, policy, null);
        if (policy.Patterns && output.AsSpan().IndexOfAnyInRange('0', '9') >= 0) output = DigitRun().Replace(output, Document);
        if (output.Contains('=')) output = HideParams(output, policy, static _ => Redacted);
        return output.AsSpan().ContainsAny(':', '=') ? HideSpaced(output, policy, IsLongWord, static _ => Redacted) : output;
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
