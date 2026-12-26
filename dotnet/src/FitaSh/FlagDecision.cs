namespace FitaSh;

/// <summary>What a user gets of a flag (<see cref="Fita.GetAllFlags"/>).</summary>
/// <param name="Variant">The variant: <c>on</c> or <c>off</c>, in one that only turns on and off.</param>
/// <param name="Value">The value of the variant.</param>
public sealed record FlagDecision(string Variant, string Value);
