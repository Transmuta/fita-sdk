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
/// then <c>info</c>), and errors are the last to leave. Each queue sends on a background thread
/// (<c>IsBackground</c>), which does not keep the process open.
/// </remarks>
/// <param name="name">The name, which goes in the thread's.</param>
/// <param name="maxItems">The maximum number of items in a request.</param>
/// <param name="maxBytes">The maximum number of bytes in a request (an item larger than that goes alone).</param>
/// <param name="maxBuffer">The limit of the queue, in bytes.</param>
/// <param name="interval">How often what was gathered goes out.</param>
/// <param name="send">Sends a batch.</param>
/// <param name="onRefused">Fita rejected a batch (the status and the code), and it was lost.</param>
/// <param name="onDropped">The queue filled up, and that many items left without being sent.</param>
internal sealed class Lane(
    string name,
    int maxItems,
    int maxBytes,
    int maxBuffer,
    TimeSpan interval,
    Func<List<byte[]>, SendResult> send,
    Action<int, string> onRefused,
    Action<int> onDropped)
{
    // how long the empty queue sleeps before looking again, if nobody wakes it up
    private const int IdleMillis = 30_000;

    private sealed class Item(byte[] data, int priority)
    {
        public readonly byte[] Data = data;
        public readonly int Priority = priority;
    }

    private readonly object _lock = new();
    private List<Item> _items = [];
    private long _bytes;
    private bool _sending;
    private bool _closed;
    private TimeSpan _backoff; // the wait after the last failure, which doubles
    private long _wakeAt; // before this, nothing goes out (the wait after the failure)
    private long? _due; // when the batch goes out, or null with the queue empty
    private Thread? _thread;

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
            _bytes += data.Length;
            if (_bytes > maxBuffer) dropped = Shed();
            var now = Time.Now;
            if (_items.Count >= maxItems || _bytes >= maxBytes) _due = now;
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
            while (_items.Count > 0 || _sending)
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
            if (_items.Count == 0 && !_sending) return;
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
                if (_bytes > target && item.Priority == priority)
                {
                    _bytes -= item.Data.Length;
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
        if (_thread is not null) return;
        // the thread does not carry the context of whoever pushed (the user, the active span) and does not
        // hold the process
        var thread = new Thread(Run) { IsBackground = true, Name = "fita-" + name };
        thread.UnsafeStart();
        _thread = thread;
    }

    // The next batch, within both maximums. The items only leave the queue after they are delivered.
    private List<Item> Take()
    {
        var batch = new List<Item>();
        long size = 0;
        foreach (var item in _items)
        {
            if (batch.Count >= maxItems) break;
            if (batch.Count > 0 && size + item.Data.Length > maxBytes) break;
            batch.Add(item);
            size += item.Data.Length;
        }
        return batch;
    }

    // The queue's thread: it sleeps until the batch is due (or until someone asks to send) and delivers it.
    private void Run()
    {
        while (true)
        {
            List<Item> batch;
            lock (_lock)
            {
                while (true)
                {
                    if (_items.Count == 0)
                    {
                        _due = null;
                        Monitor.PulseAll(_lock);
                        if (_closed)
                        {
                            _thread = null;
                            return;
                        }
                        Monitor.Wait(_lock, IdleMillis);
                        continue;
                    }
                    var at = Math.Max(_due ?? Time.Now, _wakeAt);
                    var delay = at - Time.Now;
                    if (delay <= 0) break;
                    Monitor.Wait(_lock, Time.Millis(delay));
                }
                batch = Take();
                _sending = true;
            }
            Deliver(batch);
        }
    }

    // Sends the batch: what worked and what was rejected leave the queue, and what failed stays to be tried
    // again.
    private void Deliver(List<Item> batch)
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
            _sending = false;
            var now = Time.Now;
            if (!result.Ok && result.Retry)
            {
                _backoff = Http.Doubled(_backoff);
                _wakeAt = now + Time.Ticks(result.RetryAfter ?? _backoff);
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
            // the rest goes out now, without waiting for the interval
            _due = _items.Count > 0 ? now : null;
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
