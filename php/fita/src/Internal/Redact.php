<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * What does not leave the app (https://fita.sh/docs/sdk, "What never leaves the app").
 *
 * Every log, error, event and span goes through here before entering the queue. Two layers:
 *
 * - **always redacted**, with no option to turn it off: password, secret, token, API key, private key,
 *   credential, `authorization`, cookie and CSRF, by field name; and, in every text, `Bearer …`, a JWT, the
 *   value of a URL parameter with a secret name (`?token=…`) and the field with a secret name in an object the
 *   app turned into text (`Objects`);
 * - **redacted by default, you choose**: CPF, CNPJ (Brazilian tax ids), card and CVV, by field name and by
 *   format in every text (a card that passes Luhn, CPF and CNPJ with the right check digits). `allow` lets an
 *   exact name through, and `patterns => false` turns off the search by format.
 *
 * Names are compared without case and without `-` and `_` (`accessToken`, `X-Api-Key`, `user_password`). And
 * size has a cap: text up to 32,768 characters, 10 levels, 200 fields per object and 100 items per list. In a
 * log, the 200 are the app's fields: the SDK's own are never cut. The rules are the ones in
 * `contract/redact.json`.
 *
 * @internal
 */
final class Redact
{
    public const REDACTED = '[redacted]';
    public const MAX_STRING = 32768;
    public const MAX_DEPTH = 10;
    public const MAX_KEYS = 200;
    public const MAX_ITEMS = 100;

    /** The names that are never sent: no option removes any of them. The words in Portuguese are part of the rule. */
    private const ALWAYS = [
        'senha', 'password', 'passwd', 'secret', 'token', 'apikey', 'privatekey', 'credential',
        'authorization', 'cookie', 'csrf', 'xsrf',
    ];

    /** The names redacted by default, which can be let through with `allow`. */
    private const BY_DEFAULT = ['cartao', 'card', 'cvv', 'cpf', 'cnpj'];

    /**
     * The ids the SDK itself sets (the trace's and the error event's) go through untouched, if they have the exact
     * shape of an id: 32 or 16 lowercase hexadecimal characters. With any other shape (whatever the app or
     * before_send puts there), redaction applies as usual.
     */
    private const IDS = [
        'log' => [[['trace_id'], 32], [['span_id'], 16]],
        'error' => [[['event_id'], 32], [['contexts', 'trace', 'trace_id'], 32], [['contexts', 'trace', 'span_id'], 16]],
    ];

    /**
     * A URL parameter: after ?, &, ; or a space, or at the start of the text. The start matters: OpenTelemetry
     * records the query without the ? (url.query = "token=…&id=7"), and a log writes "token=abc".
     *
     * The expression matches only the name and the equals sign, and the secret word is looked up in the name, in
     * `hideParams`. With the word inside the expression, a URL with "key" repeated and no equals sign made the
     * search backtrack at every letter, and 32 KB, from a single request, held the process. The second group is
     * what `Objects` already redacted, and it stays: the quoted value, or the whole `[redacted]`.
     */
    private const PARAM = '/(?:^|[?&;\s])([a-z0-9_-]*+)=(?=(\\\\*+["\']|(?-i:\[redacted\])(?=[,}\])"\'\s&#]|\z))?)/i';
    private const SECRET_WORD = '/token|key|senha|secret|password|passwd|code|signature|sig|auth/i';

    /**
     * `Bearer <token>`: 8 token characters or more. Something that is only letters, and short, is a word
     * ("Bearer authentication failed"), and stays.
     */
    private const BEARER = '#(^|[^a-z0-9])(bearer[ \t]++)([a-z0-9._~+/=-]{8,}+)#i';

    /**
     * A bare JWT. What comes before it cannot be from its alphabet: without that, a repeated "eyJ" would restart
     * the search every three letters.
     */
    private const JWT = '/(^|[^A-Za-z0-9_-])eyJ[A-Za-z0-9_-]++\.eyJ[A-Za-z0-9_-]++\.[A-Za-z0-9_-]*+/';

    /** What the SDK itself puts in a log (besides `flag.<name>`). Not app fields: the cap does not count or cut them. */
    private const LOG_OWN = [
        'dt' => true, 'level' => true, 'message' => true, 'service' => true, 'env' => true, 'release' => true,
        'user_id' => true, 'trace_id' => true, 'span_id' => true, 'logger' => true,
    ];

    /** @var list<string> */
    private array $added;

    /** @var list<string> */
    private array $expressions;

    /** @var array<string, true> */
    private array $allowed = [];

    /** @var list<string> what `allow` tried to let through and could not */
    public array $refused = [];

    public bool $patterns;

    /**
     * The policy from the `redact` option: a list of fields, or
     * `['fields' => [...], 'allow' => [...], 'patterns' => bool]`. A field is a text (the name contains it) or
     * `['regex' => '/pattern/']`, a complete PCRE expression.
     */
    public function __construct(mixed $option = null)
    {
        if (is_array($option) && array_is_list($option)) {
            $option = ['fields' => $option];
        } elseif (!is_array($option)) {
            $option = [];
        }
        $extra = is_array($option['fields'] ?? null) ? $option['fields'] : [];
        $this->added = [];
        $this->expressions = [];
        foreach ($extra as $field) {
            if (is_string($field)) {
                $n = self::normalize($field);
                if ($n !== '') {
                    $this->added[] = $n;
                }
            } elseif (is_array($field) && is_string($field['regex'] ?? null) && @preg_match($field['regex'], '') !== false) {
                $this->expressions[] = $field['regex'];
            }
        }
        foreach (is_array($option['allow'] ?? null) ? $option['allow'] : [] as $name) {
            if (!is_string($name)) {
                continue;
            }
            $n = self::normalize($name);
            if ($n === '') {
                continue;
            }
            if (self::always($n)) {
                $this->refused[] = $name;
            } else {
                $this->allowed[$n] = true;
            }
        }
        $this->patterns = ($option['patterns'] ?? true) !== false;
    }

    /** The name in lowercase and without anything that is not a letter or a digit. */
    private static function normalize(string $name): string
    {
        return (string) preg_replace('/[^a-z0-9]/', '', strtolower($name));
    }

    /** Is this (already normalized) name one that no option lets through? */
    private static function always(string $normalized): bool
    {
        foreach (self::ALWAYS as $item) {
            if (str_contains($normalized, $item)) {
                return true;
            }
        }

        return false;
    }

    /** Must the value of a field with this name stay in the app? */
    public function isSecretName(string $name): bool
    {
        $n = self::normalize($name);
        if (self::always($n)) {
            return true;
        }
        if (isset($this->allowed[$n])) {
            return false;
        }
        foreach (self::BY_DEFAULT as $item) {
            if (str_contains($n, $item)) {
                return true;
            }
        }
        foreach ($this->added as $item) {
            if (str_contains($n, $item)) {
                return true;
            }
        }
        foreach ($this->expressions as $pattern) {
            if (@preg_match($pattern, $name) === 1) {
                return true;
            }
        }

        return false;
    }

    /** The text up to the cap, with an ellipsis when it goes over. */
    public static function cut(string $value): string
    {
        if (strlen($value) <= self::MAX_STRING) {
            return $value;
        }
        if (function_exists('mb_strlen') && mb_check_encoding($value, 'UTF-8')) {
            return mb_strlen($value, 'UTF-8') > self::MAX_STRING
                ? mb_substr($value, 0, self::MAX_STRING, 'UTF-8') . '…'
                : $value;
        }
        if (preg_match('/^.{' . self::MAX_STRING . '}(?=.)/su', $value, $m) === 1) {
            return $m[0] . '…';
        }
        if (preg_match('//u', $value) === 1) {
            return $value;
        }

        // invalid UTF-8: cuts at the bytes, and the JSON replaces whatever is left broken
        return substr($value, 0, self::MAX_STRING) . '…';
    }

    /** The text with the value of each parameter with a secret name redacted. */
    private static function hideParams(string $text): string
    {
        $out = '';
        $start = $at = 0;
        while (($found = preg_match(self::PARAM, $text, $m, PREG_OFFSET_CAPTURE, $at)) === 1) {
            $at = $m[0][1] + strlen($m[0][0]);
            if (isset($m[2]) || preg_match(self::SECRET_WORD, $m[1][0]) !== 1) {
                continue;
            }
            $out .= substr($text, $start, $at - $start) . self::REDACTED;
            // the separator of the next one is not part of the value
            $start = $at = $at + strcspn($text, "&#\"' \t\n\r\v\f", $at);
        }

        // a search that failed halfway does not let through what it did not look at
        return $found === false ? $out . self::REDACTED : $out . substr($text, $start);
    }

    /**
     * The text without credentials (`Bearer`, the JWT, an object's field and the parameter with a secret name),
     * always, and without cards, CPF and CNPJ when `patterns` is on. The order matters: a document replaced in the
     * middle of a JWT would take it apart, and in `authorization=Bearer abc` the field and the parameter only go up
     * to the space.
     *
     * A search that PHP cannot finish (a PCRE limit) hides the whole text, instead of letting it through without
     * redaction.
     */
    public function text(string $value): string
    {
        $out = self::cut($value);
        if (stripos($out, 'bearer') !== false) {
            $out = preg_replace_callback(
                self::BEARER,
                static fn (array $m): string => preg_match('/\A[a-z]{1,19}\.?\z/i', $m[3]) === 1 ? $m[0] : $m[1] . $m[2] . self::REDACTED,
                $out,
            ) ?? self::REDACTED;
        }
        if (str_contains($out, 'eyJ')) {
            $out = preg_replace(self::JWT, '$1' . self::REDACTED, $out) ?? self::REDACTED;
        }
        if (strpbrk($out, ':=') !== false) {
            $out = Objects::hide($out, $this) ?? self::REDACTED;
        }
        if ($this->patterns && strpbrk($out, '0123456789') !== false) {
            $out = Documents::hide($out, self::REDACTED) ?? self::REDACTED;
        }

        return str_contains($out, '=') ? self::hideParams($out) : $out;
    }

    /**
     * The message without the values of fields with a secret name. Whoever builds the message from a template
     * (Monolog's `PsrLogMessageProcessor`, PSR-3's `{password}`) writes the field's raw value in the text, even
     * though the field is sent redacted: here the part that came from it also becomes `[redacted]`.
     *
     * It applies to the value of any field with a secret name, at any level (Monolog writes an array as JSON), as it
     * was written and as JSON writes it. A value of up to 3 characters is only replaced when it touches no letter or
     * digit, so that "7" does not disappear from every number.
     *
     * @param array<array-key, mixed> $fields
     */
    public function scrubMessage(string $message, array $fields): string
    {
        if ($message === '' || $fields === []) {
            return $message;
        }
        $values = [];
        $budget = 200;
        $this->secretValues($fields, false, 0, $values, $budget);
        if ($values === []) {
            return $message;
        }
        $forms = [];
        foreach (array_keys($values) as $value) {
            $value = (string) $value;
            $forms[$value] = true;
            foreach ([JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE, 0] as $flags) {
                $json = json_encode($value, $flags | JSON_INVALID_UTF8_SUBSTITUTE);
                if (is_string($json) && strlen($json) > 2) {
                    $forms[substr($json, 1, -1)] = true;
                }
            }
        }
        $forms = array_map('strval', array_keys($forms));
        // the longest first: a value that contains another is removed whole
        usort($forms, static fn (string $a, string $b): int => strlen($b) <=> strlen($a));
        foreach ($forms as $form) {
            if (strlen($form) >= 4) {
                $message = str_replace($form, self::REDACTED, $message);
            } elseif (str_contains($message, $form)) {
                // with @: a secret that is not UTF-8 does not compile in the first one, and goes through the second
                $message = (string) (@preg_replace('/(?<![\p{L}\p{N}])' . preg_quote($form, '/') . '(?![\p{L}\p{N}])/u', self::REDACTED, $message)
                    ?? preg_replace('/(?<![A-Za-z0-9])' . preg_quote($form, '/') . '(?![A-Za-z0-9])/', self::REDACTED, $message)
                    ?? $message);
            }
        }

        return $message;
    }

    /**
     * Collects (as keys of `$out`) the written values of the fields with a secret name.
     *
     * @param array<string, true> $out
     */
    private function secretValues(mixed $value, bool $secret, int $depth, array &$out, int &$budget): void
    {
        if ($budget <= 0 || $depth > self::MAX_DEPTH) {
            return;
        }
        if (is_array($value) || (is_object($value) && !$value instanceof \Stringable)) {
            if (is_object($value)) {
                if ($value instanceof \Closure || $value instanceof \DateTimeInterface || $value instanceof \UnitEnum) {
                    return;
                }
                try {
                    $value = $value instanceof \JsonSerializable ? $value->jsonSerialize() : get_object_vars($value);
                } catch (\Throwable) {
                    return;
                }
                if (!is_array($value)) {
                    $this->secretValues($value, $secret, $depth + 1, $out, $budget);

                    return;
                }
            }
            foreach ($value as $k => $v) {
                if (--$budget <= 0) {
                    return;
                }
                $this->secretValues($v, $secret || (is_string($k) && $this->isSecretName($k)), $depth + 1, $out, $budget);
            }

            return;
        }
        if (!$secret || $value === null || is_bool($value)) {
            return;
        }
        if (!is_scalar($value) && !$value instanceof \Stringable) {
            return;
        }
        try {
            $text = Text::of($value);
        } catch (\Throwable) {
            return;
        }
        if ($text !== '' && strlen($text) <= self::MAX_STRING) {
            $out[$text] = true;
        }
    }

    /**
     * A copy of the value that can become JSON, already without what must not be sent. Never throws: whatever cannot
     * be read (a `__toString` that throws, a cycle, an odd type) becomes text or disappears.
     *
     * An array with keys that are not 0, 1, 2… becomes an object (`\stdClass`), so that the JSON does not confuse
     * `{}` with `[]`.
     */
    public function clean(mixed $value): mixed
    {
        $seen = [];
        $result = $this->walk($value, 0, $seen);

        return $result instanceof Missing ? null : $result;
    }

    /**
     * The fields of a map, already redacted, always as an object.
     *
     * @param array<array-key, mixed> $fields
     */
    public function cleanFields(array $fields): \stdClass
    {
        $seen = [];

        return $this->walkMap($fields, 0, $seen);
    }

    /**
     * The data of an item (`$type`: "log", "error", "event"…) redacted, with the SDK's ids untouched.
     *
     * @param array<array-key, mixed> $data
     */
    public function cleanItem(string $type, array $data): \stdClass
    {
        $seen = [];
        $clean = $this->walkMap($data, 0, $seen, $type === 'log');
        foreach (self::IDS[$type] ?? [] as [$path, $size]) {
            $value = $data;
            foreach ($path as $key) {
                $value = is_array($value) ? ($value[$key] ?? null) : (is_object($value) ? ($value->{$key} ?? null) : null);
            }
            if (!is_string($value) || strlen($value) !== $size || preg_match('/\A[0-9a-f]+\z/', $value) !== 1) {
                continue;
            }
            $parent = $clean;
            foreach (array_slice($path, 0, -1) as $key) {
                $parent = $parent instanceof \stdClass ? ($parent->{$key} ?? null) : null;
            }
            $last = $path[count($path) - 1];
            if ($parent instanceof \stdClass && property_exists($parent, $last)) {
                $parent->{$last} = $value;
            }
        }

        return $clean;
    }

    /**
     * The redacted value, or `Missing` if it disappears.
     *
     * @param array<int, true> $seen the objects that contain this one, to find a cycle
     */
    private function walk(mixed $v, int $depth, array &$seen): mixed
    {
        if ($v === null || is_bool($v) || is_int($v)) {
            return $v;
        }
        if (is_float($v)) {
            return is_finite($v) ? $v : (is_nan($v) ? 'NaN' : ($v > 0 ? 'Infinity' : '-Infinity'));
        }
        if (is_string($v)) {
            return $this->text($v);
        }
        if ($v instanceof \Closure) {
            return Missing::get();
        }
        if (is_resource($v) || gettype($v) === 'resource (closed)') {
            return '[resource]';
        }
        if ($depth >= self::MAX_DEPTH) {
            return '[…]';
        }
        if (is_array($v)) {
            if (array_is_list($v)) {
                $out = [];
                foreach ($v as $item) {
                    if (count($out) >= self::MAX_ITEMS) {
                        break;
                    }
                    $clean = $this->walk($item, $depth + 1, $seen);
                    $out[] = $clean instanceof Missing ? null : $clean;
                }

                return $out;
            }

            return $this->walkMap($v, $depth, $seen);
        }

        return is_object($v) ? $this->walkObject($v, $depth, $seen) : Missing::get();
    }

    /**
     * @param array<int, true> $seen
     */
    private function walkObject(object $v, int $depth, array &$seen): mixed
    {
        $id = spl_object_id($v);
        if (isset($seen[$id])) {
            return '[circular]';
        }
        $seen[$id] = true;
        try {
            if ($v instanceof \DateTimeInterface) {
                $utc = \DateTimeImmutable::createFromInterface($v)->setTimezone(new \DateTimeZone('UTC'));

                return $utc->format('Y-m-d\TH:i:s.v\Z');
            }
            if ($v instanceof \BackedEnum) {
                return $this->walk($v->value, $depth, $seen);
            }
            if ($v instanceof \UnitEnum) {
                return $v->name;
            }
            if ($v instanceof \Throwable) {
                return $this->walk([
                    'name' => get_class($v),
                    'message' => $v->getMessage(),
                    'stack' => Errors::stackText($v),
                ], $depth, $seen);
            }
            if ($v instanceof \JsonSerializable) {
                return $this->walk($v->jsonSerialize(), $depth, $seen);
            }
            if ($v instanceof \Stringable) {
                return $this->text((string) $v);
            }
            if ($v instanceof \Traversable) {
                $items = [];
                foreach ($v as $k => $item) {
                    if (count($items) >= self::MAX_KEYS) {
                        break;
                    }
                    $items[is_int($k) || is_string($k) ? $k : count($items)] = $item;
                }

                return $this->walk($items, $depth, $seen);
            }

            // the public properties, as json_encode would read them
            return $this->walkMap(get_object_vars($v), $depth, $seen);
        } catch (\Throwable) {
            return '[unreadable]';
        } finally {
            unset($seen[$id]);
        }
    }

    /**
     * @param array<array-key, mixed> $v
     * @param array<int, true> $seen
     * @param bool $log these are the fields of a log: the ones the SDK sets do not count toward the cap, and are not cut
     */
    private function walkMap(array $v, int $depth, array &$seen, bool $log = false): \stdClass
    {
        $out = new \stdClass();
        $count = 0;
        foreach ($v as $k => $val) {
            $key = (string) $k;
            $own = $log && (isset(self::LOG_OWN[$key]) || str_starts_with($key, 'flag.'));
            if (!$own && ++$count > self::MAX_KEYS) {
                if ($log) {
                    continue;
                }
                break;
            }
            if ($key === '' || $key[0] === "\0") {
                // PHP does not accept a property without a name
                $key = '_' . $key;
                $key = str_replace("\0", '', $key);
            }
            $clean = $this->isSecretName($key) ? self::REDACTED : $this->walk($val, $depth + 1, $seen);
            if (!$clean instanceof Missing) {
                // the name is the app's text just as much as the value
                $out->{$this->text($key)} = $clean;
            }
        }

        return $out;
    }
}
