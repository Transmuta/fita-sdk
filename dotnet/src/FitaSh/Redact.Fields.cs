using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Linq;
using System.Reflection;

namespace FitaSh;

/// <summary>Reading the app's objects, which can throw at any step.</summary>
internal static partial class Redact
{
    /// <summary>The fields of an app object: a dictionary, or the public properties of an object (an
    /// anonymous type, for example). Never throws: a property that throws becomes <see cref="Unreadable"/>,
    /// and only it; a collection that throws midway keeps what it already gave.</summary>
    public static Dictionary<string, object?> Fields(object? fields, int limit = MaxKeys * 2)
    {
        var output = new Dictionary<string, object?>(StringComparer.Ordinal);
        if (fields is null) return output;
        try
        {
            foreach (var (key, value) in Entries(fields, limit, Attempt)) output[key] = value;
        }
        catch (Exception)
        {
            // what cannot be read is left out
        }
        return output;
    }

    private static object? Attempt(PropertyInfo property, object owner)
    {
        try
        {
            return property.GetValue(owner);
        }
        catch (Exception)
        {
            return Unreadable;
        }
    }

    // The pairs of an object that becomes a map. `read` reads a property.
    private static IEnumerable<(string Key, object? Value)> Entries(object v, int limit, Func<PropertyInfo, object, object?> read) => v switch
    {
        IDictionary dictionary => DictionaryEntries(dictionary).Take(limit),
        IEnumerable<KeyValuePair<string, object?>> pairs => pairs.Take(limit).Where(kv => kv.Key is not null).Select(kv => (kv.Key, kv.Value)),
        IEnumerable<KeyValuePair<string, string?>> texts => texts.Take(limit).Where(kv => kv.Key is not null).Select(kv => (kv.Key, (object?)kv.Value)),
        _ => Properties(v).Take(limit).Select(p => (p.Name, read(p, v))),
    };

    private static IEnumerable<(string, object?)> DictionaryEntries(IDictionary dictionary)
    {
        foreach (DictionaryEntry entry in dictionary) yield return (entry.Key as string ?? Str(entry.Key), entry.Value);
    }

    // Whether the value declares itself a list of pairs with another type of value: ASP.NET Core's headers,
    // JsonObject, JObject. As an ordinary list, each pair would become the text "[Cookie, session=…]", and
    // the name would hide nothing.
    [UnconditionalSuppressMessage("Trimming", "IL2075", Justification = "An interface the trimmer removed is not seen, and the value carries on as a list.")]
    private static bool HoldsPairs(object v) => v.GetType().GetInterfaces()
        .Any(i => i.IsGenericType && i.GetGenericTypeDefinition() == typeof(IEnumerable<>) && IsPair(i.GetGenericArguments()[0]));

    private static bool IsPair(Type type) => type.IsGenericType && type.GetGenericTypeDefinition() == typeof(KeyValuePair<,>);

    // The pairs of the list, or null if it delivers something else (JObject delivers JProperty).
    private static List<KeyValuePair<string, object?>>? Pairs(IEnumerable items)
    {
        var output = new List<KeyValuePair<string, object?>>();
        foreach (var item in items)
        {
            if (output.Count >= MaxKeys) break;
            if (item is null || !IsPair(item.GetType())) return null;
            var parts = Properties(item).ToDictionary(p => p.Name, p => p.GetValue(item));
            if (!parts.TryGetValue("Key", out var key) || !parts.TryGetValue("Value", out var value)) return null;
            output.Add(new(key as string ?? Str(key), value));
        }
        return output;
    }

    // The public properties of an app object, without the ones whose getter is not public or the indexed
    // ones. In a trimmed app, a property the trimmer removed simply does not go out, which is the safe side.
    [UnconditionalSuppressMessage("Trimming", "IL2075", Justification = "The properties the trimmer removed do not go out, which is the safe side.")]
    private static IEnumerable<PropertyInfo> Properties(object v) => v.GetType()
        .GetProperties(BindingFlags.Instance | BindingFlags.Public)
        .Where(p => p.GetMethod is { IsPublic: true } && p.GetIndexParameters().Length == 0);

    // .NET's own types become text; the app's (anonymous, record, class) become a map.
    private static bool IsPlainObject(object v)
    {
        var type = v.GetType();
        if (type.IsPrimitive || type.IsEnum || type.IsPointer) return false;
        var ns = type.Namespace ?? "";
        return !(ns == "System" || ns.StartsWith("System.", StringComparison.Ordinal) || ns.StartsWith("Microsoft.", StringComparison.Ordinal));
    }

    private static string Str(object? v)
    {
        try
        {
            return Convert.ToString(v, CultureInfo.InvariantCulture) ?? "";
        }
        catch (Exception)
        {
            return "<" + v!.GetType().Name + ">";
        }
    }
}
