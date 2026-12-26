using System;
using System.Collections.Generic;
using System.Text;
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
    private readonly Queue<string> _queue = new();
    private int _threads;
    private TimeSpan _backoff;
    private long _resumeAt;
    private bool _closed;

    /// <summary>Whether Fita has already answered for the user, and what it said of the flag. An old answer also
    /// serves, while the new one does not arrive.</summary>
    /// <param name="flag">The flag's key.</param>
    /// <param name="context">The user, as it goes in the question. The answer is for the whole of it: the same
    /// user on another plan may get another one.</param>
    public (bool Known, Decision? Decision) Find(string flag, Dictionary<string, object?> context)
    {
        var json = Json.Write(context);
        Answer? answer;
        lock (_lock)
        {
            answer = _answers.GetValueOrDefault(json);
            if (answer is null || answer.At <= Time.Now - Time.Ticks(Fresh)) Ask(json);
        }
        if (answer?.Flags.GetValueOrDefault(flag) is not IReadOnlyDictionary<string, object?> found || found.GetValueOrDefault("variant") is not string variant) return (answer is not null, null);
        return (true, new Decision(variant, found.GetValueOrDefault("value") as string ?? ""));
    }

    /// <summary>Asks nothing more; the answers that arrived stay.</summary>
    public void Close()
    {
        lock (_lock) _closed = true;
    }

    // with the lock held
    private void Ask(string context)
    {
        if (_closed || _pending.Count >= MaxPending || Time.Now < _resumeAt || !_pending.Add(context)) return;
        _queue.Enqueue(context);
        if (_threads >= MaxThreads) return;
        new Thread(Work) { IsBackground = true, Name = "fita-cohort" }.UnsafeStart();
        _threads++;
    }

    private void Work()
    {
        while (true)
        {
            string? next;
            lock (_lock)
            {
                if (!_queue.TryDequeue(out next))
                {
                    _threads--;
                    return;
                }
            }
            var flags = Fetch(next);
            lock (_lock)
            {
                _pending.Remove(next);
                if (flags is not null)
                {
                    if (_answers.Count > MaxAnswers) _answers.Clear();
                    _answers[next] = new Answer(Time.Now, flags);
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
    private IReadOnlyDictionary<string, object?>? Fetch(string context)
    {
        try
        {
            var body = Encoding.UTF8.GetBytes("{\"env\":" + Json.Write(c.Env) + ",\"context\":" + context + "}");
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
