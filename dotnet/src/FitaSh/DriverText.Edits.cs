using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;

namespace FitaSh;

/// <summary>A rule that takes whole pieces out of a text, before the ones that look for a statement and for what a driver
/// says around it: a piece may have the very words that tell the others what the text is. <c>insert … values ('ana',
/// 'command {') - duplicate key</c>, read after the cut, is no longer a statement. So the others read the text twice, as it
/// came and without the pieces, and only what both of them leave stays. It is so for any rule, and none of them has to know
/// the others.</summary>
internal static partial class DriverText
{
    // A piece of a text and what goes in its place. A document that is whole: what starts inside it, as a sentence in one of
    // its values, also ends inside it.
    private readonly record struct Edit(int From, int To, string Instead, bool Whole = false);

    // The rules that read a text after another one. `found`: that one took a piece, and the text is not only the app's.
    private delegate string Others(string text, bool found);

    // What the others leave of the text and of the text without the pieces that the rule takes.
    private static string KeepBoth(string text, Func<string, List<Edit>> rule, Others others)
    {
        var edits = rule(text);
        if (edits.Count == 0) return others(text, false);
        var cut = new StringBuilder(text.Length);
        // where each edit ends in the text without the pieces
        var ends = new List<int>(edits.Count);
        var done = 0;
        foreach (var edit in edits)
        {
            cut.Append(text, done, edit.From - done).Append(edit.Instead);
            ends.Add(cut.Length);
            done = edit.To;
        }
        var without = cut.Append(text, done, text.Length - done).ToString();

        var read = others(text, true);
        var readWithout = others(without, true);
        if (read == text) return readWithout;
        if (SpansOf(text, read) is not { } spans || SpansOf(without, readWithout) is not { } spansWithout)
        {
            return Plain(text) is { } plain ? KeepBoth(plain, rule, others) : Redact.Redacted;
        }
        var more = Carried(spans, edits, ends);
        return AreIn(more, spansWithout) ? readWithout : HideSpans(without, spansWithout.Concat(more).OrderBy(span => span.From));
    }

    // The text with an x in the place of each character that `hidden` does not have, or the same one.
    private static string BlankHidden(string text, string hidden)
    {
        if (hidden == text || SpansOf(text, hidden) is not { } spans) return text;
        var output = text.ToCharArray();
        foreach (var (from, to) in spans) Array.Fill(output, 'x', from, to - from);
        return new string(output);
    }

    // What any of the readings hides. Each one read the text that came, or one as long as it, where some words are blank.
    private static string HideAny(string text, Func<string, List<(string Text, string Left)>> read)
    {
        var all = new List<(int From, int To)>();
        foreach (var (own, left) in read(text))
        {
            if (SpansOf(own, left) is not { } spans) return Plain(text) is { } plain ? HideAny(plain, read) : Redact.Redacted;
            all.AddRange(spans);
        }
        return HideSpans(text, all.OrderBy(span => span.From));
    }

    // The log of a query goes out without its colours, and an error of Npgsql's without its lines. Null when the text has
    // none, or still has one: a colour inside another leaves a new one, and taking them out one by one could take forever.
    private static string? Plain(string text)
    {
        var plain = Color().Replace(WithoutLines(text), "");
        return plain == text || plain != Color().Replace(WithoutLines(plain), "") ? null : plain;
    }

    // Which pieces of the text are not in the other, where each one became the mark; null when it is another text.
    private static List<(int From, int To)>? SpansOf(string text, string hidden)
    {
        var spans = new List<(int, int)>();
        var at = 0;
        var done = 0;
        for (var mark = IndexOf(hidden, Redact.Redacted, 0); mark >= 0; mark = IndexOf(hidden, Redact.Redacted, done))
        {
            var piece = hidden[done..mark];
            var found = done > 0 ? IndexOf(text, piece, at) : text.StartsWith(piece, StringComparison.Ordinal) ? 0 : -1;
            if (found < 0) return null;
            if (done > 0) spans.Add((at, found));
            at = found + piece.Length;
            done = mark + Redact.Redacted.Length;
        }
        var end = text.Length - (hidden.Length - done);
        if (end < at || !text.AsSpan(end).SequenceEqual(hidden.AsSpan(done)) || (done == 0 && end > 0)) return null;
        if (done > 0) spans.Add((at, end));
        return spans;
    }

    // The first reading's pieces, where they are in the text without the edits. What is inside an edit is already hidden.
    private static List<(int From, int To)> Carried(List<(int From, int To)> spans, List<Edit> edits, List<int> ends)
    {
        var more = new List<(int, int)>();
        var next = 0;
        // how further on a place after the edits already seen is
        var by = 0;
        foreach (var (from, to) in spans)
        {
            var at = from;
            for (; next < edits.Count && edits[next].From < to; next++)
            {
                var edit = edits[next];
                if (edit.From > at) more.Add((at + by, edit.From + by));
                if (edit.To > to)
                {
                    at = to;
                    break;
                }
                by = ends[next] - edit.To;
                at = edit.Whole && from >= edit.From && from < edit.To ? to : Math.Max(at, edit.To);
            }
            if (to > at) more.Add((at + by, to + by));
        }
        return more;
    }

    private static bool AreIn(List<(int From, int To)> pieces, List<(int From, int To)> others)
    {
        var seen = 0;
        foreach (var (from, to) in pieces)
        {
            while (seen < others.Count && others[seen].To < to) seen++;
            if (seen == others.Count || others[seen].From > from) return false;
        }
        return true;
    }

    private static string HideSpans(string text, IEnumerable<(int From, int To)> spans)
    {
        var output = new StringBuilder(text.Length);
        var end = 0;
        foreach (var (from, to) in spans)
        {
            if (from > end || (from == 0 && end == 0)) output.Append(text, end, from - end).Append(Redact.Redacted);
            end = Math.Max(end, to);
        }
        return output.Append(text, end, text.Length - end).ToString();
    }
}
