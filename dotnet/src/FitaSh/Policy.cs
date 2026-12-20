using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;

namespace FitaSh;

/// <summary>The redaction policy: what is the name of a secret, whether to look for documents in text, and
/// what <c>Allow</c> tried to release and could not.</summary>
/// <remarks>The name is compared ignoring case, <c>-</c> and <c>_</c>, and containing the word is enough:
/// <c>X-Api-Key</c> and <c>user_password</c> are secrets.</remarks>
internal sealed class Policy
{
    // The names that never go out: no option takes one of them off the list. In English and in Portuguese.
    private static readonly string[] Always =
        ["senha", "password", "passwd", "secret", "token", "apikey", "privatekey", "credential", "authorization", "cookie", "csrf", "xsrf"];

    // The names hidden by default, which the app can release with Allow.
    private static readonly string[] ByDefault = ["cartao", "card", "cvv", "cpf", "cnpj"];

    private readonly HashSet<string> _allowed = new(StringComparer.Ordinal);
    private readonly string[] _hidden;
    private readonly Regex[] _expressions;

    public Policy(RedactOptions? options)
    {
        var o = options ?? new RedactOptions();
        Patterns = o.Patterns;
        _hidden = [.. ByDefault, .. o.Fields.Where(f => f is not null).Select(Normalize).Where(n => n.Length > 0)];
        _expressions = o.FieldPatterns.Where(r => r is not null).ToArray();
        var refused = new List<string>();
        foreach (var name in o.Allow)
        {
            if (name is null) continue;
            var n = Normalize(name);
            if (n.Length == 0) continue;
            if (HasAny(n, Always)) refused.Add(name);
            else _allowed.Add(n);
        }
        Refused = refused;
    }

    /// <summary>Whether to look for card, CPF and CNPJ numbers in text.</summary>
    public bool Patterns { get; }

    /// <summary>What <c>Allow</c> asked for and does not go out: it is a credential.</summary>
    public IReadOnlyList<string> Refused { get; }

    /// <summary>Whether the value of a field with this name is hidden.</summary>
    public bool IsSecretName(string name)
    {
        var n = Normalize(name);
        if (HasAny(n, Always)) return true;
        if (_allowed.Contains(n)) return false;
        return HasAny(n, _hidden) || Array.Exists(_expressions, r => Matches(r, name));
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

    private static bool HasAny(string normalized, string[] words)
    {
        foreach (var word in words)
        {
            if (normalized.Contains(word, StringComparison.Ordinal)) return true;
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
