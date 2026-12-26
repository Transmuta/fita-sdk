using System;
using System.Collections.Generic;
using System.Threading;

namespace FitaSh;

/// <summary>
/// A sending queue: logs, errors, events, spans or metrics, each with its own (<see cref="Lanes"/>).
/// </summary>
/// <remarks>
/// It gathers items and sends them together, whichever comes first: the interval (1 s), the number of items
/// (500) or the size (1 MB). Without a connection, it keeps them up to the limit (10 MB on the server) and
/// tries again in 1 s, 2 s, 4 s… up to 5 min. When full, it drops the lowest priority first (<c>debug</c>,
/// then <c>info</c>), and errors are the last to leave. Each queue sends on background threads
/// (<c>IsBackground</c>), which do not keep the process open: one, or up to <paramref name="parallel"/> while
/// there is something for them to send. After a failure, a single request goes, to find out whether Fita is
/// back (<c>contract/sending.json</c>).
/// </remarks>
/// <param name="name">The name, which goes in the thread's.</param>
/// <param name="maxItems">The maximum number of items in a request.</param>
/// <param name="maxBytes">The maximum number of bytes in a request (an item larger than that goes alone).</param>
/// <param name="maxBuffer">The limit of the queue, in bytes.</param>
/// <param name="interval">How often what was gathered goes out.</param>
/// <param name="send">Sends a batch.</param>
/// <param name="onRefused">Fita rejected a batch (the status and the code), and it was lost.</param>
/// <param name="onDropped">The queue filled up, and that many items left without being sent.</param>
/// <param name="parallel">How many requests at the same time.</param>
internal sealed class Lane(
    string name,
    int maxItems,
    int maxBytes,
    int maxBuffer,
    TimeSpan interval,
    Func<List<byte[]>, SendResult> send,
    Action<int, string> onRefused,
    Action<int> onDropped,
    int parallel = 1)
{
    // how long the empty queue sleeps before looking again, if nobody wakes it up
    private const int IdleMillis = 30_000;

    private sealed class Item(byte[] data, int priority)
    {
        public readonly byte[] Data = data;
        public readonly int Priority = priority;
        public bool Sending;
    }

    private readonly object _lock = new();
    private List<Item> _items = [];
    private long _bytes;
    private int _waiting; // the items not being sent yet
    private int _requests; // under way
    private int _idle; // threads with nothing to do
    private int _failures; // tells the requests that were under way in a failure from the ones after it
    private bool _closed;
    private TimeSpan _backoff; // the wait after the last failure, which doubles
    private long _wakeAt; // before this, nothing goes out (the wait after the failure)
    private long? _due; // when the batch goes out, or null with the queue empty
    private int _threads;

    /// <summary>How many items are waiting to be sent.</summary>
    public int Size
    {
        get
        {
            lock (_lock) return _items.Count;
        }
    }

    /// <summary>One more item, already in JSON. <paramref name="priority"/>: 0 debug, 1 info, 2 warning, 3
    /// error.</summary>
    public void Push(byte[] data, int priority)
    {
        var dropped = 0;
        lock (_lock)
        {
            if (_closed) return;
            _items.Add(new Item(data, priority));
            _waiting++;
            _bytes += data.Length;
            if (_bytes > maxBuffer) dropped = Shed();
            var now = Time.Now;
            if (_waiting >= maxItems || _bytes >= maxBytes) _due = now;
            else _due ??= now + Time.Ticks(interval);
            EnsureThread();
            Monitor.PulseAll(_lock);
        }
        if (dropped > 0) onDropped(dropped);
    }

    /// <summary>Asks to send now and waits for the queue to empty until the deadline. <c>true</c> if it
    /// emptied.</summary>
    public bool Flush(long deadline)
    {
        lock (_lock)
        {
            RequestFlush();
            while (_items.Count > 0 || _requests > 0)
            {
                var left = deadline - Time.Now;
                if (left <= 0) return false;
                Monitor.Wait(_lock, Time.Millis(left));
            }
            return true;
        }
    }

    /// <summary>Asks to send now, without waiting. A queue that failed a moment ago tries again, without
    /// sitting out the wait.</summary>
    public void RequestFlush()
    {
        lock (_lock)
        {
            if (_items.Count == 0 && _requests == 0) return;
            _wakeAt = 0;
            _due = Time.Now;
            EnsureThread();
            Monitor.PulseAll(_lock);
        }
    }

    /// <summary>Accepts nothing more; what is already in the queue can still go out through a
    /// flush.</summary>
    public void Close()
    {
        lock (_lock)
        {
            _closed = true;
            Monitor.PulseAll(_lock);
        }
    }

    // Full: the lowest priority leaves, from the oldest to the newest, until the queue is at 90% of the
    // limit.
    private int Shed()
    {
        var target = maxBuffer * 0.9;
        var dropped = 0;
        for (var priority = 0; priority < 4; priority++)
        {
            if (_bytes <= target) break;
            var keep = new List<Item>(_items.Count);
            foreach (var item in _items)
            {
                if (_bytes > target && item.Priority == priority && !item.Sending)
                {
                    _bytes -= item.Data.Length;
                    _waiting--;
                    dropped++;
                }
                else
                {
                    keep.Add(item);
                }
            }
            _items = keep;
        }
        return dropped;
    }

    private void EnsureThread()
    {
        // one more only when those that are there have too much to do
        if (_threads > 0 && (_threads >= parallel || _idle * maxItems >= _waiting)) return;
        // the thread does not carry the context of whoever pushed (the user, the active span) and does not
        // hold the process
        new Thread(Run) { IsBackground = true, Name = "fita-" + name }.UnsafeStart();
        _threads++;
    }

    // The next batch, within both maximums. The items only leave the queue after they are delivered.
    private List<Item> Take()
    {
        var batch = new List<Item>();
        long size = 0;
        foreach (var item in _items)
        {
            if (item.Sending) continue;
            if (batch.Count >= maxItems) break;
            if (batch.Count > 0 && size + item.Data.Length > maxBytes) break;
            batch.Add(item);
            size += item.Data.Length;
            item.Sending = true;
        }
        _waiting -= batch.Count;
        _requests++;
        return batch;
    }

    // A thread of the queue: it sleeps until a batch is due (or until someone asks to send) and delivers it.
    private void Run()
    {
        while (true)
        {
            List<Item> batch;
            int failures;
            lock (_lock)
            {
                if (!WaitForBatch())
                {
                    _threads--;
                    return;
                }
                batch = Take();
                failures = _failures;
            }
            Deliver(batch, failures);
        }
    }

    // With the lock held, until there is something to send. False: this thread is no longer needed.
    private bool WaitForBatch()
    {
        while (true)
        {
            int millis;
            if (_waiting == 0)
            {
                _due = null;
                if (_closed) return false;
                millis = IdleMillis;
            }
            else if (_requests > 0 && _backoff > TimeSpan.Zero)
            {
                // the one that finds out whether Fita is back
                millis = IdleMillis;
            }
            else
            {
                var delay = Math.Max(_due ?? Time.Now, _wakeAt) - Time.Now;
                if (delay <= 0) return true;
                millis = Time.Millis(delay);
            }
            _idle++;
            var woken = Monitor.Wait(_lock, millis);
            _idle--;
            // a quiet queue keeps one thread
            if (!woken && _waiting == 0 && _threads > 1) return false;
        }
    }

    // Sends the batch: what worked and what was rejected leave the queue, and what failed stays to be tried
    // again.
    private void Deliver(List<Item> batch, int failures)
    {
        SendResult result;
        try
        {
            var data = new List<byte[]>(batch.Count);
            foreach (var item in batch) data.Add(item.Data);
            result = send(data);
        }
        catch (Exception)
        {
            result = SendResult.Again;
        }
        lock (_lock)
        {
            _requests--;
            var now = Time.Now;
            if (!result.Ok && result.Retry)
            {
                foreach (var item in batch) item.Sending = false;
                _waiting += batch.Count;
                // the others that were under way and also fail do not double the wait again
                if (failures == _failures)
                {
                    _failures++;
                    _backoff = Http.Doubled(_backoff);
                    _wakeAt = now + Time.Ticks(result.RetryAfter ?? _backoff);
                }
                _due = now;
                Monitor.PulseAll(_lock);
                return;
            }
            _backoff = TimeSpan.Zero;
            _wakeAt = 0;
            var sent = new HashSet<Item>(batch, ReferenceEqualityComparer.Instance);
            var keep = new List<Item>(_items.Count);
            foreach (var item in _items)
            {
                if (sent.Contains(item)) _bytes -= item.Data.Length;
                else keep.Add(item);
            }
            _items = keep;
            if (_waiting > 0) EnsureThread();
            // the rest goes out now, without waiting for the interval
            _due = _waiting > 0 ? now : null;
            Monitor.PulseAll(_lock);
        }
        if (result.Ok) return;
        try
        {
            onRefused(result.Status, result.Code);
        }
        catch (Exception)
        {
            // the warning never takes the queue down
        }
    }
}
