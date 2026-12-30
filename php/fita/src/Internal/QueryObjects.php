<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * An object with a query, turned into text: `{"query":"select … = ?","bindings":["ana"],"time":0.5}`. The query stays
 * without its values, and the parameters go away. With no statement in it, the text is the app's.
 *
 * What PHP writes is here too: a `var_export` and a `print_r`, which is how an app logs Laravel's query log, and the
 * line of Monolog in JSON, with the query in `message` and its parameters in the list of `context`.
 *
 * @internal
 */
final class QueryObjects
{
    private const NAMES = '(?:(?<query>sql|query|statement|raw|message|msg)|params|parameters|binds?|bindings|args|values|replacements|instance|context(?=[^\w[]++\[))';

    /** A field with a query or with its parameters, up to what opens its value. */
    private const FIELD = '/(?:\A|[,{([]|' . StatementStart::SPACE . ')\K(?<open>\\\\*+["\'])?' . self::NAMES . '(?<close>\\\\*+["\'])?' . StatementStart::SPACE . '{0,4}(?:=>|:)'
        . StatementStart::SPACE . '{0,20}(?<value>\\\\*+["\'`]|[[{]|array \(|-?\d[\w.]*+)/i';

    /** The query of a `print_r`, with nothing around it. */
    private const PRINTED_QUERY = '/\[(?:sql|query|statement|raw|message|msg)\] => \K/i';

    /** The parameters of a `print_r`, whose list closes in the column where it opens. */
    private const PRINTED = '/\[' . self::NAMES . '\] => Array\n( *+)\(\n\K/i';

    /** What opens, what closes and the quote, in a `var_export`. */
    private const EXPORTED = '/\(|\)|(?<!\\\\)\\\\*+["\']/';

    public static function hide(string $text, bool $mysql, ?Sequence $order = null): string
    {
        // knex's has a rule of its own
        if (strpbrk($text, '{[(') === false || preg_match('/sql|query|statement|raw|message|msg/i', $text) !== 1 || str_contains($text, '__knexQueryUid')) {
            return $text;
        }

        return self::fields(self::printed($text), $mysql, $order);
    }

    private static function fields(string $text, bool $mysql, ?Sequence $order): string
    {
        $statements = new StatementStart($text);
        $fields = [];
        $hasQuery = false;
        $order?->of($text);
        $at = $last = 0;
        while (($found = preg_match(self::FIELD, $text, $m, PREG_OFFSET_CAPTURE | PREG_UNMATCHED_AS_NULL, $at)) === 1) {
            $at = $m[0][1] + strlen((string) $m[0][0]);
            $value = (string) $m['value'][0];
            $isQuery = $m['query'][0] !== null;
            $isQuoted = strpbrk($value[-1], '"\'`') !== false;
            if ($m['open'][0] !== $m['close'][0] || substr_compare($text, Redact::REDACTED, $at - 1, strlen(Redact::REDACTED)) === 0
                || ($isQuery && !($isQuoted && $statements->isAt($at)))) {
                // what opened may have the fields: `{"message":{"query":"…"}}`
                $at--;
                continue;
            }
            [$from, $end] = match (true) {
                $isQuoted => [$at, ($past = Objects::endOfQuoted($text, $at, $value)) === null ? strlen($text) : $past - strlen($value)],
                $value === '[' || $value === '{' => [$at, self::inside($text, $at, Objects::endOfNested($text, $at - 1))],
                $value[-1] === '(' => [$at, self::inside($text, $at, self::endOfExported($text, $at))],
                default => [$at - strlen($value), $at],
            };
            if ($isQuery && $order?->isBefore($last, $m[0][1]) === true) {
                break;
            }
            $last = $end;
            $hasQuery = $hasQuery || $isQuery;
            $fields[] = [$isQuery, $from, $end];
            $at = max($at, $end);
        }
        if ($found === false) {
            return Redact::REDACTED;
        }
        if (!$hasQuery) {
            return $text;
        }
        $out = '';
        $done = 0;
        foreach ($fields as [$isQuery, $from, $end]) {
            // each one on its own: a quote that never closes would be looked for in the rest of the text, for each of them
            $value = substr($text, $from, $end - $from);
            if ($isQuery) {
                $values = new StatementValues($value, $mysql, $text[$from - 1] === "'");
                $values->hideIn(0, strlen($value));
                $value = $values->end();
            } elseif (trim($value) !== '') {
                $value = Redact::REDACTED;
            }
            $out .= substr($text, $done, $from - $done) . $value;
            $done = $end;
        }

        return $out . substr($text, $done);
    }

    /** Right before what closes the list, or the end of a text that was cut. */
    private static function inside(string $text, int $from, ?int $past): int
    {
        return $past === null ? strlen($text) : max($from, $past - 1);
    }

    /** After the parenthesis that closes the `array (` that ends at `$at`, or `null` if it does not close. */
    private static function endOfExported(string $text, int $at): ?int
    {
        for ($depth = 1; $at !== null && preg_match(self::EXPORTED, $text, $m, PREG_OFFSET_CAPTURE, $at) === 1;) {
            $at = $m[0][1] + strlen($m[0][0]);
            if ($m[0][0] === '(') {
                $depth++;
            } elseif ($m[0][0] !== ')') {
                $at = Objects::endOfQuoted($text, $at, $m[0][0]);
            } elseif (--$depth === 0) {
                return $at;
            }
        }

        return null;
    }

    /** The text of a `print_r` without the parameters of its queries. */
    private static function printed(string $text): string
    {
        if (!str_contains($text, '] => Array') || !self::hasPrintedQuery($text)) {
            return $text;
        }
        $out = '';
        $done = $at = 0;
        while (($found = preg_match(self::PRINTED, $text, $m, PREG_OFFSET_CAPTURE, $at)) !== 0) {
            if ($found === false) {
                return Redact::REDACTED;
            }
            $at = $m[0][1];
            $close = strpos($text, "\n" . end($m)[0] . ')', $at - 1);
            $end = $close === false ? strlen($text) : $close;
            if ($end > $at) {
                $out .= substr($text, $done, $at - $done) . Redact::REDACTED;
                $done = $at = $end;
            }
        }

        return $out . substr($text, $done);
    }

    private static function hasPrintedQuery(string $text): bool
    {
        $statements = new StatementStart($text);
        for ($at = 0; ($found = preg_match(self::PRINTED_QUERY, $text, $m, PREG_OFFSET_CAPTURE, $at)) === 1; $at = $m[0][1]) {
            if ($statements->isAt($m[0][1])) {
                return true;
            }
        }

        return $found === false;
    }
}
