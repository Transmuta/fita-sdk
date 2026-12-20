using System;
using System.Collections.Generic;

namespace FitaSh;

/// <summary>
/// The answer of <c>Fita.Flag</c> and <c>Fita.Variant</c>: decides right away, with the rules in memory,
/// keeps the variant in the user and in the trace's span, and counts the exposure once per flag and user
/// every 24 h.
/// </summary>
/// <param name="c">The configuration.</param>
/// <param name="guard">The warnings.</param>
/// <param name="people">The current user.</param>
/// <param name="expose">Sends the exposure: the flag, the variant and the user's id.</param>
internal sealed class FlagsClient(Config c, Guard guard, People people, Action<string, string, string> expose)
{
    private const int MaxExposures = 50_000;
    private static readonly TimeSpan ExposeAgain = TimeSpan.FromHours(24);
    private readonly FlagRules _rules = new(c, guard);
    private readonly Cohorts _cohorts = new(c);
    private readonly object _lock = new();
    private readonly Dictionary<string, long> _exposures = new(StringComparer.Ordinal);
    private volatile bool _closed;

    /// <summary>Starts fetching the rules; in <c>development</c>, nothing goes to Fita, not even the
    /// question.</summary>
    public void Start()
    {
        if (!c.DryRun) _rules.Start();
    }

    /// <summary>No longer talks to Fita, nor counts the exposure. Flags keep answering, with the last
    /// rules.</summary>
    public void Close()
    {
        _closed = true;
        _rules.Stop();
        _cohorts.Close();
    }

    /// <summary>Waits for the rules for up to <paramref name="timeout"/>. <c>true</c> if they
    /// arrived.</summary>
    public bool Ready(TimeSpan timeout) => !c.DryRun && _rules.Wait(timeout);

    /// <summary>The decision for the current user and the kind of the flag, or <c>null</c> without its
    /// rules.</summary>
    public (Decision Decision, string? Kind)? Decide(string name)
    {
        if (name is null || _rules.Find(name) is not { } flag) return null;
        var person = people.Current();
        var context = person?.FlagContext() ?? [];
        var fromCohort = person is not null && Flags.CitesCohort(flag) ? _cohorts.Find(name, person.Id, context) : null;
        var decision = fromCohort ?? Flags.Evaluate(flag, context);
        var variant = decision.Variant;
        person?.SetFlag(name, variant);
        ActiveSpan.Tag("flag." + name, variant);
        if (person is not null && !_closed && FirstIn24Hours(name, person.Id)) expose(name, variant, person.Id);
        return (decision, flag.GetValueOrDefault("kind") as string);
    }

    private bool FirstIn24Hours(string flag, string id)
    {
        var key = flag + "\0" + id;
        var now = Time.Now;
        lock (_lock)
        {
            if (_exposures.TryGetValue(key, out var at) && at >= now - Time.Ticks(ExposeAgain)) return false;
            if (_exposures.Count > MaxExposures) _exposures.Clear();
            _exposures[key] = now;
            return true;
        }
    }
}
