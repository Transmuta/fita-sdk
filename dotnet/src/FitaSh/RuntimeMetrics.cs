using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Threading;

namespace FitaSh;

/// <summary>
/// The process metrics, with OpenTelemetry's names: the memory, the CPU, the GC collections and the thread
/// pool. Only what .NET already measures, read once per send.
/// </summary>
/// <remarks>The machine's (<c>system.*</c>) are left out: inside a container, the process sees the host's CPU
/// and memory. The collector is what sends them.</remarks>
internal sealed class RuntimeMetrics(Aggregator metrics)
{
    private static readonly string[] Generations = ["gen0", "gen1", "gen2"];

    private TimeSpan _cpu = Environment.CpuUsage.TotalTime;
    private long _at = Stopwatch.GetTimestamp();
    private readonly int[] _collections = Collections();

    /// <summary>Records the current numbers.</summary>
    public void Read()
    {
        var cpu = Environment.CpuUsage.TotalTime;
        var now = Stopwatch.GetTimestamp();
        var elapsed = Stopwatch.GetElapsedTime(_at, now);
        if (elapsed > TimeSpan.Zero)
        {
            metrics.Record("process.cpu.utilization", Math.Clamp((cpu - _cpu) / elapsed / Environment.ProcessorCount, 0, 1), unit: "1");
        }
        _cpu = cpu;
        _at = now;

        metrics.Record("process.memory.usage", Environment.WorkingSet, unit: "By");

        var collections = Collections();
        for (var i = 0; i < collections.Length; i++)
        {
            var since = collections[i] - _collections[i];
            _collections[i] = collections[i];
            if (since > 0) metrics.Record("dotnet.gc.collections", since, new Dictionary<string, object?> { ["gc.heap.generation"] = Generations[i] }, MetricType.Counter);
        }
        // before the first collection, .NET does not have the number yet
        var heap = GC.GetGCMemoryInfo();
        if (heap.Index > 0) metrics.Record("dotnet.gc.last_collection.heap.size", heap.HeapSizeBytes, unit: "By");

        metrics.Record("dotnet.thread_pool.thread.count", ThreadPool.ThreadCount);
        metrics.Record("dotnet.thread_pool.queue.length", ThreadPool.PendingWorkItemCount);
    }

    // The collections of each generation. .NET also counts one generation's in the lower ones, which it
    // collects along with it: here, each counts only once, in the highest, as in .NET's own metric.
    private static int[] Collections()
    {
        var counts = new int[Generations.Length];
        for (var i = 0; i < counts.Length; i++)
        {
            counts[i] = GC.CollectionCount(i) - (i + 1 < counts.Length ? GC.CollectionCount(i + 1) : 0);
        }
        return counts;
    }
}
