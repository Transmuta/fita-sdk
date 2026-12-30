using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.RegularExpressions;

namespace FitaSh;

/// <summary>The error of a MySQL or MariaDB driver: its code, its number with its state, or its class. In that database,
/// what is between double quotes is a text, and not the name of a column (<c>items</c>, in
/// <c>contract/driver_text.json</c>).</summary>
internal static partial class MysqlErrors
{
    // how many errors, and frames of each, are looked at
    private const int Most = 100;

    [GeneratedRegex("my_?sql|mariadb", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex Class();

    // the folder of a driver of JavaScript, and the namespace of one of .NET
    [GeneratedRegex(@"[\\/](?:mysql2?|mariadb)[\\/]|(?<![A-Za-z0-9_])MySql(?:Connector|\.Data)\.", RegexOptions.CultureInvariant)]
    private static partial Regex Stack();

    /// <summary>Whether this is the error, or the fields of it.</summary>
    public static bool IsOne(object? value)
    {
        if (value is Exception error)
        {
            for (var at = 0; error is not null && at < Most; error = error.InnerException!, at++)
            {
                if (IsClass(Errors.TypeName(error))) return true;
            }
            return false;
        }
        if (value is not IReadOnlyDictionary<string, object?> fields) return false;
        object? Field(string name) => fields.GetValueOrDefault(name) ?? fields.GetValueOrDefault("error." + name);
        return (Field("code") is string code && code.Length > 3 && code.StartsWith("ER_", StringComparison.Ordinal) && char.IsAsciiLetterUpper(code[3]))
            || (Field("errno") is long or int or double && Field("sqlState") is string)
            || IsClass(fields.GetValueOrDefault("name")) || IsClass(fields.GetValueOrDefault("type"))
            || (fields.GetValueOrDefault("stack") is string stack && Stack().IsMatch(stack));
    }

    /// <summary>Whether the item is about one: what the app wrote beside it repeats the same statement.</summary>
    public static bool IsIn(object? data)
    {
        if (IsOne(data) || IsOne(Redact.Dig(data, ["error"], 1)) || IsOne(Redact.Dig(data, ["err"], 1)) || IsOne(Redact.Dig(data, ["extra"], 1))) return true;
        return List(Redact.Dig(data, ["exception", "values"], 2)).Take(Most).Any(value =>
            IsOne(value) || List(Redact.Dig(value, ["stacktrace", "frames"], 2)).TakeLast(Most).Any(frame =>
                IsClass(Redact.Dig(frame, ["filename"], 1)) || IsClass(Redact.Dig(frame, ["module"], 1))));
    }

    private static IEnumerable<object?> List(object? value) => value as IEnumerable<object?> ?? [];

    private static bool IsClass(object? name) => name is string text && Class().IsMatch(text);
}
