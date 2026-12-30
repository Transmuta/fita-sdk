using System;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;

namespace FitaSh;

/// <summary>The secrets of a text, seen whole before anything reads the text as a statement. What hides the values of a
/// statement takes a number out of the middle of a secret (<c>token=8S-4932-joRp</c>), and what is left would no longer
/// be known as one: it would go out.</summary>
internal static partial class Redact
{
    // the colour of a terminal, also written out, which a logger puts around a word
    private const string Colour = @"(?:\u001b|\\u001b|\\x1b|\\e|\\033)\[[0-9;]{0,20}m";

    // "Bearer <token>": 8 characters of token or more. What is only letters, and short, is a word ("Bearer
    // authentication failed"), and stays.
    [GeneratedRegex("((?:(?<![A-Za-z0-9])|" + Colour + ")bearer(?:" + Colour + ")?[" + AnySpace + "]+(?:" + Colour + @")?)([a-z0-9._~+/=-]{8,})", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex Bearer();

    [GeneratedRegex(@"^[A-Za-z]{1,19}\.?\z", RegexOptions.CultureInvariant)]
    private static partial Regex Word();

    // A loose JWT. What comes before it cannot be from its alphabet: without this, "eyJ" repeated would
    // restart the search every three letters.
    [GeneratedRegex("((?<![A-Za-z0-9_-])|" + Colour + @")eyJ[A-Za-z0-9_-]+\.eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*", RegexOptions.CultureInvariant)]
    private static partial Regex Jwt();

    /// <summary>The text without its tokens, which no option releases.</summary>
    private static string HideTokens(string text)
    {
        if (text.Contains("bearer", StringComparison.OrdinalIgnoreCase))
            text = Bearer().Replace(text, m => Word().IsMatch(m.Groups[2].ValueSpan) ? m.Value : m.Groups[1].Value + Redacted);
        return text.Contains("eyJ", StringComparison.Ordinal) ? Jwt().Replace(text, "$1" + Redacted) : text;
    }

    // It stands for a character of a secret: a letter for whoever reads the text, and one that no text has.
    private const char Fill = '\ufdd0';

    [GeneratedRegex("\ufdd0+", RegexOptions.CultureInvariant)]
    private static partial Regex Filled();

    /// <summary>What <paramref name="read"/> leaves of a text, with each secret in it seen whole, and
    /// <paramref name="mark"/> in its place. In the query of a span the mark is <c>?</c>, and what else the redaction hides
    /// comes after.</summary>
    public static string AroundSecrets(string text, Policy policy, Func<string, string> read, string mark = Redacted)
    {
        var whole = DriverText.HidePasswords(HideTokens(text));
        var output = read(whole);
        var filled = output == whole ? whole : FillSecrets(whole, policy);
        if (filled == whole) return output;
        var hidden = read(filled);
        return Filled().Replace(mark == Redacted ? HideSecrets(hidden, policy) : hidden, mark);
    }

    // The text with every secret that has a number in it filled, so that nothing sees the number.
    private static string FillSecrets(string text, Policy policy)
    {
        if (!text.AsSpan().ContainsAny(':', '=')) return text;
        var output = HideParams(HideFields(text, policy, FillValue), policy, FillValue);
        return HideSpaced(output, policy, static (value, _) => LosesNumber(value), static value => new string(Fill, value.Length));
    }

    private const string PieceEnds = "\"'`\\$()[]{}<>,;|*%?";
    private static readonly System.Buffers.SearchValues<char> EndsPiece = EndsOf(PieceEnds);
    private static readonly System.Buffers.SearchValues<char> EndsWord = EndsOf(PieceEnds + ":=@&#");

    // the spaces of any kind too, and the end of a line
    private static System.Buffers.SearchValues<char> EndsOf(string signs) =>
        System.Buffers.SearchValues.Create([.. Enumerable.Range(0, char.MaxValue).Select(i => (char)i).Where(c => signs.Contains(c) || c is '\n' or '\r' || Spaces.Contains(c))]);

    // The value of a secret, filled. What a quote, a bracket, a comma or a space says of the text around it stays. What is
    // between quotes or brackets is all of it the secret's; with none, a word may be the statement's.
    private static string FillValue(string value)
    {
        if (IsNumber(value)) return value;
        var first = SkipBars(value, 0);
        var closed = first < value.Length && value[first] is '"' or '\'' or '[' or '{';
        var output = new StringBuilder(value.Length);
        for (var i = 0; i < value.Length;)
        {
            var piece = Upto(value, i, EndsPiece);
            var secret = (closed && !piece.SequenceEqual("redacted")) || HasDigit(piece);
            if (secret) output.Append(Fill, piece.Length);
            else output.Append(piece);
            i += piece.Length;
            if (i < value.Length) output.Append(value[i++]);
        }
        return output.ToString();
    }

    private static ReadOnlySpan<char> Upto(string text, int start, System.Buffers.SearchValues<char> ends)
    {
        var rest = text.AsSpan(start);
        var end = rest.IndexOfAny(ends);
        return end < 0 ? rest : rest[..end];
    }

    private static bool HasDigit(ReadOnlySpan<char> text) => text.IndexOfAnyInRange('0', '9') >= 0;

    // 12, 0.5
    private static bool IsNumber(string value) => value.Length > 0 && value[0] != '-' && Policy.IsNumber(value);

    // A number in it that is not the end of a name (t1.token): in a statement, it is hidden.
    private static bool LosesNumber(string value)
    {
        if (IsNumber(value)) return false;
        for (var i = 0; i < value.Length; i++)
        {
            if (char.IsAsciiDigit(value[i]) && (i == 0 || !(char.IsAsciiLetterOrDigit(value[i - 1]) || value[i - 1] is '_' or '.'))) return true;
        }
        return false;
    }

    // from this size on, a word with letters and digits is not prose; before a parenthesis, it is the name of a function
    private const int MinWord = 16;

    // Whether this value of a field with a secret name, after a space, is a secret, and not a word of a sentence.
    private static bool IsLongWord(string value, char next) => value.Length >= MinWord && next != '(' && HasDigit(value) && value.Any(char.IsAsciiLetter);

    // The text with the values isOne accepts, among those of a secret name and one word, covered: api_key: 8S-4932 and
    // token = 8S-4932. With a space there, the value may be prose or a column.
    private static string HideSpaced(string text, Policy policy, Func<string, char, bool> isOne, Func<string, string> cover)
    {
        StringBuilder? output = null;
        var from = 0;
        var i = 0;
        while (i < text.Length)
        {
            var name = i;
            while (i < text.Length && IsName(text[i])) i++;
            if (i == name)
            {
                i++;
                continue;
            }
            var sign = SkipBlanks(text, i);
            if (sign == text.Length || text[sign] is not (':' or '=')) continue;
            var start = SkipBlanks(text, sign + 1);
            var value = Upto(text, start, EndsWord).ToString();
            var next = start + value.Length < text.Length ? text[start + value.Length] : '\0';
            // the value may be the next name
            if (value.Length == 0 || !isOne(value, next) || !policy.IsSecretName(text[name..i])) continue;
            output ??= new StringBuilder(text.Length);
            output.Append(text, from, start - from).Append(cover(value));
            from = i = start + value.Length;
        }
        return output is null ? text : output.Append(text, from, text.Length - from).ToString();
    }
}
