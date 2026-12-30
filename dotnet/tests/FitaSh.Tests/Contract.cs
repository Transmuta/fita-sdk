using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Reflection.Emit;
using System.Text;
using System.Text.RegularExpressions;
using Xunit;

namespace FitaSh.Tests;

/// <summary>The contract shared by every SDK (<c>contract/flags.json</c>, <c>redact.json</c>,
/// <c>keys.json</c> and <c>errors.json</c>), read from the file itself, with one test case per case in the
/// file. What depends on .NET (the format of the stack, cycles, the language's types) is in the other
/// tests.</summary>
public static class ContractFiles
{
    public static readonly string? Dir = Find();

    private static string? Find()
    {
        for (var dir = new DirectoryInfo(AppContext.BaseDirectory); dir is not null; dir = dir.Parent)
        {
            var candidate = Path.Combine(dir.FullName, "contract");
            if (File.Exists(Path.Combine(candidate, "flags.json"))) return candidate;
        }
        if (Environment.GetEnvironmentVariable("FITA_CONTRACT") == "required")
            throw new InvalidOperationException("the contract/ folder was not found, and FITA_CONTRACT=required");
        return null;
    }

    public static IReadOnlyDictionary<string, object?> Read(string name)
    {
        if (Dir is null) return new Dictionary<string, object?>();
        return (IReadOnlyDictionary<string, object?>)Json.Parse(File.ReadAllBytes(Path.Combine(Dir, name)))!;
    }

    public static TheoryData<int> Cases(string file, string list)
    {
        var data = new TheoryData<int>();
        var items = Read(file).TryGetValue(list, out var v) && v is IReadOnlyList<object?> l ? l : [];
        for (var i = 0; i < items.Count; i++) data.Add(i);
        return data;
    }

    /// <summary>A list of <c>redact.json</c>, with the cases of version 2 of the rule in the place of those it
    /// replaces.</summary>
    public static TheoryData<int, bool> RedactCases(string list)
    {
        var data = new TheoryData<int, bool>();
        if (Dir is null) return data;
        var v2 = (IReadOnlyDictionary<string, object?>)Read("redact.json")["v2"]!;
        var replaced = (IReadOnlyList<object?>)v2["replaces"]!;
        for (var i = 0; i < ((IReadOnlyList<object?>)Read("redact.json")[list]!).Count; i++)
        {
            if (!replaced.Contains(Case("redact.json", list, i).GetValueOrDefault("name"))) data.Add(i, false);
        }
        for (var i = 0; i < ((IReadOnlyList<object?>)v2[list]!).Count; i++) data.Add(i, true);
        return data;
    }

    public static IReadOnlyDictionary<string, object?> RedactCase(string list, int i, bool v2) => v2
        ? (IReadOnlyDictionary<string, object?>)((IReadOnlyList<object?>)((IReadOnlyDictionary<string, object?>)Read("redact.json")["v2"]!)[list]!)[i]!
        : Case("redact.json", list, i);

    public static IReadOnlyDictionary<string, object?> Case(string file, string list, int i) =>
        (IReadOnlyDictionary<string, object?>)((IReadOnlyList<object?>)Read(file)[list]!)[i]!;

    /// <summary>Equal as JSON: numbers compared by value, and the order of the keys ignored.</summary>
    public static void Same(object? expected, object? actual, string path = "$")
    {
        switch (expected)
        {
            case null:
                Assert.True(actual is null, $"{path}: expected null, got {Json.Write(actual)}");
                return;
            case long or double or int:
                Assert.True(actual is long or double or int, $"{path}: expected a number, got {Json.Write(actual)}");
                Assert.Equal(Convert.ToDouble(expected), Convert.ToDouble(actual));
                return;
            case IReadOnlyDictionary<string, object?> map:
                var other = Assert.IsAssignableFrom<IReadOnlyDictionary<string, object?>>(actual);
                Assert.Equal(map.Keys.OrderBy(k => k, StringComparer.Ordinal), other.Keys.OrderBy(k => k, StringComparer.Ordinal));
                foreach (var (k, v) in map) Same(v, other[k], path + "." + k);
                return;
            case IReadOnlyList<object?> list:
                var items = Assert.IsAssignableFrom<IReadOnlyList<object?>>(actual);
                Assert.Equal(list.Count, items.Count);
                for (var i = 0; i < list.Count; i++) Same(list[i], items[i], path + "[" + i + "]");
                return;
            default:
                Assert.Equal(expected, actual);
                return;
        }
    }
}

