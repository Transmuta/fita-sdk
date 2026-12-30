using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Linq;
using System.Numerics;
using System.Text;
using System.Text.RegularExpressions;

namespace FitaSh;

/// <summary>The redaction policy (<c>contract/redact.json</c>, version 2): what is the name of a secret,
/// which values cannot be one, and whether to look for documents in text.</summary>
/// <remarks>The name is compared ignoring case, <c>-</c> and <c>_</c>. A credential counts anywhere in it
/// (<c>X-Api-Key</c>, <c>user_password</c>, <c>accesstoken</c>); personal data, only as a whole word of it
/// (<c>cardNumber</c>, and not <c>discard</c>).</remarks>
internal sealed class Policy
{
    // In English and in Portuguese.
    private static readonly string[] Credentials =
        ["senha", "password", "passwd", "secret", "token", "apikey", "privatekey", "credential", "authorization", "cookie", "csrf", "xsrf"];

    // The secret names of a parameter in a text (?code=…), which are more.
    private static readonly string[] Parameters =
        ["token", "key", "senha", "secret", "password", "passwd", "code", "signature", "sig", "auth"];

    // The last ones are those people write together.
    private static readonly HashSet<string> Personal = new(StringComparer.Ordinal)
    {
        "cartao", "cartoes", "card", "cards", "cvv", "cvvs", "cpf", "cpfs", "cnpj", "cnpjs",
        "creditcard", "creditcards", "debitcard", "debitcards", "cardnumber", "cardnumbers",
    };

    // An app has few field names, and each log asks about all of its own.
    private const int MaxKnown = 2000;
    private readonly ConcurrentDictionary<string, Rule> _known = new(StringComparer.Ordinal);
    private int _knownCount;

    private readonly HashSet<string> _allowed = new(StringComparer.Ordinal);
    private readonly string[] _added;
    private readonly Regex[] _expressions;

    public Policy(RedactOptions? options)
    {
        var o = options ?? new RedactOptions();
        Patterns = o.Patterns;
        _added = [.. (o.Fields ?? []).Where(f => f is not null).Select(Normalize).Where(n => n.Length > 0)];
        _expressions = [.. (o.FieldPatterns ?? []).Where(r => r is not null)];
        var released = new List<string>();
        foreach (var name in o.Allow ?? [])
        {
            if (name is null) continue;
            var n = Normalize(name);
            if (n.Length == 0) continue;
            _allowed.Add(n);
            if (HasAny(n, Credentials)) released.Add(name);
        }
        Released = released;
    }

    // What a name says of its value.
    private enum Rule
    {
        // it goes out
        Open,

        // hidden, except true, false and a number: prompt_tokens
        Count,

        // hidden, except true and false: password, card
        Secret,

        // always hidden: the app asked for it
        Always,
    }

    /// <summary>Whether to look for card, CPF and CNPJ numbers in text.</summary>
    public bool Patterns { get; }

    /// <summary>The credentials <c>Allow</c> lets through: the app chose it, and the SDK warns.</summary>
    public IReadOnlyList<string> Released { get; }

    /// <summary>Whether the name alone hides a value that could be a secret.</summary>
    public bool IsSecretName(string name) => RuleOf(name) != Rule.Open;

    /// <summary>Whether this value of a field with this name is hidden.</summary>
    public bool IsSecretName(string name, object? value)
    {
        if (!_known.TryGetValue(name, out var rule))
        {
            rule = RuleOf(name);
            if (_knownCount < MaxKnown && _known.TryAdd(name, rule)) System.Threading.Interlocked.Increment(ref _knownCount);
        }
        return rule switch
        {
            Rule.Open => false,
            Rule.Count => value is not (bool or int or long or double or decimal or float or short or byte or sbyte or ushort or uint or ulong or BigInteger),
            Rule.Secret => value is not bool,
            _ => true,
        };
    }

    /// <summary>The same for the bare value of a field in a text: <c>{ Count = 5 }</c>.</summary>
    public bool IsSecretField(string name, ReadOnlySpan<char> value) => Hides(RuleOf(name), value);

