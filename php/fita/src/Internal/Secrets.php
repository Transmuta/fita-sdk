<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The secrets in the middle of a text, before what reads it as a statement. What hides the values of a statement takes a
 * number out of the middle of a token (`Bearer 8S-4932-joRp…`), and what is left no longer looks like one: it would go
 * out. The fields and the parameters are in `Objects` and in `Redact`.
 *
 * @internal
 */
final class Secrets
{
    /** The colour of a terminal, also written out (`\u001b[32m`), which a logger puts around a word. */
    public const COLOR = '(?:\x1b|(?i:\\\\u001b|\\\\x1b|\\\\e)|\\\\033)\[[\d;]{0,20}m';

    /**
     * `Bearer <token>`: 8 token characters or more. Something that is only letters, and short, is a word
     * ("Bearer authentication failed"), and stays.
     */
    private const BEARER = '#(^|[^a-z0-9]|' . self::COLOR . ')(bearer(?:' . self::COLOR . ')?+' . Objects::BLANK . '++(?:' . self::COLOR . ')?+)([a-z0-9._~+/=-]{8,}+)#i';

    /**
     * After an unusual space, what follows a hidden token may be the rest of it. This is for after everything else: it
     * may be the first word of a statement.
     */
    private const AFTER_BEARER = '#((?:^|[^a-z0-9])bearer' . Objects::BLANK . '++\[redacted\])(?![ \t])' . Objects::BLANK . '[^ \t\r\n]*+#i';

    /**
     * A bare JWT. What comes before it cannot be from its alphabet: without that, a repeated "eyJ" would restart
     * the search every three letters.
     */
    private const JWT = '/(^|[^A-Za-z0-9_-]|' . self::COLOR . ')eyJ[A-Za-z0-9_-]++\.eyJ[A-Za-z0-9_-]++\.[A-Za-z0-9_-]*+/';

    /** It stands for a byte of a secret: a letter for whoever reads the text, and a character that no text has. */
    private const FILL = "\u{FDD0}";
    private const FILLED = '/(?:' . self::FILL . ')++/';

    /** What a quote, a bracket, a comma or a space says of the text around it stays. */
    private const PIECE = '/(?:[^\s"\'`\\\\$()[\]{}<>,;|*%?\x80-\xFF]++|(?!' . StatementStart::UNUSUAL . ')[\x80-\xFF])++/';

    /** What is between quotes or brackets is all of it the secret's; with none, a word may be the statement's. */
    private const CLOSED = '/\A\\\\*+["\'[{]/';
    private const NUMBER = '/\A\d++(?:\.\d++)?\z/';

    /** `api_key: 8S-4932-…` and `token = 8S-4932-…`: with a space there, the value may be prose or a column. */
    private const SPACED = '/(?<![\w-])([\w-]++)' . Objects::BLANK . '*+[:=]' . Objects::BLANK . '*+/';
    private const SPACED_VALUE = '/\G(?:[^\s"\'`\\\\$()[\]{}<>,;|*%?:=@&#\x80-\xFF]++|(?!' . StatementStart::UNUSUAL . ')[\x80-\xFF])++/';

    /** A number in it that is not the end of a name (`t1.token`): in a statement, it is hidden. */
    private const LOOSE_NUMBER = '/\A\d|[^\w.]\d/';

    /** From this size on, a word with letters and digits is not prose; before a `(`, it is the name of a function. */
    private const MIN_SECRET = 16;

    /** The text without `Bearer …` and without a JWT, which no option releases. */
    public static function hideTokens(string $text): string
    {
        if (stripos($text, 'bearer') !== false) {
            $text = preg_replace_callback(
                self::BEARER,
                static fn (array $m): string => preg_match('/\A[a-z]{1,19}\.?\z/i', $m[3]) === 1 ? $m[0] : $m[1] . $m[2] . Redact::REDACTED,
                $text,
            ) ?? Redact::REDACTED;
        }

        return str_contains($text, 'eyJ') ? preg_replace(self::JWT, '$1' . Redact::REDACTED, $text) ?? Redact::REDACTED : $text;
    }

