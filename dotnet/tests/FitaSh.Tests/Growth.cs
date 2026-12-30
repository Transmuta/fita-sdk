using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Linq;
using Xunit;

namespace FitaSh.Tests;

/// <summary>How the cost of a search is measured (<c>contract/driver_text.json</c>, <c>cost_growth</c>): by how the time
/// grows with the text, so that a slow machine passes and a quadratic rule does not.</summary>
public sealed class Growth
{
    private readonly int _part = 4;
    private readonly double _maxRatio = 8;
    private readonly int _tries = 5;
    private readonly double _maxMs = 5000;

    /// <param name="contract">The file with the numbers; without the <c>contract/</c> folder, there are the ones above.</param>
    public Growth(IReadOnlyDictionary<string, object?> contract)
    {
        if (contract.GetValueOrDefault("cost_growth") is not IReadOnlyDictionary<string, object?> growth) return;
        _part = Convert.ToInt32(growth["part"]);
        _maxRatio = Convert.ToDouble(growth["max_ratio"]);
        _tries = Convert.ToInt32(growth["tries"]);
        _maxMs = Convert.ToDouble(growth["max_ms"]);
    }

    /// <summary>A text in repeated pieces: <c>[text, times]</c>.</summary>
    public static string Join(object? pieces, int part = 1) => string.Concat(((IReadOnlyList<object?>)pieces!).Cast<IReadOnlyList<object?>>()
        .SelectMany(p => Enumerable.Repeat((string)p[0]!, Math.Max(1, Convert.ToInt32(p[1]) / part))));

    public void Check(string piece, Action<string> run) => Check((object)new object?[] { new object?[] { piece, 32_000 / piece.Length } }, run);

    public void Check(object? pieces, Action<string> run)
    {
        var whole = Join(pieces);
        var some = Join(pieces, _part);
        // the machine compiles the code on the way
        for (var i = 0; i < 3; i++) run(whole);
        var ratio = double.MaxValue;
        for (var i = 0; i < _tries && ratio > _maxRatio; i++)
        {
            var few = Time(some, run);
            var all = Time(whole, run);
            Assert.True(all < _maxMs, all + " ms");
            ratio = Math.Min(ratio, all / few);
        }
        Assert.True(ratio <= _maxRatio, ratio + " times longer, with " + _part + " times more text");
    }

    // The time of one run, as the best of some, each repeated until the clock can see it.
    private double Time(string text, Action<string> run) => Enumerable.Range(0, _tries).Min(_ =>
    {
        var started = Stopwatch.GetTimestamp();
        var took = 0.0;
        var runs = 0;
        while (took < 1)
        {
            run(text);
            runs++;
            took = Stopwatch.GetElapsedTime(started).TotalMilliseconds;
        }
        return took / runs;
    });
}
