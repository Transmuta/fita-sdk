namespace FitaSh;

/// <summary>
/// The burst cap on logs (<c>contract/burst.json</c>): a loop that logs without stopping spends the plan's GB
/// before anyone sees it. In a window that starts with its first log, at most <paramref name="max"/> go out.
/// </summary>
/// <remarks>Logs at <c>warn</c> and above have a window of their own: a flood of <c>info</c> cannot bury
/// them.</remarks>
/// <param name="max">How many logs go out in a window; 0 turns the cap off.</param>
/// <param name="period">How long the window lasts, in the unit of the <c>now</c> of
/// <see cref="Admit"/>.</param>
internal sealed class Burst(int max, long period)
{
    private readonly Window _low = new();
    private readonly Window _high = new();

    /// <summary>What the SDK says of the logs it dropped.</summary>
    public static string Message(int dropped) => "fita: " + dropped + " logs dropped by the burst cap";

    /// <summary>Whether the log written at <paramref name="now"/> goes out.</summary>
    /// <param name="now">The time.</param>
    /// <param name="high">A log at <c>warn</c> or above.</param>
    /// <param name="dropped">How many the window before it dropped, to say before this log; or 0.</param>
    public bool Admit(long now, bool high, out int dropped)
    {
        dropped = 0;
        if (max <= 0) return true;
        var window = high ? _high : _low;
        lock (window)
        {
            if (window.Start is not { } start || now >= start + period)
            {
                dropped = window.Dropped;
                window.Start = now;
                window.Count = 0;
                window.Dropped = 0;
            }
            if (window.Count < max)
            {
                window.Count++;
                return true;
            }
            window.Dropped++;
            return false;
        }
    }

    /// <summary>How many were dropped and not said yet; the window goes on, counting drops from zero.</summary>
    public int Drain() => Drain(_low) + Drain(_high);

    private static int Drain(Window window)
    {
        lock (window)
        {
            var dropped = window.Dropped;
            window.Dropped = 0;
            return dropped;
        }
    }

    private sealed class Window
    {
        public long? Start;
        public int Count;
        public int Dropped;
    }
}