public class FlagsContract
{
    public static TheoryData<int> Buckets => ContractFiles.Cases("flags.json", "buckets");
    public static TheoryData<int> Cases => ContractFiles.Cases("flags.json", "cases");

    [Fact]
    public void the_file_has_real_cases()
    {
        Assert.SkipWhen(ContractFiles.Dir is null, "without the contract/ folder");
        Assert.True(((IReadOnlyList<object?>)ContractFiles.Read("flags.json")["cases"]!).Count > 50);
    }

    [Theory]
    [MemberData(nameof(Buckets))]
    public void bucket(int i)
    {
        var c = ContractFiles.Case("flags.json", "buckets", i);
        Assert.Equal(Convert.ToInt32(c["bucket"]), Flags.Bucket((string)c["key"]!, (string)c["id"]!));
    }

    [Theory]
    [MemberData(nameof(Cases))]
    public void evaluate(int i)
    {
        var c = ContractFiles.Case("flags.json", "cases", i);
        var d = Flags.Evaluate((IReadOnlyDictionary<string, object?>)c["flag"]!, (IReadOnlyDictionary<string, object?>)c["context"]!);
        var expected = (IReadOnlyDictionary<string, object?>)c["expected"]!;
        Assert.Equal((expected["variant"], expected["value"]), ((object?)d.Variant, (object?)d.Value));
    }
}

/// <summary>Text broken in the middle of a character (<c>contract/text.json</c>), in the UTF-16 cases, which
/// is how .NET keeps text.</summary>
public class TextContract
{
    private static TheoryData<int> Having(string list, Func<IReadOnlyDictionary<string, object?>, bool> mine)
    {
        var data = new TheoryData<int>();
        var count = ContractFiles.Read("text.json").TryGetValue(list, out var v) && v is IReadOnlyList<object?> l ? l.Count : 0;
        for (var i = 0; i < count; i++)
        {
            if (mine(ContractFiles.Case("text.json", list, i))) data.Add(i);
        }
        return data;
    }

    public static TheoryData<int> Cuts => Having("cut", c => (string?)c["units"] == "utf16");
    public static TheoryData<int> Broken => Having("broken", c => c.ContainsKey("utf16"));

    [Theory]
    [MemberData(nameof(Cuts))]
    public void the_cut_never_leaves_half_a_character(int i)
    {
        var c = ContractFiles.Case("text.json", "cut", i);
        Assert.Equal((string)c["expected"]!, Utf16.Cut((string)c["text"]!, Convert.ToInt32(c["max"])));
    }

    [Theory]
    [MemberData(nameof(Broken))]
    public void the_apps_broken_text_goes_out_whole(int i)
    {
        var c = ContractFiles.Case("text.json", "broken", i);
        var text = new string(((IReadOnlyList<object?>)c["utf16"]!).Select(n => (char)Convert.ToInt32(n)).ToArray());
        static Dictionary<string, object?> Item(string t) =>
            new() { ["message"] = t, ["fields"] = new Dictionary<string, object?> { [t] = new List<object?> { t } } };
        ContractFiles.Same(Item((string)c["expected"]!), Json.Parse(Json.Bytes(Item(text))), (string)c["name"]!);
    }
}

/// <summary>The time redaction takes. On its own: with the other tests alongside, what would be measured is
/// the machine.</summary>
[CollectionDefinition("timing", DisableParallelization = true)]
public sealed class CostCollection;

[Collection("timing")]
public class RedactCost
{
    public static TheoryData<int> Costs => ContractFiles.Cases("redact.json", "cost");
    public static TheoryData<int> ObjectCosts => ContractFiles.Cases("redact.json", "objects_cost");

    [Theory]
    [MemberData(nameof(Costs))]
    public void cost(int i) => InTime(ContractFiles.Case("redact.json", "cost", i));

    [Theory]
    [MemberData(nameof(ObjectCosts))]
    public void objects_cost(int i) => InTime(ContractFiles.Case("redact.json", "objects_cost", i));

    private static void InTime(IReadOnlyDictionary<string, object?> c)
    {
        var policy = new Policy(null);
        Assert.Equal(Growth.Join(c["expected"]), Redact.Text(Growth.Join(c["input"]), policy));
        new Growth(ContractFiles.Read("redact.json")).Check(c["input"], text => Redact.Text(text, policy));
    }
}

