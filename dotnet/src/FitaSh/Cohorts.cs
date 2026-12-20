using System;
using System.Collections.Generic;
using System.Threading;

namespace FitaSh;

/// <summary>
/// The cohort rule, which only the API can answer (<c>POST /v1/flags</c>): its answer is good for 60 s, and
/// until it arrives the flag decides without the cohort (the cohort rule does not match).
/// </summary>
/// <remarks>
/// The question goes into a queue and the call returns right away. The threads are few, and belong to the
/// SDK: on the app's pool, with Fita not answering, each new user tied one up until the timeout, and the
/// app's requests waited for them. The threads are born with the queue and end with it. With Fita
/// unreachable, the questions stop for a time that doubles (1 s, 2 s… 5 min), like the sending.
/// </remarks>
internal sealed class Cohorts(Config c)
{
    private const int MaxPending = 100;
    private const int MaxThreads = 4;
    private const int MaxAnswers = 10_000;
    private static readonly TimeSpan Fresh = TimeSpan.FromSeconds(60);

    private sealed record Answer(long At, IReadOnlyDictionary<string, object?> Flags);

    private readonly object _lock = new();
    private readonly Dictionary<string, Answer> _answers = new(StringComparer.Ordinal);
    private readonly HashSet<string> _pending = new(StringComparer.Ordinal);
    private readonly Queue<(string Id, Dictionary<string, object?> Context)> _queue = new();
    private int _threads;
    private TimeSpan _backoff;
    private long _resumeAt;
    private bool _closed;

    /// <summary>The answer kept for the user, if there is one. An old one also serves, while the new one does
    /// not arrive.</summary>
    /// <param name="flag">The flag's key.</param>
    /// <param name="id">The user.</param>
    /// <param name="context">The user, as it goes in the question.</param>
    public Decision? Find(string flag, string id, Dictionary<string, object?> context)
    {
        Answer? answer;
        lock (_lock)
        {
            answer = _answers.GetValueOrDefault(id);
            if (answer is null || answer.At <= Time.Now - Time.Ticks(Fresh)) Ask(id, context);
        }
        if (answer?.Flags.GetValueOrDefault(flag) is not IReadOnlyDictionary<string, object?> found || found.GetValueOrDefault("variant") is not string variant) return null;
        return new Decision(variant, found.GetValueOrDefault("value") as string ?? "");
    }

    /// <summary>Asks nothing more; the answers that arrived stay.</summary>
    public void Close()
    {
        lock (_lock) _closed = true;
    }

    // with the lock held
    private void Ask(string id, Dictionary<string, object?> context)
    {
        if (_closed || _pending.Count >= MaxPending || Time.Now < _resumeAt || !_pending.Add(id)) return;
        _queue.Enqueue((id, context));
        if (_threads >= MaxThreads) return;
        new Thread(Work) { IsBackground = true, Name = "fita-cohort" }.UnsafeStart();
        _threads++;
    }

    private void Work()
    {
        while (true)
        {
            (string Id, Dictionary<string, object?> Context) next;
            lock (_lock)
            {
                if (!_queue.TryDequeue(out next))
                {
                    _threads--;
                    return;
                }
            }
            var flags = Fetch(next.Context);
            lock (_lock)
            {
                _pending.Remove(next.Id);
                if (flags is not null)
                {
                    if (_answers.Count > MaxAnswers) _answers.Clear();
                    _answers[next.Id] = new Answer(Time.Now, flags);
                    _backoff = TimeSpan.Zero;
                }
                else if (Time.Now >= _resumeAt)
                {
                    // the others that were under way and also fail do not double the wait again
                    _backoff = Http.Doubled(_backoff);
                    _resumeAt = Time.In(_backoff);
                    _queue.Clear();
                    _pending.Clear();
                }
            }
        }
    }

    // The user's flags, or null without an answer.
    private IReadOnlyDictionary<string, object?>? Fetch(Dictionary<string, object?> context)
    {
        try
        {
            var body = Json.Bytes(new Dictionary<string, object?> { ["env"] = c.Env, ["context"] = context });
            var (status, raw) = ActiveSpan.Untraced(() => Http.PostJson(c.Host + "/v1/flags", Headers.Bearer(c.Key), body));
            if (status is < 200 or >= 300) return null;
            return (Json.Parse(raw) as IReadOnlyDictionary<string, object?>)?.GetValueOrDefault("flags") as IReadOnlyDictionary<string, object?> ?? new Dictionary<string, object?>();
        }
        catch (Exception)
        {
            return null;
        }
    }
}
