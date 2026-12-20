using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.Linq;
using System.Reflection;
using System.Text;
using System.Text.Json;
using Xunit;

namespace FitaSh.Tests;

/// <summary>The key does not show up when someone dumps an SDK object: in <c>ToString</c> (a record's writes
/// every property), in <c>JsonSerializer</c>, in whatever reads the public properties (the <c>{@options}</c>
/// of Serilog and NLog, and Fita's own redaction) or in the debugger window.</summary>
public sealed class KeyDump : ClientBase
{
    private const string Secret = "SECRET1234567890";
    private const string Whole = "fita_br_sec_" + Secret;

    private static string Attempt(Func<string?> dump)
    {
        try
        {
            return dump() ?? "";
        }
        catch (Exception)
        {
            return "";
        }
    }

    private static bool HiddenFromTheDebugger(MemberInfo m) =>
        m.GetCustomAttribute<DebuggerBrowsableAttribute>() is { State: DebuggerBrowsableState.Never };

    private static List<string> Leaks(Dictionary<string, object?> roots)
    {
        var found = new List<string>();
        var seen = new HashSet<object>(ReferenceEqualityComparer.Instance);
        var todo = new Queue<(string Path, object? Value)>(roots.Select(r => (r.Key, r.Value)));
        while (todo.TryDequeue(out var next))
        {
            var (path, o) = next;
            if (o is null || !seen.Add(o)) continue;
            var type = o.GetType();
            void Check(string how, string text)
            {
                if (text.Contains(Secret, StringComparison.Ordinal)) found.Add(path + " through " + how);
            }
            Check("ToString", Attempt(() => o is byte[] bytes ? Encoding.Latin1.GetString(bytes) : o.ToString()));
            if (o is IDictionary map)
            {
                foreach (DictionaryEntry e in map) todo.Enqueue((path + "[" + e.Key + "]", e.Value));
            }
            else if (o is IEnumerable items and not string and not byte[])
            {
                foreach (var item in items) todo.Enqueue((path + "[]", item));
            }
            else if (o is Delegate call)
            {
                todo.Enqueue((path + ".target", call.Target));
            }
            if (type.Namespace?.StartsWith("FitaSh", StringComparison.Ordinal) != true || type.Namespace.EndsWith("Tests", StringComparison.Ordinal)) continue;
            Check("JsonSerializer", Attempt(() => JsonSerializer.Serialize(o, type)));
            Check("DebuggerDisplay", type.GetCustomAttribute<DebuggerDisplayAttribute>()?.Value ?? "");
            foreach (var p in type.GetProperties().Where(p => p.GetMethod is { IsPublic: true } && p.GetIndexParameters().Length == 0))
                Check("public value " + p.Name, Attempt(() => p.GetValue(o)?.ToString()));
            for (var t = type; t is not null && t != typeof(object); t = t.BaseType)
            {
                foreach (var f in t.GetFields(BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.DeclaredOnly))
                {
                    if (!HiddenFromTheDebugger(f)) todo.Enqueue((path + "." + f.Name, f.GetValue(o)));
                }
            }
        }
        return found;
    }

    [Fact]
    public void the_key_is_in_no_dump_of_any_sdk_object()
    {
        FitaOptions? options = null;
        var c = Start(o =>
        {
            o.Key = Whole;
            options = o;
        });
        // in a log, in an error and in a metric, whole
        c.Write("info", "the options: " + options, new { options = options, list = new[] { options } });
        c.CaptureError(new InvalidOperationException("config: " + options + " " + c.Current), options);
        c.Metric("queue", 1, options, null, null);
        using (var person = c.WithUser("u_1"))
        {
            Keys.Parse("fita_br_api_" + Secret, out var refused);
            Keys.Parse(Whole + " with a space", out var malformed);
            Assert.Empty(Leaks(new()
            {
                ["options"] = options,
                ["client"] = c,
                ["person"] = person,
                ["configuration"] = c.Current,
                ["refused"] = refused,
                ["malformed"] = malformed,
            }));
        }
        Assert.True(c.Flush(TimeSpan.FromSeconds(3)));
        Assert.All(Ingest.All(), r => Assert.DoesNotContain(Secret, r.Body + r.Path + r.Query));
        // and it arrives where it has to
        Assert.Equal("Bearer " + Whole, Ingest.At("/v1/logs")[0].Headers["authorization"]);
        Assert.DoesNotContain(Secret, Warnings);
    }

    [Fact]
    public void the_options_still_read_the_key_from_json()
    {
        Assert.Contains("\"Service\":\"shop\"", JsonSerializer.Serialize(new FitaOptions { Key = Whole, Service = "shop", BeforeSend = null }, Lenient));
        var c = Start(o => o.Key = JsonSerializer.Deserialize<FitaOptions>("{\"Key\":\"" + Whole + "\"}", Lenient)!.RevealKey());
        Assert.Equal("br", c.Current!.Key.Region);
    }

    private static readonly JsonSerializerOptions Lenient = new();
}
