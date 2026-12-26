using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using Xunit;

namespace FitaSh.Tests;

/// <summary>The process: the unhandled error, the end and SIGTERM, in a real process (the app in
/// <c>tests/fixtures/ProcessApp</c>).</summary>
public sealed class ProcessTests : IDisposable
{
    private readonly FakeIngest _ingest = new();

    private static string App()
    {
        var here = new DirectoryInfo(AppContext.BaseDirectory);
        // the test's bin/<config>/<tfm>/: the app is in ../../fixtures/ProcessApp/bin/<config>/<tfm>/
        var tfm = here.Name;
        var config = here.Parent!.Name;
        var root = here.Parent!.Parent!.Parent!.Parent!.FullName;
        return Path.Combine(root, "fixtures", "ProcessApp", "bin", config, tfm, "ProcessApp.dll");
    }

    private Process Spawn(string mode)
    {
        var info = new ProcessStartInfo("dotnet")
        {
            RedirectStandardError = true,
            RedirectStandardOutput = true,
            UseShellExecute = false,
        };
        info.ArgumentList.Add(App());
        info.ArgumentList.Add(mode);
        foreach (var name in info.Environment.Keys.Where(k => k.StartsWith("FITA_", StringComparison.Ordinal)).ToList()) info.Environment.Remove(name);
        info.Environment["FITA_KEY"] = ClientBase.TestKey;
        info.Environment["FITA_HOST"] = _ingest.Url;
        info.Environment["FITA_SERVICE"] = "process";
        info.Environment["FITA_RELEASE"] = "r1";
        info.Environment["DOTNET_DbgEnableMiniDump"] = "0";
        // the coverage measurement gets into the child processes, and merges what they ran with what the test
        // ran wrongly
        info.Environment.Remove("CORECLR_ENABLE_PROFILING");
        return Process.Start(info)!;
    }

    private (int Code, string Stdout, string Stderr, TimeSpan Took) Run(string mode)
    {
        var watch = Stopwatch.StartNew();
        using var p = Spawn(mode);
        var stdout = p.StandardOutput.ReadToEndAsync();
        var stderr = p.StandardError.ReadToEndAsync();
        Assert.True(p.WaitForExit(20_000), "the process did not end");
        p.WaitForExit();
        return (p.ExitCode, stdout.Result, stderr.Result, watch.Elapsed);
    }

    private IReadOnlyDictionary<string, object?> LastException()
    {
        _ingest.WaitFor("/api/1/envelope/");
        var evt = _ingest.Events()[0];
        var values = (IReadOnlyList<object?>)((IReadOnlyDictionary<string, object?>)evt["exception"]!)["values"]!;
        return (IReadOnlyDictionary<string, object?>)values[^1]!;
    }

    [Fact]
    public void the_unhandled_error_is_sent_written_to_stderr_and_ends_as_without_the_sdk()
    {
        Assert.SkipUnless(OperatingSystem.IsLinux(), "the SIGABRT code is the one on Linux");
        var done = Run("crash");
        // on Linux, .NET ends the process of an unhandled error with SIGABRT: 128 + 6
        Assert.Equal(134, done.Code);
        Assert.Contains("Unhandled exception. System.InvalidOperationException: unhandled crash", done.Stderr);
        Assert.True(done.Took < TimeSpan.FromSeconds(10));
        var last = LastException();
        Assert.Equal(("System.InvalidOperationException", "unhandled crash"), ((string)last["type"]!, (string)last["value"]!));
        ContractFiles.Same(new Dictionary<string, object?> { ["type"] = "AppDomain.UnhandledException", ["handled"] = false }, last["mechanism"]);
        var frames = (IReadOnlyList<object?>)((IReadOnlyDictionary<string, object?>)last["stacktrace"]!)["frames"]!;
        Assert.Contains("Charge", (string)((IReadOnlyDictionary<string, object?>)frames[^1]!)["function"]!);
    }

    [Fact]
    public void an_error_in_a_thread_is_sent_and_ends_the_process_as_dotnet_does()
    {
        Assert.SkipUnless(OperatingSystem.IsLinux(), "the SIGABRT code is the one on Linux");
        var done = Run("thread-crash");
        Assert.Equal(134, done.Code);
        Assert.Contains("crash in the thread", done.Stderr);
        Assert.Equal("crash in the thread", LastException()["value"]);
    }

    [Fact]
    public void the_app_that_handles_its_own_error_decides()
    {
        var done = Run("handled");
        Assert.Equal(1, done.Code);
        Assert.Equal("the app handled it its own way: unhandled crash\n", done.Stderr);
        Assert.Equal(true, ((IReadOnlyDictionary<string, object?>)LastException()["mechanism"]!)["handled"]);
    }

    [Fact]
    public void the_normal_end_sends_what_is_in_the_queue()
    {
        var done = Run("exit-flush");
        Assert.Equal(0, done.Code);
        Assert.Equal(["last log"], _ingest.Items("/v1/logs").Select(l => (string)l["message"]!));
        Assert.Contains(_ingest.Points(), p => p.Name == "orders");
        Assert.Contains(_ingest.Points(), p => p.Name == "process.memory.usage");
        Assert.Equal("", done.Stderr);
    }

    [Fact]
    public void with_fita_not_answering_the_flush_and_the_end_wait_2_seconds_in_all()
    {
        _ingest.Delay = TimeSpan.FromSeconds(30);
        using var p = Spawn("flush-exit");
        // when the Flush came back, after waiting for its 2 s
        var flushed = long.Parse(p.StandardOutput.ReadLine()!);
        Assert.True(p.WaitForExit(20_000));
        var end = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() - flushed;
        Assert.Equal(0, p.ExitCode);
        Assert.True(end < 1500, $"the end waited {end} ms more");
    }

    [Fact]
    public void sigterm_sends_what_is_left_and_the_process_ends_by_the_signal()
    {
        Assert.SkipUnless(OperatingSystem.IsLinux() || OperatingSystem.IsMacOS(), "SIGTERM is a Unix signal");
        using var p = Spawn("sigterm");
        Assert.Equal("ready", p.StandardOutput.ReadLine());
        Assert.Equal(0, Kill(p.Id, 15));
        Assert.True(p.WaitForExit(10_000));
        // without the SDK, .NET ends by the signal (128 + 15), without ProcessExit
        Assert.Equal(143, p.ExitCode);
        Assert.Equal(["before the signal"], _ingest.Items("/v1/logs").Select(l => (string)l["message"]!));
    }

    [DllImport("libc", EntryPoint = "kill", SetLastError = true)]
    private static extern int Kill(int pid, int signal);

    public void Dispose() => _ingest.Dispose();
}
