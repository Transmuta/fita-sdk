using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;

namespace FitaSh;

/// <summary>What the app said of a user, already read (<c>contract/person.json</c>): what decides a flag and
/// what is kept in Analytics.</summary>
internal sealed record Person(string? Email = null, string? Company = null, string? Device = null, IReadOnlyDictionary<string, object?>? Properties = null)
{
    /// <summary>Someone the app said nothing about.</summary>
    public static readonly Person Unknown = new();

    /// <summary>The user's id, or <c>null</c> for nobody. Someone who is not signed in often comes as the text
    /// of nothing, and must not become a user called "null".</summary>
    public static string? IdOf(string? id) => id?.Trim() is null or "" or "null" or "undefined" or "NaN" ? null : id;

    /// <summary>What the app gave, without the properties that are not a text, a number, true or
    /// false.</summary>
    public static Person Of(Traits? traits)
    {
        if (traits is null) return Unknown;
        var properties = new Dictionary<string, object?>(StringComparer.Ordinal);
        foreach (var (name, raw) in Redact.Fields(traits.Properties))
        {
            if (Value(raw) is { } value) properties[name] = value;
        }
        return new(Given(traits.Email), Given(traits.Company), Given(traits.Device), properties.Count > 0 ? properties : null);
    }

    private static string? Given(string? text) => string.IsNullOrEmpty(text) ? null : text;

    // A text, a number, true or false, as the flag rules read them; null for what is left out.
    private static object? Value(object? raw) => raw switch
    {
        string text => ReferenceEquals(text, Redact.Unreadable) ? null : text,
        bool => raw,
        Enum or char => raw.ToString(),
        int or long or short or byte or sbyte or ushort or uint => Convert.ToInt64(raw, CultureInfo.InvariantCulture),
        ulong or decimal => Convert.ToDouble(raw, CultureInfo.InvariantCulture),
        // by its text: 0.1f is 0.1, and not 0.10000000149
        float number when float.IsFinite(number) => double.Parse(number.ToString("R", CultureInfo.InvariantCulture), CultureInfo.InvariantCulture),
        double number when double.IsFinite(number) => number,
        _ => null,
    };

    /// <summary>What <paramref name="more"/> says, on top of what was already known; what came empty does not
    /// erase it.</summary>
    public Person With(Person more) => new(
        more.Email ?? Email,
        more.Company ?? Company,
        more.Device ?? Device,
        Properties is null || more.Properties is null
            ? more.Properties ?? Properties
            : Properties.Concat(more.Properties).GroupBy(p => p.Key, StringComparer.Ordinal).ToDictionary(g => g.Key, g => g.Last().Value, StringComparer.Ordinal));

    /// <summary>What a flag is decided with.</summary>
    /// <param name="id">The user, or <c>null</c>.</param>
    /// <param name="device">The request's device, for when the app did not say one.</param>
    public Dictionary<string, object?> FlagContext(string? id, string? device)
    {
        var context = new Dictionary<string, object?>(StringComparer.Ordinal);
        if (id is not null) context["id"] = id;
        if (Email is not null) context["email"] = Email;
        if (Company is not null) context["company"] = Company;
        if (Properties is not null) context["properties"] = Properties;
        if ((Device ?? device) is { } on) context["device"] = on;
        return context;
    }

    /// <summary>What is kept in Analytics: of the properties, only those the app named.</summary>
    public Dictionary<string, object?> Kept(IReadOnlyCollection<string> keep)
    {
        var traits = new Dictionary<string, object?>(StringComparer.Ordinal);
        if (Email is not null) traits["email"] = Email;
        if (Company is not null) traits["company"] = Company;
        var properties = Properties?.Where(p => keep.Contains(p.Key)).ToDictionary(StringComparer.Ordinal);
        if (properties is { Count: > 0 }) traits["properties"] = properties;
        return traits;
    }
}