public class RedactContract
{
    public static TheoryData<int, bool> Texts => ContractFiles.RedactCases("text");
    public static TheoryData<int, bool> Objects => ContractFiles.RedactCases("objects");
    public static TheoryData<int, bool> FieldCases => ContractFiles.RedactCases("fields");
    public static TheoryData<int> Limits => ContractFiles.Cases("redact.json", "limits");

    [Fact]
    public void the_marker()
    {
        Assert.SkipWhen(ContractFiles.Dir is null, "without the contract/ folder");
        Assert.Equal(ContractFiles.Read("redact.json")["redacted"], Redact.Redacted);
    }

    // written out in each language, whose own may be others
    [Fact]
    public void the_spaces()
    {
        Assert.SkipWhen(ContractFiles.Dir is null, "without the contract/ folder");
        var v2 = (IReadOnlyDictionary<string, object?>)ContractFiles.Read("redact.json")["v2"]!;
        var spaces = ((IReadOnlyList<object?>)v2["spaces"]!).Select(code => (char)Convert.ToInt32((string)code!, 16)).Order().ToArray();
        var all = Enumerable.Range(0, char.MaxValue + 1).Select(code => (char)code).ToArray();
        var expression = new Regex("[" + Redact.AnySpace + "]", RegexOptions.CultureInvariant);
        Assert.Equal(spaces, all.Where(Redact.Spaces.Contains));
        Assert.Equal(spaces, all.Where(c => expression.IsMatch(c.ToString())));
    }

    [Theory]
    [MemberData(nameof(Texts))]
    public void text(int i, bool v2)
    {
        var c = ContractFiles.RedactCase("text", i, v2);
        var options = c.TryGetValue("options", out var o) ? Options((IReadOnlyDictionary<string, object?>)o!) : new RedactOptions();
        if (c.TryGetValue("patterns", out var patterns)) options.Patterns = (bool)patterns!;
        Assert.Equal(c["expected"], Redact.Text((string)c["input"]!, new Policy(options)));
    }

    [Theory]
    [MemberData(nameof(Objects))]
    public void objects(int i, bool v2)
    {
        var c = ContractFiles.RedactCase("objects", i, v2);
        var policy = new Policy(c.TryGetValue("options", out var o) ? Options((IReadOnlyDictionary<string, object?>)o!) : null);
        var clean = Redact.Text((string)c["input"]!, policy);
        Assert.Equal(c["expected"], clean);
        // again on the text already redacted, nothing changes
        Assert.Equal(clean, Redact.Text(clean, policy));
    }

    private static RedactOptions Options(IReadOnlyDictionary<string, object?> o)
    {
        var options = new RedactOptions();
        if (o.TryGetValue("fields", out var f) && f is IReadOnlyList<object?> fields)
        {
            foreach (var item in fields)
            {
                if (item is string s) options.Fields.Add(s);
                else if (item is IReadOnlyDictionary<string, object?> r) options.FieldPatterns.Add(new Regex((string)r["regex"]!));
            }
        }
        if (o.TryGetValue("allow", out var a) && a is IReadOnlyList<object?> allow)
        {
            foreach (var item in allow) options.Allow.Add((string)item!);
        }
        if (o.TryGetValue("patterns", out var p) && p is bool patterns) options.Patterns = patterns;
        return options;
    }

    [Theory]
    [MemberData(nameof(FieldCases))]
    public void fields(int i, bool v2)
    {
        var c = ContractFiles.RedactCase("fields", i, v2);
        var policy = new Policy(Options((IReadOnlyDictionary<string, object?>)c["options"]!));
        ContractFiles.Same(c["expected"], Redact.Clean(c["input"], policy));
        if (v2) Assert.Equal(((IReadOnlyList<object?>)c["released"]!).Cast<string>(), policy.Released);
    }

    [Theory]
    [MemberData(nameof(Limits))]
    public void limits(int i)
    {
        var c = ContractFiles.Case("redact.json", "limits", i);
        ContractFiles.Same(c["expected"], Redact.Clean(c["input"], new Policy(null)));
    }
}

public class RedactIdsContract
{
    public static TheoryData<int> Ids => ContractFiles.Cases("redact.json", "ids");

    [Theory]
    [MemberData(nameof(Ids))]
    public void ids(int i)
    {
        var c = ContractFiles.Case("redact.json", "ids", i);
        ContractFiles.Same(c["expected"], Redact.CleanItem((string)c["type"]!, c["input"], new Policy(null)));
    }
}

