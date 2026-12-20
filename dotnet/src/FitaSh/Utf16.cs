namespace FitaSh;

/// <summary>The text that goes out is always valid Unicode (<c>contract/text.json</c>).</summary>
internal static class Utf16
{
    /// <summary>The start of the text, up to <paramref name="max"/> positions, without leaving half a
    /// character at the end: .NET keeps an emoji in two, and a cut in the middle of it takes the whole emoji
    /// out.</summary>
    public static string Cut(string s, int max) =>
        s.Length <= max ? s : s[..(char.IsHighSurrogate(s[max - 1]) ? max - 1 : max)];
}
