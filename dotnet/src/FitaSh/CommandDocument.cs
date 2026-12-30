using System;
using System.Collections.Frozen;
using System.Text;

namespace FitaSh;

/// <summary>A document of MongoDB without the values in it: the names of the fields stay, with the command and its
/// collection. The tracing package reads the one of a span's query the same way.</summary>
internal sealed class CommandDocument
{
    /// <summary>What goes out is at most this size.</summary>
    public const int MaxOut = 32 * 1024;

    // how long a name between quotes is
    private const int LongestName = 300;

    /// <summary>The commands whose first field has the name of the collection: <c>{"find":"users"}</c>.</summary>
    public static readonly FrozenSet<string> OnCollection = Words(
        "aggregate collmod collstats compact count create createindexes delete distinct drop dropindexes find "
        + "findandmodify insert listindexes mapreduce reindex update validate");

    /// <summary>All of them, with the names the drivers give to an operation.</summary>
    public static readonly FrozenSet<string> Commands = Words(string.Join(' ', OnCollection) + " "
        + "aborttransaction authenticate buildinfo bulkwrite committransaction connectionstatus countdocuments "
        + "createcollection createindex createuser currentop dbstats deletemany deleteone dropcollection dropdatabase "
        + "dropindex endsessions estimateddocumentcount explain findone findoneanddelete findoneandreplace "
        + "findoneandupdate getmore getparameter hello hostinfo insertmany insertone ismaster killcursors killop "
        + "listcollections listdatabases ping remove renamecollection replaceone runcommand rungetmore saslcontinue "
        + "saslstart save serverstatus startsession updatemany updateone usersinfo watch");

    private static FrozenSet<string> Words(string text) => text.Split(' ').ToFrozenSet(StringComparer.OrdinalIgnoreCase);

    private readonly string _text;
    // what the log says the command is, or an empty text
    private readonly string _said;
    // whether its first text is still to come
    private bool _first = true;

    private CommandDocument(string text, string said) => (_text, _said) = (text, said);

    /// <summary>The document without its values, or null when what is left is longer than what goes out.</summary>
    public static string? Hide(string text, string said) => new CommandDocument(text, said).Rewrite();

    private string? Rewrite()
    {
        var output = new StringBuilder();
        var done = 0;
        for (var at = 0; at < _text.Length;)
        {
            if (output.Length + at - done > MaxOut) return null;
            var (end, hides) = Read(at);
            end = Math.Min(end, _text.Length);
            if (hides)
            {
                output.Append(_text, done, at - done).Append("\"?\"");
                done = end;
            }
            at = end;
        }
        output.Append(_text, done, _text.Length - done);
        return output.Length > MaxOut ? null : output.ToString();
    }

    // Where the piece at `at` ends, and whether it goes.
    private (int End, bool Hides) Read(int at)
    {
        var c = _text[at];
        if (c is '"' or '\'') return Quoted(at, c);
        if (char.IsAsciiDigit(c is '-' or '.' ? CharAt(at + 1) : c)) return (NumberEnd(c == '-' ? at + 1 : at), true);
        if (c is not ('{' or '[') && !DriverText.IsSpace(c)) _first = false;
        var end = at;
        while (IsInWord(CharAt(end))) end++;
        return (Math.Max(end, at + 1), false);
    }

    private (int End, bool Hides) Quoted(int at, char quote)
    {
        var close = at + 1;
        while (close < _text.Length && _text[close] != quote) close += _text[close] == '\\' ? 2 : 1;
        var field = close < _text.Length && CharAt(AfterSpaces(close + 1)) == ':' && IsName(at + 1, close);
        var command = _first && field;
        _first = false;
        if (!command) return (close + 1, !field);
        var name = _text[(at + 1)..close];
        if (_said.Length > 0 && _said != name) return (close + 1, false);
        // a command that is not one is what somebody sent
        if (_said.Length > 0 && !Commands.Contains(name)) return (close + 1, true);
        // its value may be the name of the collection
        var open = AfterSpaces(AfterSpaces(close + 1) + 1);
        if (CharAt(open) is not ('"' or '\'') || !OnCollection.Contains(name)) return (close + 1, false);
        var end = _text.IndexOf(_text[open], open + 1);
        return (end > open + 1 && IsName(open + 1, end) ? end + 1 : close + 1, false);
    }

    private int NumberEnd(int at)
    {
        var i = at + 1;
        while (IsLetter(CharAt(i)) || CharAt(i) == '.') i++;
        if (_text[i - 1] is not ('e' or 'E') || CharAt(i) is not ('+' or '-') || !char.IsAsciiDigit(CharAt(i + 1))) return i;
        i++;
        while (char.IsAsciiDigit(CharAt(i))) i++;
        return i;
    }

    private bool IsName(int from, int to)
    {
        if (to == from || to - from > LongestName) return false;
        foreach (var c in _text.AsSpan(from, to - from))
        {
            if (!IsLetter(c) && c is not ('.' or '$' or ' ' or '-')) return false;
        }
        return true;
    }

    private int AfterSpaces(int at)
    {
        while (at < _text.Length && DriverText.IsSpace(_text[at])) at++;
        return at;
    }

    // The character at `at`, or a line break after the text, which is none of those looked for.
    private char CharAt(int at) => at < _text.Length ? _text[at] : '\n';

    private static bool IsInWord(char c) => IsLetter(c) || c is '$' or '@' or '#' || (c >= '\u0080' && !DriverText.IsSpace(c));

    private static bool IsLetter(char c) => char.IsAsciiLetterOrDigit(c) || c == '_';
}
