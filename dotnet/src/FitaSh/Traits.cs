namespace FitaSh;

/// <summary>What the app knows of a user, for <see cref="Fita.WithUser(string, Traits)"/> and
/// <see cref="Fita.Identify(string, Traits)"/>.</summary>
/// <example>
/// <code>
/// using (Fita.WithUser(id, new Traits { Email = email, Properties = new { plan = "pro" } })) { … }
/// </code>
/// </example>
public sealed class Traits
{
    /// <summary>The email (Fita shows it masked).</summary>
    public string? Email { get; set; }

    /// <summary>The company.</summary>
    public string? Company { get; set; }

    /// <summary>What the flag rules by property read: a <see cref="Fields"/>, a dictionary or an anonymous
    /// object, with text, numbers, true or false. They only decide the flags; those in
    /// <see cref="FitaOptions.KeepProperties"/> are also kept in Fita.</summary>
    public object? Properties { get; set; }

    /// <summary>What the flag rules by device read: <c>mobile</c>, <c>tablet</c>, <c>desktop</c>,
    /// <c>app</c>, <c>bot</c> or <c>other</c>. In ASP.NET Core, it comes from the request's
    /// <c>User-Agent</c> without this.</summary>
    public string? Device { get; set; }
}
