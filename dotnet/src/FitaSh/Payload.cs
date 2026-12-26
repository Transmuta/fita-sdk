using System;
using System.Collections.Generic;
using System.Text;

namespace FitaSh;

/// <summary>The headers of each request. They are built at the time: no object that stays in memory keeps the
/// key as text.</summary>
internal static class Headers
{
    /// <summary>Who is sending.</summary>
    public const string UserAgent = "fita-sh-dotnet/" + Fita.Version;

    /// <summary>Those of Fita's routes, with the key in <c>Authorization</c>.</summary>
    public static Dictionary<string, string> Bearer(Key key) => new(StringComparer.OrdinalIgnoreCase)
    {
        ["authorization"] = "Bearer " + key.Reveal(),
        ["content-type"] = "application/json",
        ["user-agent"] = UserAgent,
    };

    /// <summary>Those of the error envelope, which follows Sentry's protocol.</summary>
    public static Dictionary<string, string> Sentry(Key key) => new(StringComparer.OrdinalIgnoreCase)
    {
        ["content-type"] = "application/x-sentry-envelope",
        ["x-sentry-auth"] = "Sentry sentry_version=7, sentry_key=" + key.Reveal() + ", sentry_client=" + UserAgent,
        ["user-agent"] = UserAgent,
    };
}

/// <summary>The body of a request, with the items that are already in JSON.</summary>
internal static class Payload
{
    /// <summary>The items in a list.</summary>
    public static byte[] List(List<byte[]> items) => Join("[", items, "]");

    /// <summary>The lines of an envelope.</summary>
    public static byte[] Lines(params ReadOnlySpan<byte[]> lines)
    {
        var size = lines.Length;
        foreach (var line in lines) size += line.Length;
        var output = new byte[size];
        var at = 0;
        foreach (var line in lines)
        {
            line.CopyTo(output, at);
            at += line.Length;
            output[at++] = (byte)'\n';
        }
        return output;
    }

    /// <summary>The items separated by commas, between <paramref name="before"/> and
    /// <paramref name="after"/>.</summary>
    public static byte[] Join(string before, List<byte[]> items, string after)
    {
        var size = before.Length + after.Length + Math.Max(0, items.Count - 1);
        foreach (var item in items) size += item.Length;
        var output = new byte[size];
        var at = Encoding.ASCII.GetBytes(before, output);
        for (var i = 0; i < items.Count; i++)
        {
            if (i > 0) output[at++] = (byte)',';
            items[i].CopyTo(output, at);
            at += items[i].Length;
        }
        Encoding.ASCII.GetBytes(after, output.AsSpan(at));
        return output;
    }
}
