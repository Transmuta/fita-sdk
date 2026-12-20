using System;
using System.Diagnostics;
using System.Globalization;

namespace FitaSh;

/// <summary>The time of what goes out (the clock's) and that of the waits (the process counter's, which does
/// not go backwards when someone sets the machine's clock).</summary>
internal static class Time
{
    /// <summary>The time as text, as Fita and Sentry read it.</summary>
    public static string Iso(DateTimeOffset when) =>
        when.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", CultureInfo.InvariantCulture);

    /// <summary>The time in seconds since 1970, as the Sentry event asks.</summary>
    public static double Unix(DateTimeOffset when) => when.ToUnixTimeMilliseconds() / 1000.0;

    /// <summary>Now, on the process counter.</summary>
    public static long Now => Stopwatch.GetTimestamp();

    /// <summary>A duration in the unit of <see cref="Now"/>.</summary>
    public static long Ticks(TimeSpan span) => (long)(span.TotalSeconds * Stopwatch.Frequency);

    /// <summary><paramref name="wait"/> from now, in the unit of <see cref="Now"/>. With a huge timeout (the
    /// <c>TimeSpan.MaxValue</c> of someone who wants to wait forever), it stops at the largest number that
    /// fits: without this, the sum would wrap around, and the deadline would have already passed.</summary>
    public static long In(TimeSpan wait)
    {
        var now = Now;
        return now + Math.Clamp(Ticks(wait), 0, long.MaxValue - now);
    }

    /// <summary>What is left, in milliseconds, for a <c>Monitor.Wait</c>: it rounds up and fits in its
    /// <c>int</c>.</summary>
    public static int Millis(long ticks) =>
        ticks <= 0 ? 0 : (int)Math.Min(int.MaxValue, ticks / (Stopwatch.Frequency / 1000) + 1);

    /// <summary>A wait the app chose, within what .NET accepts: it refuses, with an error, a negative one and
    /// one of more than 24 days.</summary>
    public static int WaitMillis(TimeSpan wait) => (int)Math.Clamp(wait.TotalMilliseconds, 0, int.MaxValue);
}