    /** The same once everything else was read. */
    public static function hideTokensAtLast(string $text): string
    {
        $text = self::hideTokens($text);

        return stripos($text, 'bearer') !== false ? preg_replace(self::AFTER_BEARER, '$1', $text) ?? Redact::REDACTED : $text;
    }

    /**
     * What `$read` leaves of a text, without the tokens and the passwords of addresses, and with each other secret in it
     * seen whole. `$rest` hides what else is secret in what is left,
     * and `$mark` goes in the place of the secrets.
     *
     * @param \Closure(string): string $read
     * @param (\Closure(string): string)|null $rest
     */
    public static function around(string $text, Redact $policy, \Closure $read, ?\Closure $rest = null, string $mark = Redact::REDACTED): string
    {
        $whole = DriverText::passwords(self::hideTokens($text));
        $out = $read($whole);
        if ($out === $whole || strpbrk($whole, ':=') === false) {
            return $out;
        }
        $filled = $policy->hideParams(Objects::hide($whole, $policy, self::cover(...)) ?? Redact::REDACTED, self::cover(...));
        $filled = self::hideSpaced($filled, $policy, self::isRead(...), self::fill(...));
        if ($filled === $whole) {
            return $out;
        }
        $hidden = $read($filled);

        return preg_replace(self::FILLED, $mark, $rest === null ? $hidden : $rest($hidden)) ?? Redact::REDACTED;
    }

    /** The text without what is under a secret name after a space (`api_key: 8S-4932-…`), when it can't be prose. */
    public static function hideWords(string $text, Redact $policy): string
    {
        return self::hideSpaced(
            $text,
            $policy,
            static fn (string $value, string $next): bool => strlen($value) >= self::MIN_SECRET && $next !== '('
                && strlen($value) - (int) preg_match_all('/[\x80-\xBF]/', $value) >= self::MIN_SECRET
                && preg_match('/\d/', $value) === 1 && preg_match('/[A-Za-z]/', $value) === 1,
            static fn (string $value): string => Redact::REDACTED,
        );
    }

    /**
     * The text with the values `$isOne` accepts, among those of a secret name and one word, covered.
     *
     * @param \Closure(string, string): bool $isOne the value and the character after it
     * @param \Closure(string): string $cover
     */
    private static function hideSpaced(string $text, Redact $policy, \Closure $isOne, \Closure $cover): string
    {
        $out = '';
        $done = $at = 0;
        while (($found = preg_match(self::SPACED, $text, $m, PREG_OFFSET_CAPTURE, $at)) === 1) {
            // the value may be the next name
            $at = $m[0][1] + strlen($m[0][0]);
            if (preg_match(self::SPACED_VALUE, $text, $v, 0, $at) !== 1) {
                continue;
            }
            $end = $at + strlen($v[0]);
            if (!$isOne($v[0], $text[$end] ?? '') || !$policy->isSecretName($m[1][0])) {
                continue;
            }
            $out .= substr($text, $done, $at - $done) . $cover($v[0]);
            $done = $at = $end;
        }

        // a search that failed halfway does not let through what it did not look at
        return $found === false ? $out . Redact::REDACTED : $out . substr($text, $done);
    }

    /** Would a statement lose a number of the value? */
    private static function isRead(string $value): bool
    {
        return preg_match(self::NUMBER, $value) !== 1 && preg_match(self::LOOSE_NUMBER, $value) === 1;
    }

    private static function fill(string $value): string
    {
        return str_repeat(self::FILL, strlen($value));
    }

    /** The value of a field or of a parameter filled, but for what it says of the text around it. */
    private static function cover(string $value): string
    {
        if (preg_match(self::NUMBER, $value) === 1) {
            return $value;
        }
        $isWhole = preg_match(self::CLOSED, $value) === 1;

        return preg_replace_callback(
            self::PIECE,
            static fn (array $m): string => ($isWhole && $m[0] !== 'redacted') || preg_match('/\d/', $m[0]) === 1 ? self::fill($m[0]) : $m[0],
            $value,
        ) ?? Redact::REDACTED;
    }
}
