using System;
using System.Collections.Generic;
using System.Linq;

namespace FitaSh;

/// <summary>
/// The answer of <c>Fita.Flag</c> and <c>Fita.Variant</c>: decides right away, with the rules in memory,
/// keeps the variant in the user and in the trace's span, and counts the exposure once per flag, user and
/// variant every 24 h.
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
        var (decision, final) = Decide(name, flag, Context(person));
        var variant = decision.Variant;
        person?.SetFlag(name, variant);
        ActiveSpan.Tag("flag." + name, variant);
        // an answer about to change does not count: the experiment would keep the user in the wrong variant
        if (person is not null && final && !_closed && FirstIn24Hours(name, person.Id, variant)) expose(name, variant, person.Id);
        return (decision, flag.GetValueOrDefault("kind") as string);
    }

    /// <summary>Every flag decided for the current user, without counting the exposure.</summary>
    /// <param name="browser">Only those Fita marks for the browser.</param>
    public Dictionary<string, FlagDecision> DecideAll(bool browser)
    {
        var output = new Dictionary<string, FlagDecision>(StringComparer.Ordinal);
        var all = _rules.All;
        if (browser && all.Count > 0 && all.All(flag => !flag.ContainsKey("client_side")))
        {
            guard.Warn("flags:browser", "this Fita does not say which flags the browser may see: GetBrowserFlags gives none, so that no flag meant for the server shows in the page.");
            return output;
        }
        var context = Context(people.Current());
        foreach (var flag in all)
        {
            if (browser && flag.GetValueOrDefault("client_side") is not true) continue;
            var name = (string)flag["key"]!;
            var (variant, value) = Decide(name, flag, context).Decision;
            output[name] = new FlagDecision(variant, value);
        }
        return output;
    }

    private Dictionary<string, object?> Context(Scope? person) =>
        (person?.Person ?? Person.Unknown).FlagContext(person?.Id, people.Around?.Device);

    // The decision, and whether it is the one that stays: not while Fita has not said the user's cohorts.
    private (Decision Decision, bool Final) Decide(string name, IReadOnlyDictionary<string, object?> flag, Dictionary<string, object?> context)
    {
        if (!context.ContainsKey("id") || !Flags.CitesCohort(flag)) return (Flags.Evaluate(flag, context), true);
        var (known, fromCohort) = _cohorts.Find(name, context);
        return (fromCohort ?? Flags.Evaluate(flag, context), known);
    }

    private bool FirstIn24Hours(string flag, string id, string variant)
    {
        var key = flag + "\0" + id + "\0" + variant;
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
