using System;

namespace FitaSh;

/// <summary>The lines a database adds to its message.</summary>
internal static partial class DriverText
{
    // Postgres's, as psql, its log and most drivers write them (DETAIL, a colon and two spaces), in the languages of
    // the server Fita's customers use.
    private static readonly string[] Labels =
        ["DETAIL", "DETALHE", "DETALLE", "CONTEXT", "CONTEXTO", "QUERY", "CONSULTA", "STATEMENT", "COMANDO", "SENTENCIA"];

    private static readonly string[] Numbered = ["LINE", "LINHA", "LINEA", "LÍNEA"];

    // how far a sentence goes before its value
    private const int BeforeValue = 2000;

    private static string HideServerLines(string text)
    {
        var s = new Seeker(text);
        var output = new Copy(text);
        for (var line = s.SeekBreak(0); line < text.Length; line = s.SeekBreak(line + 1))
        {
            var value = ValueOfLine(text, AfterBreak(text, line));
            // the sentence stays when its value is already gone: it says the constraint's columns
            if (value < 0 || HiddenAlready(text, value, s.SeekBreak(value))) continue;
            var end = s.SeekBreak(value);
            while (end < text.Length && !IsAnotherLine(text, AfterBreak(text, end))) end = s.SeekBreak(end + 1);
            output.Hide(value, end);
            line = end - 1;
        }
        return output.End();
    }

    // In a text shown as code, the line break is a backslash and an n.
    private static int AfterBreak(string text, int at) => text[at] == '\n' ? at + 1 : at + 2;

    // What comes after the label of the line that starts at `at`, or -1.
    private static int ValueOfLine(string text, int at)
    {
        foreach (var label in Labels)
        {
            if (At(text, at, label) && At(text, at + label.Length, ":  ")) return at + label.Length + 3;
        }
        foreach (var label in Numbered)
        {
            if (!At(text, at, label)) continue;
            var end = AfterLineNumber(text, at + label.Length);
            if (end > at + label.Length && At(text, end, ": ")) return end + 2;
        }
        return -1;
    }

    // After a space and the number of a line, which may be hidden as one of a statement's, or `at` itself.
    private static int AfterLineNumber(string text, int at) =>
        At(text, at, " " + Redact.Redacted) ? at + 1 + Redact.Redacted.Length : AfterNumber(text, at);

    // After a space and up to nine digits, or `at` itself.
    private static int AfterNumber(string text, int at)
    {
        if (at >= text.Length || text[at] != ' ') return at;
        var end = at + 1;
        while (end < text.Length && end < at + 10 && char.IsAsciiDigit(text[end])) end++;
        return end == at + 1 ? at : end;
    }

    private static bool HiddenAlready(string text, int from, int lineEnd)
    {
        if (At(text, from, Redact.Redacted)) return true;
        var line = text.AsSpan(from, Math.Min(lineEnd - from, BeforeValue));
        return line.Contains(")=([redacted]", StringComparison.Ordinal) || line.Contains("contains ([redacted]", StringComparison.Ordinal);
    }

    // Whether the line at `at` is another one of the server's, a library's, or the stack.
    private static bool IsAnotherLine(string text, int at)
    {
        if (At(text, at, "[") || At(text, at, "(") || At(text, at, "Caused by: ")) return true;
        var end = at;
        while (end < text.Length && text[end] is ' ' or '\t') end++;
        if (end > at) return At(text, end, "at ") || At(text, end, "... ");
        while (end < text.Length && (char.IsAsciiLetterUpper(text[end]) || text[end] is 'Ç' or 'Ã' or 'É' or 'Í')) end++;
        return end - at is >= 4 and <= 12 && At(text, AfterNumber(text, end), ": ");
    }

    // ----- Npgsql -----

    private static readonly System.Buffers.SearchValues<char> OfState = System.Buffers.SearchValues.Create("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ");

    // In the message, after the state of the error and with one space (23505: …, a blank line, DETAIL: Key …), and in
    // the error turned into text, among its data. An app's own DETAIL has no state before it.
    private static string WithoutLines(string text)
    {
        var state = text.Contains("\nDETAIL: ", StringComparison.Ordinal) ? AfterState(text) : text.Length;
        var data = IndexOf(text, "\n  Exception data:", 0);
        if (state == text.Length && data < 0) return text;
        var output = new Copy(text);
        for (var line = text.IndexOf('\n'); line >= 0; line = IndexOf(text, "\n", line + 1))
        {
            var at = line + 1;
            var row = line >= state && At(text, at, "DETAIL: ") && !At(text, at, "DETAIL:  ");
            if (!row && (data < 0 || line < data || !(At(text, at, "    Detail: ") || At(text, at, "    Where: ") || At(text, at, "    InternalQuery: ")))) continue;
            // a value may have lines of its own: what comes back is the stack or the next of the data
            var end = IndexOf(text, "\n", at);
            while (end >= 0 && !IsAfterRow(text, end + 1)) end = IndexOf(text, "\n", end + 1);
            if (end < 0) end = text.Length;
            var start = line;
            while (row && start > 0 && text[start - 1] is '\n' or '\r') start--;
            output.Skip(start, end);
            line = end - 1;
        }
        return output.End();
    }

    // After the first "23505: ", five digits or capitals with a digit among them, or the end of the text.
    private static int AfterState(string text)
    {
        for (var colon = IndexOf(text, ": ", 0); colon >= 0; colon = IndexOf(text, ": ", colon + 1))
        {
            if (colon < 5 || (colon > 5 && char.IsAsciiLetterOrDigit(text[colon - 6]))) continue;
            var state = text.AsSpan(colon - 5, 5);
            if (state.ContainsAnyInRange('0', '9') && !state.ContainsAnyExcept(OfState)) return colon;
        }
        return text.Length;
    }

    private static bool IsAfterRow(string text, int at)
    {
        var start = at;
        while (at < text.Length && text[at] == ' ') at++;
        if (at == start) return false;
        if (At(text, at, "---")) return true;
        if (at < start + 2) return false;
        if (At(text, at, "at ") || At(text, at, "Exception data:")) return true;
        var end = at;
        while (end < text.Length && char.IsAsciiLetter(text[end])) end++;
        return end > at + 1 && char.IsAsciiLetterUpper(text[at]) && At(text, end, ": ");
    }
}
