using System;
using System.Collections.Generic;
using System.IO;

namespace FitaSh;

/// <summary>
/// What makes the SDK never take the app down: each public call runs in here, and an internal error becomes a
/// warning on stderr, at most one a minute for each topic.
/// </summary>
/// <remarks>The warnings do not go through <c>ILogger</c>, so that they do not come back to Fita as
/// logs.</remarks>
/// <param name="stderr">Where the warnings go; without it, the process's stderr.</param>
internal sealed class Guard(TextWriter? stderr)
{
    private const string Prefix = "[fita]";
    private static readonly TimeSpan Quiet = TimeSpan.FromMinutes(1);

    // This thread is already in a call to the SDK: whatever the app's code calls back from here (a Fita.Info
    // inside BeforeSend) does nothing, instead of going into a loop.
    [ThreadStatic]
    private static bool _inside;

    private readonly object _lock = new();
    private readonly Dictionary<string, long> _warned = new(StringComparer.Ordinal);

    /// <summary>A warning, at most one a minute for each topic.</summary>
    public void Warn(string topic, string message)
    {
        var now = Time.Now;
        lock (_lock)
        {
            if (_warned.TryGetValue(topic, out var last) && last > now - Time.Ticks(Quiet)) return;
            _warned[topic] = now;
        }
        Print(message);
    }

    /// <summary>The warning about what Fita rejected: repeating does not fix it, and what was rejected is
    /// lost.</summary>
    public void WarnRefused(string what, int status, string code)
    {
        var hint = status switch
        {
            401 => "the key was rejected; check FITA_KEY",
            403 => "rejected (" + code + "): the plan does not include the product, the workspace is suspended, or this key cannot be used for this",
            _ when code == "redirect" => "Fita answered with a redirect (" + status + "), which is not followed: check FITA_HOST",
            _ => "rejected (" + status + " " + code + ")",
        };
        Warn("refused:" + what + ":" + status, what + ": " + hint + ". What was rejected is not sent again.");
    }

    /// <summary>One line on stderr, always (what <c>development</c> shows instead of sending).</summary>
    public void Print(string message)
    {
        try
        {
            (stderr ?? Console.Error).WriteLine(Prefix + " " + message);
        }
        catch (Exception)
        {
            // a closed stderr takes nothing down
        }
    }

    /// <summary>Runs <paramref name="fn"/>; if it throws, warns and returns
    /// <paramref name="fallback"/>.</summary>
    public T Run<T>(string name, T fallback, Func<T> fn)
    {
        if (_inside) return fallback;
        _inside = true;
        try
        {
            return fn();
        }
        catch (Exception error)
        {
            Warn("internal:" + name, "internal error in " + name + ", the app carries on: " + Errors.Message(error));
            return fallback;
        }
        finally
        {
            _inside = false;
        }
    }

    /// <summary>Runs <paramref name="fn"/>; if it throws, warns.</summary>
    public void Run(string name, Action fn) => Run<object?>(name, null, () =>
    {
        fn();
        return null;
    });

    /// <summary>Forgets what it has already warned about, for the tests that reopen the global
    /// client.</summary>
    public void Forget()
    {
        lock (_lock) _warned.Clear();
    }
}
