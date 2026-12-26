<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * Who the user is, as the app says it (`identify`, `withUser`), and the two things made of it
 * (`contract/person.json`): what decides a flag (`context`) and what `identify` sends to be kept in Analytics
 * (`kept`). The properties only decide flags; the ones the app names in `keep_properties` are also kept, because a
 * free field can hold what nobody meant to store.
 *
 * @internal
 *
 * @phpstan-type Traits array{email?: string, name?: string, company?: string, device?: string, properties?: array<string, string|int|float|bool>}
 */
final class Person
{
    /** What an app where nobody is signed in writes by accident, in PHP or in what a page sent it. */
    private const NOBODY = ['', 'undefined', 'null', 'NaN', 'NAN'];

    /** The user's id as text, or `''` for nobody. Never throws. */
    public static function id(mixed $id): string
    {
        try {
            $text = is_string($id) || is_int($id) || is_float($id) || $id instanceof \Stringable ? Text::of($id) : '';
        } catch (\Throwable) {
            return '';
        }

        return in_array(trim($text), self::NOBODY, true) ? '' : $text;
    }

    /**
     * The traits the app gave, only those with the right type.
     *
     * @param array<array-key, mixed> $traits
     * @return Traits
     */
    public static function traits(array $traits): array
    {
        $out = [];
        foreach (['email', 'name', 'company', 'device'] as $name) {
            if (is_string($traits[$name] ?? null) && $traits[$name] !== '') {
                $out[$name] = $traits[$name];
            }
        }
        if (is_array($traits['properties'] ?? null)) {
            $out['properties'] = [];
            foreach ($traits['properties'] as $name => $value) {
                if (is_string($value) || is_bool($value) || is_int($value) || (is_float($value) && is_finite($value))) {
                    $out['properties'][(string) $name] = $value;
                }
            }
        }

        return $out;
    }

    /**
     * What a flag is decided with. `$device` is the request's, for when the app did not say one.
     *
     * @param Traits $traits
     * @return array<string, mixed>
     */
    public static function context(?string $id, array $traits, ?string $device): array
    {
        return array_filter([
            'id' => $id,
            'email' => $traits['email'] ?? null,
            'company' => $traits['company'] ?? null,
            'properties' => $traits['properties'] ?? null,
            'device' => $traits['device'] ?? $device,
        ], static fn (mixed $v): bool => $v !== null && $v !== []);
    }

    /**
     * The `traits` of the `identify` event: of the properties, only those the app chose to keep. The name stays in
     * the app.
     *
     * @param Traits $traits
     * @param list<string> $keep
     * @return array<string, mixed>
     */
    public static function kept(array $traits, array $keep): array
    {
        $properties = array_intersect_key($traits['properties'] ?? [], array_flip($keep));

        return array_intersect_key($traits, ['email' => true, 'company' => true]) + ($properties === [] ? [] : ['properties' => $properties]);
    }
}
