using System;
using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Threading.Tasks;

namespace FitaSh;

/// <summary>
/// The flag rules in memory, fetched from time to time (<c>GET /v1/flags/rules</c>). With Fita unreachable,
/// the last ones that arrived apply, and the fetching waits longer each time (1 s, 2 s… 5 min).
/// </summary>
internal sealed class FlagRules
{
    // a rejected key or a plan without flags do not fix themselves: it asks again, but without hurry
    private static readonly TimeSpan AfterRefusal = TimeSpan.FromMinutes(5);
    private static readonly TimeSpan AfterInternalError = TimeSpan.FromSeconds(30);
    private readonly TaskCompletionSource _loaded = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private volatile Dictionary<string, IReadOnlyDictionary<string, object?>> _rules = new(StringComparer.Ordinal);
    private readonly Config _config;
    private readonly Guard _guard;
    private readonly Repeating _poll;
    private string? _etag;
    private TimeSpan _backoff;

    public FlagRules(Config c, Guard guard)
    {
        _config = c;
        _guard = guard;
        _poll = new Repeating("fita-flags", () => guard.Run("flags", AfterInternalError, Fetch));
    }

    /// <summary>Starts fetching, on a background thread.</summary>
    public void Start() => _poll.Start(TimeSpan.Zero);

    /// <summary>Stops fetching. The rules that arrived stay.</summary>
    public void Stop() => _poll.Stop();

    /// <summary>The rules of a flag, or <c>null</c>.</summary>
    public IReadOnlyDictionary<string, object?>? Find(string name) => _rules.GetValueOrDefault(name);

    /// <summary>The rules of every flag.</summary>
    public IReadOnlyCollection<IReadOnlyDictionary<string, object?>> All => _rules.Values;

    /// <summary>Waits for the first answer for up to <paramref name="timeout"/>. <c>true</c> if it
    /// arrived.</summary>
    public bool Wait(TimeSpan timeout) => _loaded.Task.Wait(Time.WaitMillis(timeout));

    // Fetches the rules and says how long to wait until the next time.
    private TimeSpan Fetch()
    {
        try
        {
            var headers = Headers.Bearer(_config.Key);
            if (_etag is not null) headers["if-none-match"] = _etag;
            var url = _config.Host + "/v1/flags/rules?env=" + Uri.EscapeDataString(_config.Env);
            var (status, etag, body) = ActiveSpan.Untraced(() => Http.Get(url, headers));
            if (status is 401 or 403)
            {
                _guard.WarnRefused("flags", status, "flags");
                return AfterRefusal;
            }
            if (status is >= 200 and < 300)
            {
                if (Read(Json.Parse(body)) is not { } rules)
                {
                    // the last ones stay, and without the ETag: a 304 would keep these out forever
                    _guard.Warn("flags:schema", "Fita sent the flag rules in a format this version of the SDK does not know: the last ones it understood stay. Update the FitaSh package.");
                    return NextFetch();
                }
                _rules = rules;
                _etag = etag;
            }
            else if (status != 304)
            {
                return _backoff = Http.Doubled(_backoff);
            }
            _backoff = TimeSpan.Zero;
            _loaded.TrySetResult();
            return NextFetch();
        }
        catch (Exception)
        {
            // no network, or an answer that is not JSON
            return _backoff = Http.Doubled(_backoff);
        }
    }

    // With a 10% jitter, so that the app's processes do not all ask at once.
    [SuppressMessage("Security", "CA5394", Justification = "The randomness only spreads out when the question is asked; nothing depends on it being secret.")]
    private TimeSpan NextFetch() => _config.FlagsInterval * (0.9 + Random.Shared.NextDouble() * 0.2);

    /// <summary>The flags of an answer, or <c>null</c> when its format is not one the SDK knows
    /// (<c>contract/flag_rules.json</c>).</summary>
    internal static Dictionary<string, IReadOnlyDictionary<string, object?>>? Read(object? body)
    {
        if (body is not IReadOnlyDictionary<string, object?> answer || (answer.TryGetValue("schema", out var schema) && schema is not 1L)) return null;
        var rules = new Dictionary<string, IReadOnlyDictionary<string, object?>>(StringComparer.Ordinal);
        if (answer.GetValueOrDefault("flags") is IReadOnlyList<object?> list)
        {
            foreach (var item in list)
            {
                if (Flags.IsFlagRules(item) && item is IReadOnlyDictionary<string, object?> rule) rules[(string)rule["key"]!] = rule;
            }
        }
        return rules;
    }
}
