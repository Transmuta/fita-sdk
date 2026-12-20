using System;
using System.Diagnostics;

namespace FitaSh;

/// <summary>
/// How much longer the end of the process waits for the sending: up to 2 s in total. Whoever waited in vain
/// just before (the app's <c>Flush</c>, the host's shutdown), with Fita not answering, has already spent its
/// share, and the end does not wait again.
/// </summary>
internal sealed class ExitBudget
{
    /// <summary>The whole wait, which is also that of a <c>Flush</c> without a timeout.</summary>
    public static readonly TimeSpan Whole = TimeSpan.FromSeconds(2);

    // for how long a wait that came to nothing still counts against the wait at the end of the process
    private static readonly TimeSpan Recent = TimeSpan.FromSeconds(10);

    private readonly object _lock = new();
    private long _waitedInVain;
    private long _waitedInVainAt;

    /// <summary>What is left of the wait.</summary>
    public TimeSpan Left()
    {
        lock (_lock)
        {
            if (_waitedInVain == 0 || Time.Now - _waitedInVainAt >= Time.Ticks(Recent)) return Whole;
            var left = Whole - Stopwatch.GetElapsedTime(0, _waitedInVain);
            return left > TimeSpan.Zero ? left : TimeSpan.Zero;
        }
    }

    /// <summary>A wait that ended: one that worked gives the whole time back.</summary>
    /// <param name="ok">Whether everything was sent.</param>
    /// <param name="took">How long it took, in the unit of <see cref="Time.Now"/>.</param>
    public void Waited(bool ok, long took)
    {
        lock (_lock)
        {
            var now = Time.Now;
            var follows = now - _waitedInVainAt < Time.Ticks(Recent) + took;
            _waitedInVain = ok ? 0 : took + (follows ? _waitedInVain : 0);
            _waitedInVainAt = now;
        }
    }
}