    /// <summary>Whether a parameter in a text has one of the secret names.</summary>
    public static bool MayBeSecretParameter(string name) => HasAny(name, Parameters);

    /// <summary>Whether this value of a parameter in a text (<c>?code=…</c>) with one of those names is
    /// hidden.</summary>
    public bool IsSecretParameter(string name, ReadOnlySpan<char> value)
    {
        var n = Normalize(name);
        if (Chosen(name, n) is { } chosen) return Hides(chosen, value);
        // Ecto's time to read the rows, whose name has "code" in it
        return !(n == "decode" && DriverText.IsTime(value)) && Hides(BuiltIn(name, Parameters), value);
    }

    private static bool Hides(Rule rule, ReadOnlySpan<char> value)
    {
        if (rule is Rule.Open or Rule.Always) return rule == Rule.Always;
        value = value.TrimEnd(",;)}]");
        if (value.Equals("true", StringComparison.OrdinalIgnoreCase) || value.Equals("false", StringComparison.OrdinalIgnoreCase)) return false;
        return rule != Rule.Count || !IsNumber(value);
    }

    // -12, 0.5
    public static bool IsNumber(ReadOnlySpan<char> value)
    {
        if (value.StartsWith("-")) value = value[1..];
        var dot = value.IndexOf('.');
        var whole = dot < 0 ? value : value[..dot];
        return IsDigits(whole) && (dot < 0 || IsDigits(value[(dot + 1)..]));
    }

    private static bool IsDigits(ReadOnlySpan<char> value) => value.Length > 0 && !value.ContainsAnyExceptInRange('0', '9');

    private Rule RuleOf(string name)
    {
        var n = Normalize(name);
        if (Chosen(name, n) is { } chosen) return chosen;
        if (!HasAny(n, Credentials) && !Words(name).Exists(Personal.Contains)) return Rule.Open;
        return BuiltIn(name, Credentials);
    }

    // What the app chose comes first: the name it lets through, and the one it hides whatever the value.
    private Rule? Chosen(string name, string normalized)
    {
        if (_allowed.Contains(normalized)) return Rule.Open;
        return HasAny(normalized, _added) || Array.Exists(_expressions, r => Matches(r, name)) ? Rule.Always : null;
    }

    // A count is a number under `tokens`, in the plural, with nothing else of a credential in the name. Any
    // other number may be the secret itself (reset_token: 482913).
    private static Rule BuiltIn(string name, string[] secrets)
    {
        var words = Words(name);
        return words.RemoveAll(w => w == "tokens") > 0 && !HasAny(string.Concat(words), secrets) ? Rule.Count : Rule.Secret;
    }

    // The words of a name: cardNumber, CPFCliente and user.card_2 have card, cpf and card.
    private static List<string> Words(string name)
    {
        var words = new List<string>();
        var start = 0;
        for (var i = 0; i <= name.Length; i++)
        {
            var letter = i < name.Length && char.IsAsciiLetter(name[i]);
            var capital = letter && i > start && char.IsAsciiLetterUpper(name[i])
                && (char.IsAsciiLetterLower(name[i - 1]) || (i + 1 < name.Length && char.IsAsciiLetterLower(name[i + 1])));
            if (letter && !capital) continue;
            if (i > start) words.Add(name[start..i].ToLowerInvariant());
            start = capital ? i : i + 1;
        }
        return words;
    }

    private static bool Matches(Regex expression, string name)
    {
        try
        {
            return expression.IsMatch(name);
        }
        catch (RegexMatchTimeoutException)
        {
            // when in doubt, hide
            return true;
        }
    }

    private static bool HasAny(string name, string[] words)
    {
        foreach (var word in words)
        {
            if (name.Contains(word, StringComparison.OrdinalIgnoreCase)) return true;
        }
        return false;
    }

    private static string Normalize(string name)
    {
        var sb = new StringBuilder(name.Length);
        foreach (var ch in name.ToLowerInvariant())
        {
            if (char.IsAsciiLetterOrDigit(ch)) sb.Append(ch);
        }
        return sb.ToString();
    }
}
