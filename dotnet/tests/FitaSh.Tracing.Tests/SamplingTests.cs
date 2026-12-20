using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using OpenTelemetry.Trace;
using Xunit;

namespace FitaSh.Tracing.Tests;

/// <summary>Sampling by <c>trace_id</c>, read from <c>contract/traces.json</c> itself, with one test case per
/// case in the file, and the sampler: the child of a span of this process follows its parent, and the sampled
/// flag of a <c>traceparent</c> that arrives from outside does not decide.</summary>
[Collection("bridge")]
public sealed class Sampling
{
    private static readonly string? File = Find();

    private static string? Find()
    {
        for (var dir = new DirectoryInfo(AppContext.BaseDirectory); dir is not null; dir = dir.Parent)
        {
            var candidate = Path.Combine(dir.FullName, "contract", "traces.json");
            if (System.IO.File.Exists(candidate)) return candidate;
        }
        if (Environment.GetEnvironmentVariable("FITA_CONTRACT") == "required")
            throw new InvalidOperationException("contract/traces.json was not found, and FITA_CONTRACT=required");
        return null;
    }

    internal static IReadOnlyList<object?> Read(string section = "cases") => File is null
        ? []
        : (IReadOnlyList<object?>)((IReadOnlyDictionary<string, object?>)Json.Parse(System.IO.File.ReadAllBytes(File))!)[section]!;

    public static TheoryData<int> Cases
    {
        get
        {
            var data = new TheoryData<int>();
            for (var i = 0; i < Read().Count; i++) data.Add(i);
            return data;
        }
    }

    [Fact]
    public void the_file_has_real_cases()
    {
        Assert.SkipWhen(File is null, "without the contract/ folder");
        Assert.True(Read().Count >= 10);
    }

    [Theory]
    [MemberData(nameof(Cases))]
    public void sampled(int i)
    {
        var c = (IReadOnlyDictionary<string, object?>)Read()[i]!;
        // by the bytes: .NET refuses an all-zero id as text, and the contract uses it
        var id = ActivityTraceId.CreateFromBytes(Convert.FromHexString((string)c["trace_id"]!));
        Assert.Equal((bool)c["expected"]!, FitaProcessor.Sampled(id, Convert.ToDouble(c["rate"])));
    }

    private static SamplingDecision Decide(double rate, string traceId, ActivityContext parent = default) =>
        new FitaSampler(rate).ShouldSample(new SamplingParameters(parent, ActivityTraceId.CreateFromString(traceId), "GET /", ActivityKind.Server)).Decision;

    private static ActivityContext Parent(string traceId, bool sampled, bool remote) => new(
        ActivityTraceId.CreateFromString(traceId),
        ActivitySpanId.CreateRandom(),
        sampled ? ActivityTraceFlags.Recorded : ActivityTraceFlags.None,
        isRemote: remote);

    private const string Low = "00000000000000000000000000000001";
    private const string High = "ffffffffffffffffffffffffffffffff";

    [Fact]
    public void without_a_parent_the_trace_id_decides_and_everything_is_recorded()
    {
        Assert.Equal(SamplingDecision.RecordOnly, Decide(0, Low));
        Assert.Equal(SamplingDecision.RecordAndSample, Decide(1, High));
        Assert.Equal(SamplingDecision.RecordAndSample, Decide(0.5, Low));
        Assert.Equal(SamplingDecision.RecordOnly, Decide(0.5, High));
    }

    [Fact]
    public void a_remote_parent_marked_sampled_is_decided_by_the_trace_id()
    {
        Assert.Equal(SamplingDecision.RecordOnly, Decide(0, Low, Parent(Low, sampled: true, remote: true)));
        Assert.Equal(SamplingDecision.RecordAndSample, Decide(1, High, Parent(High, sampled: false, remote: true)));
    }

    [Fact]
    public void a_local_parent_decides_for_its_child()
    {
        Assert.Equal(SamplingDecision.RecordAndSample, Decide(0, Low, Parent(Low, sampled: true, remote: false)));
        Assert.Equal(SamplingDecision.RecordOnly, Decide(1, High, Parent(High, sampled: false, remote: false)));
    }
}
