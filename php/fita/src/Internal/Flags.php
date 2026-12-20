<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The evaluation of a flag for a user, identical to Fita's.
 *
 * The cases in `contract/flags.json` are computed by the api, and every SDK that decides on the server has to
 * reach the same answer. When changing any line here, run the contract.
 *
 * Sampling is fixed: the user's bucket is the first 4 bytes of the SHA-256 of `"<flag>:<id>"`, modulo 10
 * thousand, and the split's bucket is that of `"<flag>:split:<id>"`. Two things to watch when porting:
 *
 * - the order of the variants in the split is that of the UTF-8 bytes (Erlang's), not of the characters;
 * - the rounding is Elixir's: halves go away from zero.
 *
 * One thing to watch in PHP only: `json_decode` turns the key `"1"` of an object into the integer `1`, so
 * every key is read back as text.
 *
 * @internal
 */
final class Flags
{
    private static function isNumber(mixed $value): bool
    {
        return is_int($value) || is_float($value);
    }

    /**
     * JS's `String(n)`, which is the api's `text/1` for numbers: 30.0 becomes "30". Does not depend on the
     * `precision` or `serialize_precision` of php.ini.
     */
    public static function jsNumber(float $value): string
    {
        if ($value == 0.0) {
            return '0';
        }
        if (floor($value) === $value && abs($value) < 1e21) {
            return sprintf('%.0f', $value);
        }
        // the fewest digits that convert back to the same float
        $sign = $value < 0 ? '-' : '';
        $abs = abs($value);
        $repr = '';
        for ($p = 0; $p <= 17; $p++) {
            $repr = sprintf('%.' . $p . 'e', $abs);
            if ((float) $repr === $abs) {
                break;
            }
        }
        [$mantissa, $exponent] = explode('e', $repr);
        $digits = str_replace('.', '', $mantissa);
        $digits = rtrim($digits, '0');
        if ($digits === '') {
            $digits = '0';
        }
        $k = strlen($digits);
        $n = (int) $exponent + 1;
        if ($k <= $n && $n <= 21) {
            $out = $digits . str_repeat('0', $n - $k);
        } elseif (0 < $n && $n <= 21) {
            $out = substr($digits, 0, $n) . '.' . substr($digits, $n);
        } elseif (-6 < $n && $n <= 0) {
            $out = '0.' . str_repeat('0', -$n) . $digits;
        } else {
            $e = $n - 1;
            $out = $digits[0] . ($k > 1 ? '.' . substr($digits, 1) : '') . 'e' . ($e >= 0 ? '+' : '-') . abs($e);
        }

        return $sign . $out;
    }

    /** The text of a value, like the api's `text/1`: numbers and booleans become text; the rest, empty. */
    public static function text(mixed $value): string
    {
        if (is_string($value)) {
            return $value;
        }
        if (is_bool($value)) {
            return $value ? 'true' : 'false';
        }
        if (is_int($value)) {
            return (string) $value;
        }
        if (is_float($value) && is_finite($value)) {
            return self::jsNumber($value);
        }

        return '';
    }

    /** The text's UTF-8, as JS would do it: whatever is not valid UTF-8 becomes U+FFFD. */
    private static function utf8(string $value): string
    {
        if (preg_match('//u', $value) === 1) {
            return $value;
        }
        if (function_exists('mb_scrub')) {
            return mb_scrub($value, 'UTF-8');
        }

        return (string) json_decode((string) json_encode($value, JSON_INVALID_UTF8_SUBSTITUTE));
    }

    /** The bucket, 0 to 9999, of `$id` in the flag `$key`. */
    public static function bucket(string $key, string $id): int
    {
        $digest = hash('sha256', self::utf8($key . ':' . $id), true);
        /** @var array{1: int} $n */
        $n = unpack('N', substr($digest, 0, 4));

        return $n[1] % 10000;
    }

    /** Elixir's `round/1`: halves go away from zero. */
    private static function round(float $n): int
    {
        $a = abs($n);
        $f = floor($a);
        $r = $a - $f >= 0.5 ? $f + 1 : $f;

        return (int) ($n < 0 ? -$r : $r);
    }

    private static function inside(string $key, string $id, mixed $percent): bool
    {
        // from 100 up, everyone (with an id or without), as Fita decides
        if (self::isNumber($percent) && $percent >= 100) {
            return true;
        }
        if ($id === '') {
            return false;
        }
        if (!self::isNumber($percent) || !is_finite((float) $percent)) {
            return false;
        }

        return self::bucket($key, $id) < self::round((float) $percent * 100);
    }

    private static function split(string $key, string $id, mixed $shares): ?string
    {
        $point = $id === '' ? 0 : self::bucket($key . ':split', $id);
        $entries = [];
        foreach (is_array($shares) ? $shares : [] as $name => $pct) {
            if (self::isNumber($pct) && $pct > 0) {
                $entries[] = [(string) $name, (float) $pct];
            }
        }
        usort($entries, static fn (array $a, array $b): int => strcmp(self::utf8($a[0]), self::utf8($b[0])));
        $upto = 0;
        foreach ($entries as [$variant, $pct]) {
            $upto += self::round($pct * 100);
            if ($point < $upto) {
                return $variant;
            }
        }

        return null;
    }

    /** @param array<string, mixed> $context */
    private static function matches(mixed $who, array $context): bool
    {
        if (!is_array($who)) {
            return false;
        }
        $kind = $who['kind'] ?? null;
        $has = static fn (string $k): bool => array_key_exists($k, $who);
        switch ($kind) {
            case 'everyone':
                return true;
            case 'people':
                if (!$has('value')) {
                    return false;
                }
                $wanted = array_values(array_filter(
                    array_map('trim', explode(',', self::text($who['value']))),
                    static fn (string $item): bool => $item !== '',
                ));
                $email = self::text($context['email'] ?? null);

                return in_array(self::text($context['id'] ?? null), $wanted, true)
                    || ($email !== '' && in_array($email, $wanted, true));
            case 'company':
                if (!$has('value')) {
                    return false;
                }
                $company = self::text($who['value']);

                return $company !== '' && self::text($context['company'] ?? null) === $company;
            case 'property':
                if (!$has('prop') || !$has('op') || !$has('value')) {
                    return false;
                }
                $properties = $context['properties'] ?? null;
                $prop = self::text($who['prop']);
                $actual = is_array($properties) ? self::text($properties[$prop] ?? null) : '';
                if ($who['op'] === '!=') {
                    return $actual !== self::text($who['value']);
                }

                return $actual === self::text($who['value']);
            case 'device':
                return $has('value') && self::text($context['device'] ?? null) === self::text($who['value']);
            case 'cohort':
                if (!$has('value')) {
                    return false;
                }
                $cohorts = $context['cohorts'] ?? null;
                $listed = is_array($cohorts) ? $cohorts : ($cohorts === null ? [] : [$cohorts]);
                $wanted = self::text($who['value']);
                foreach ($listed as $c) {
                    if (is_string($c) && $c === $wanted) {
                        return true;
                    }
                }

                return false;
        }

        return false;
    }

    /**
     * @param array<string, mixed> $flag
     * @param array<string, mixed> $context
     */
    private static function decide(array $flag, array $context): ?string
    {
        $id = self::text($context['id'] ?? null);
        $key = self::text($flag['key'] ?? null);
        $rules = $flag['rules'] ?? null;
        foreach (is_array($rules) ? $rules : [] as $rule) {
            if (!is_array($rule)) {
                continue;
            }
            $who = $rule['who'] ?? [];
            if (self::matches($who, $context) && self::inside($key, $id, $rule['percent'] ?? null)) {
                $variant = self::split($key, $id, $rule['split'] ?? []);
                if ($variant !== null) {
                    return $variant;
                }
            }
        }

        return null;
    }

    /**
     * The variant and the value the user gets: `['variant' => …, 'value' => …]`.
     *
     * @param array<string, mixed> $flag
     * @param array<string, mixed> $context
     * @return array{variant: mixed, value: string}
     */
    public static function evaluate(array $flag, array $context): array
    {
        $fallback = $flag['fallback'] ?? null;
        if (($flag['on'] ?? null) === true) {
            $variant = self::decide($flag, $context);
            if ($variant === null) {
                $rest = $flag['rest'] ?? null;
                $variant = $rest ?? $fallback;
            }
        } else {
            $variant = $fallback;
        }
        $variants = array_values(array_filter(
            is_array($flag['variants'] ?? null) ? $flag['variants'] : [],
            'is_array',
        ));
        $known = false;
        foreach ($variants as $v) {
            if (($v['key'] ?? null) === $variant) {
                $known = true;
                break;
            }
        }
        if (!$known) {
            $variant = $fallback;
        }
        $value = null;
        foreach ($variants as $v) {
            if (($v['key'] ?? null) === $variant && ($v['value'] ?? null) !== null) {
                $value = $v['value'];
                break;
            }
        }

        return ['variant' => $variant, 'value' => is_string($value) ? $value : ($value === null ? '' : self::text($value))];
    }

    /**
     * Do this flag's rules ask for the cohort (which only the api knows)?
     *
     * @param array<string, mixed> $flag
     */
    public static function citesCohort(array $flag): bool
    {
        if (($flag['on'] ?? null) !== true || !is_array($flag['rules'] ?? null)) {
            return false;
        }
        foreach ($flag['rules'] as $rule) {
            if (is_array($rule) && is_array($rule['who'] ?? null) && ($rule['who']['kind'] ?? null) === 'cohort') {
                return true;
            }
        }

        return false;
    }

    /** Does the flag have the shape that `GET /v1/flags/rules` delivers? */
    public static function isFlagRules(mixed $value): bool
    {
        return is_array($value)
            && is_string($value['key'] ?? null)
            && is_string($value['fallback'] ?? null)
            && is_bool($value['on'] ?? null)
            && is_array($value['variants'] ?? null)
            && is_array($value['rules'] ?? null);
    }
}
