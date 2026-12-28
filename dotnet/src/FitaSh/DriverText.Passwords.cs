using System;

namespace FitaSh;

/// <summary>The password in a connection address or string written in a text. The user and the host stay.</summary>
internal static partial class DriverText
{
    // scheme://user:password@host: the password may have /, : and @ in it, when the app did not encode it.
    private static string HideAddresses(string text)
    {
        var output = new Copy(text);
        // the end of the address and the next @, looked for once
        var end = 0;
        var sign = -1;
        int at;
        for (var i = IndexOf(text, "://", 0); i >= 0; i = IndexOf(text, "://", at))
        {
            at = i + 3;
            var colon = FindInAddress(text, at, "/?#@:");
            // [::1] is a host, and what comes after a host is its port
            if (colon == text.Length || text[colon] != ':' || text[at] == '[' || IsPort(text, colon + 1)) continue;
            var start = colon + 1;
            if (end < start) end = FindInAddress(text, start, "");
            if (sign < start) sign = IndexOf(text, "@", start);
            if (sign < 0) break;
            if (sign >= end)
            {
                // a password with a space in it, or no @ until the end of the address: no other one starts in it
                var spaced = IsWithSpaces(text, start, sign);
                if (spaced) output.Hide(start, sign);
                at = spaced ? sign : end;
                continue;
            }
            var last = sign;
            for (var more = FindInAddress(text, last + 1, "/?#@"); more < text.Length && text[more] == '@'; more = FindInAddress(text, last + 1, "/?#@")) last = more;
            at = last;
            if (last > start) output.Hide(start, last);
        }
        return output.End();
    }

    private static readonly System.Buffers.SearchValues<char> OutsideWithSpaces = System.Buffers.SearchValues.Create("\n\"'`<>");

    // Only a wrong address has a space there: what goes up to an @ near it, on the same line.
    private static bool IsWithSpaces(string text, int from, int sign) =>
        sign > from && sign - from <= 100 && !text.AsSpan(from, sign - from).ContainsAny(OutsideWithSpaces);

    // The first character from `from` on that ends an address, or is one of the marks.
    private static int FindInAddress(string text, int from, string marks)
    {
        while (from < text.Length && !IsOutside(text[from]) && !marks.Contains(text[from])) from++;
        return from;
    }

    private static bool IsOutside(char c) => c is '"' or '\'' or '`' or '<' or '>' || IsSpace(c);

    private static bool IsPort(string text, int at)
    {
        while (at < text.Length && char.IsAsciiDigit(text[at])) at++;
        return at == text.Length || IsOutside(text[at]) || "/?#,;)]}".Contains(text[at]);
    }

    // ----- the connection string -----

    private static readonly string[] Hosts = ["host", "server", "data source", "datasource", "address", "addr", "network address"];
    private static readonly string[] Passwords = ["password", "pwd"];

    // Host=db;Username=shop;Password=…: the rule of the parameters does not know Pwd, and stops at a space or an &,
    // which here are part of the password.
    private static string HideConnectionStrings(string text)
    {
        var output = new Copy(text);
        var known = false; // whether it is a connection string, asked once
        var done = 0;
        for (var equals = text.IndexOf('='); equals >= 0; equals = IndexOf(text, "=", Math.Max(done, equals + 1)))
        {
            if (!IsKey(text, done, equals, Passwords)) continue;
            if (!known && !(known = HasHost(text))) return text;
            var value = equals + 1;
            while (value < text.Length && text[value] == ' ') value++;
            done = EndOfValue(text, value);
            if (done > value) output.Hide(value, done);
        }
        return output.End();
    }

    private static bool HasHost(string text)
    {
        for (var equals = text.IndexOf('='); equals >= 0; equals = IndexOf(text, "=", equals + 1))
        {
            if (IsKey(text, 0, equals, Hosts)) return true;
        }
        return false;
    }

    // Whether what is before the equals sign is one of the names, in any case, as a whole word.
    private static bool IsKey(string text, int from, int equals, string[] names)
    {
        while (equals > from && text[equals - 1] == ' ') equals--;
        foreach (var name in names)
        {
            var start = equals - name.Length;
            if (start < from || !text.AsSpan(start, name.Length).Equals(name, StringComparison.OrdinalIgnoreCase)) continue;
            if (start == 0 || !(char.IsAsciiLetterOrDigit(text[start - 1]) || text[start - 1] is '_' or '-')) return true;
        }
        return false;
    }

    // Between quotes, where a quote is written twice, or up to the semicolon. At the end of the string there may be
    // none, and the value ends at the quote or the line around it.
    private static int EndOfValue(string text, int from)
    {
        if (from < text.Length && text[from] is '"' or '\'')
        {
            for (var close = from + 1; close < text.Length; close++)
            {
                if (text[close] != text[from]) continue;
                if (close + 1 == text.Length || text[close + 1] != text[from]) return close + 1;
                close++;
            }
            return text.Length;
        }
        var length = text.AsSpan(from).IndexOfAny(";\"'\r\n");
        if (length < 0) return text.Length;
        var end = from + length;
        // the backslash of a quote inside a JSON is the quote's
        while (text[end] == '"' && end > from && text[end - 1] == '\\') end--;
        return end;
    }
}
