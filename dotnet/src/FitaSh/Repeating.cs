using System;
using System.Threading;
using System.Threading.Tasks;

namespace FitaSh;

/// <summary>Work that repeats on a background thread, which does not keep the process open, until
/// <see cref="Stop"/>.</summary>
/// <param name="name">The name of the thread.</param>
/// <param name="step">Does the work and says how long to wait until the next time. It must not throw: on a
/// thread, that would end the app's process.</param>
internal sealed class Repeating(string name, Func<TimeSpan> step)
{
    private readonly TaskCompletionSource _stop = new(TaskCreationOptions.RunContinuationsAsynchronously);

    /// <summary>Starts, after waiting for <paramref name="first"/>.</summary>
    public void Start(TimeSpan first) => new Thread(() =>
    {
        var delay = first;
        while (!_stop.Task.Wait(Time.WaitMillis(delay))) delay = step();
    })
    { IsBackground = true, Name = name }.UnsafeStart();

    /// <summary>Does not repeat again.</summary>
    public void Stop() => _stop.TrySetResult();
}