public class KeysContract
{
    public static TheoryData<int> KeyCases => ContractFiles.Cases("keys.json", "keys");
    public static TheoryData<int> Hosts => ContractFiles.Cases("keys.json", "hosts");
    public static TheoryData<int> Regions => ContractFiles.Cases("keys.json", "regions");

    [Theory]
    [MemberData(nameof(KeyCases))]
    public void key(int i)
    {
        var c = ContractFiles.Case("keys.json", "keys", i);
        var expected = (IReadOnlyDictionary<string, object?>)c["expected"]!;
        var got = Keys.Parse((string)c["input"]!, out var problem);
        if (expected.ContainsKey("error"))
        {
            Assert.Null(got);
            Assert.NotEmpty(problem);
        }
        else
        {
            Assert.Equal(((string)expected["value"]!, (string)expected["region"]!, (string)expected["kind"]!), (got!.Reveal(), got.Region, got.Kind));
        }
    }

    [Theory]
    [MemberData(nameof(Hosts))]
    public void host(int i)
    {
        var c = ContractFiles.Case("keys.json", "hosts", i);
        Assert.Equal(c["expected"], Keys.SafeHost((string)c["input"]!));
    }

    [Theory]
    [MemberData(nameof(Regions))]
    public void region(int i)
    {
        var c = ContractFiles.Case("keys.json", "regions", i);
        Assert.Equal(c["expected"], Keys.RegionHost((string)c["region"]!));
    }
}

public class ErrorsContract
{
    public static TheoryData<int> Chains => ContractFiles.Cases("errors.json", "chains");
    public static TheoryData<int> Envelopes => ContractFiles.Cases("errors.json", "envelopes");

    private static readonly ModuleBuilder Module = AssemblyBuilder
        .DefineDynamicAssembly(new AssemblyName("ErrorsContract"), AssemblyBuilderAccess.Run)
        .DefineDynamicModule("ErrorsContract");

    private static readonly Dictionary<string, Type> Types = [];

    // An error type with the name from the contract (TypeError, Error…), without a namespace, as the app
    // would have.
    private static Type ErrorType(string name)
    {
        lock (Types)
        {
            if (Types.TryGetValue(name, out var t)) return t;
            var builder = Module.DefineType(name, TypeAttributes.Public | TypeAttributes.Class, typeof(Exception));
            var ctor = builder.DefineConstructor(MethodAttributes.Public, CallingConventions.Standard, [typeof(string), typeof(Exception)]);
            var il = ctor.GetILGenerator();
            il.Emit(OpCodes.Ldarg_0);
            il.Emit(OpCodes.Ldarg_1);
            il.Emit(OpCodes.Ldarg_2);
            il.Emit(OpCodes.Call, typeof(Exception).GetConstructor([typeof(string), typeof(Exception)])!);
            il.Emit(OpCodes.Ret);
            t = builder.CreateType();
            Types[name] = t;
            return t;
        }
    }

    [Theory]
    [MemberData(nameof(Chains))]
    public void chain(int i)
    {
        var c = ContractFiles.Case("errors.json", "chains", i);
        // built from the inside out: the last of the list is the deepest cause
        Exception? error = null;
        foreach (var link in ((IReadOnlyList<object?>)c["chain"]!).Cast<IReadOnlyDictionary<string, object?>>().Reverse())
            error = (Exception)Activator.CreateInstance(ErrorType((string)link["type"]!), (string)link["value"]!, error)!;
        var got = Errors.ExceptionValues(error!).Select(v => (object?)new Dictionary<string, object?> { ["type"] = v["type"], ["value"] = v["value"] }).ToList();
        ContractFiles.Same(c["expected"], got);
    }

    [Theory]
    [MemberData(nameof(Envelopes))]
    public void envelope(int i)
    {
        var c = ContractFiles.Case("errors.json", "envelopes", i);
        var bytes = Errors.Envelope((IReadOnlyDictionary<string, object?>)c["event"]!, new Dictionary<string, object?> { ["name"] = "t", ["version"] = "0" });
        var lines = Encoding.UTF8.GetString(bytes).Split('\n');
        Assert.Equal(4, lines.Length);
        Assert.Equal("", lines[3]);
        var body = Encoding.UTF8.GetByteCount(lines[2]);
        ContractFiles.Same(new Dictionary<string, object?> { ["type"] = "event", ["length"] = (long)body }, Received.Parse(lines[1]));
        Assert.Equal(Convert.ToInt64(c["expected_length"]), body);
    }
}
