<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * What MongoDB's own drivers log of each command, with their log at debug (`contract/command_log.json`): the whole of it
 * in `command`, and what came back in `reply`, each a document in JSON. The command and the names of the fields stay, as
 * in a span's query, and each value becomes `?`. The driver cuts a long one, and nothing there says where a value ends:
 * a document that is not whole goes whole.
 *
 * The names come from MongoDB's specification, which every driver follows. An app also has a `command` of its own: what
 * says that it is this log is `commandName` beside a `requestId` that is a number.
 *
 * @internal
 */
final class CommandLog
{
    /** What is between a name and its value: `command: '{`, `command{`, and `\\\"command\\\":\\\"{`, some levels down. */
    private const BETWEEN = '[ :=>"\'`\\\\\]]';

    /** A number, and not an id that starts with one. */
    private const REQUEST = '/requestid(?:' . self::BETWEEN . '{1,40}-?\d{1,20}(?![\w-])|-?\d)/i';

    /** The pieces the expressions repeat, by name, as in `StatementStart`: a character of a word, and one that is not `|` nor `"`. */
    private const PIECES = '(?(DEFINE)(?<word>(?!' . StatementStart::UNUSUAL . ')[^\s{\x80-\xBF][\x80-\xBF]{0,3}+)(?<cell>[^|\n\x80-\xBF][\x80-\xBF]{0,3}+)(?<text>[^"\n\x80-\xBF][\x80-\xBF]{0,3}+))';

    // What comes right before a document: `command: '{…`, `"reply":"{\"…`, `command{…`, and `Command reply: {…`
    private const FIELD_LEAD = '(?:command|reply)' . self::BETWEEN . '{0,40}+';

    /** .NET, the values alone: `… Command started insert shop {…`, and with how long it took. */
    private const DOTNET_LEAD = 'Command (?:started|succeeded) (?&word){1,300}+ (?&word){1,300}+ (?:[\d.,E+-]{1,30}+ )?\\\\{0,20}+["\']?';

    /** Ruby: `localhost:27017 req:7 conn:1:1 sconn:9 | shop.insert | STARTED | {"insert"=>…`. */
    private const RUBY_LEAD = ' \| STARTED \| ';

    /** The spec's sentence, which is Java's: `Command "insert" started on … The request ID is 7 and … Command: {…`. */
    private const SENTENCE = '/The request ?ID is -?\d/';
    private const RUBY = '/' . self::PIECES . '\breq:\d{1,20} (?&cell){0,300}+\|(?&cell){0,300}' . self::RUBY_LEAD . '/';

    /** Elixir's driver has a log of its own: `CMD insert "people" [documents: […]] db=0.4ms`. */
    private const ELIXIR = '/' . self::PIECES . '(?:^|' . StatementStart::SPACE . '|["\']|\[\d{1,3}m)CMD [A-Za-z]{1,40} (?:\\\\{0,20}+"(?&text){0,300}+"|-|\d{1,20}) (?=\[)/';
    private const ELIXIR_END = '/\G db=\d[\d.e+-]*ms/';

    /** `{\"insert\"…`: whatever is around the document, its own quotes have backslashes. */
    private const IS_ESCAPED = '/\G\{' . StatementStart::SPACE . '{0,20}+\\\\/';

    /** How many texts there may be one inside the other: a line of JSON in a field of another. */
    private const MAX_LEVELS = 4;
    private const ESCAPED = '/(?:\\\\u[0-9a-fA-F]{4})++|\\\\x[0-9a-fA-F]{2}|\\\\./s';
    private const LETTERS = ['n' => "\n", 'r' => "\r", 't' => "\t", 'b' => "\x08", 'f' => "\f"];

    /**
     * What the fields of the log have: the command's name, or `null` when it is another log.
     *
     * @param array<array-key, mixed> $fields
     */
    public static function commandOf(array $fields): ?string
    {
        $command = $request = null;
        foreach ($fields as $name => $value) {
            $size = strlen((string) $name);
            if ($size === 11 && strcasecmp((string) $name, 'commandName') === 0) {
                $command ??= $value;
            } elseif ($size === 9 && strcasecmp((string) $name, 'requestId') === 0) {
                $request ??= $value;
            }
        }

        return is_string($command) && (is_int($request) || is_float($request) || is_string($request)) && preg_match('/\A-?\d+\z/', (string) $request) === 1
            ? $command
            : null;
    }

    /** Is the field the one with a document? .NET writes it with a capital. */
    public static function isDocumentField(string $name): bool
    {
        return strcasecmp($name, 'command') === 0 || strcasecmp($name, 'reply') === 0;
    }

    /** What goes out of that field. The event the app listens to has the document as an object, which goes whole. */
    public static function hideField(mixed $value, string $command): string
    {
        return (is_string($value) ? self::document($value, $command) : null) ?? Redact::REDACTED;
    }

    /**
     * The documents of the command in the text, without their values.
     *
     * @return list<Edit>
     */
    public static function edits(string $text): array
    {
        if (!str_contains($text, '{') || (stripos($text, 'command') === false && stripos($text, 'started') === false)) {
            return [];
        }
        $leads = [];
        if ((stripos($text, 'commandname') !== false && preg_match(self::REQUEST, $text) !== 0) || preg_match(self::SENTENCE, $text) !== 0) {
            $leads[] = self::FIELD_LEAD;
        }
        if (str_contains($text, 'Command s') && preg_match('/' . self::PIECES . self::DOTNET_LEAD . '/', $text) !== 0) {
            $leads[] = self::DOTNET_LEAD;
        }
        if (str_contains($text, ' | STARTED | ') && preg_match(self::RUBY, $text) !== 0) {
            $leads[] = self::RUBY_LEAD;
        }

        return $leads === [] ? [] : self::documentEdits($text, '/' . self::PIECES . '(?:' . implode('|', $leads) . ')(?=\{)/i');
    }

    /** @return list<Edit> */
    private static function documentEdits(string $text, string $lead): array
    {
        $edits = [];
        $done = 0;
        while (($found = preg_match($lead, $text, $m, PREG_OFFSET_CAPTURE, $done)) === 1) {
            $from = $m[0][1] + strlen($m[0][0]);
            $mark = preg_match('/\\\\*+["\'`]\z/', $m[0][0], $quote) === 1 ? $quote[0] : '';
            $to = $mark === '' ? self::end($text, $from) : (Objects::endOfQuoted($text, $from, $mark) ?? strlen($text) + strlen($mark)) - strlen($mark);
            $hidden = $to > $from ? self::escaped(substr($text, $from, $to - $from), substr($mark, -1)) : null;
            if ($hidden === null) {
                // where the values end, nobody knows
                return [...$edits, new Edit($from - strlen($mark), strlen($text), Redact::REDACTED)];
            }
            $edits[] = new Edit($from, $to, $hidden, isWhole: true);
            $done = $to;
        }

        return $found === false ? [...$edits, new Edit($done, strlen($text), Redact::REDACTED)] : $edits;
    }

    /** Where the document that opens at `$at`, with no quotes around it, ends, or the end of the text. */
    private static function end(string $text, int $at): int
    {
        $size = strlen($text);
        if (preg_match(self::IS_ESCAPED, $text, $m, 0, $at) === 1) {
            return Objects::endOfNested($text, $at) ?? $size;
        }
        $depth = 0;
        while (($at += strcspn($text, '"{}', $at)) < $size) {
            $c = $text[$at++];
            if ($c === '"') {
                while (($at += strcspn($text, '"\\', $at)) < $size && $text[$at] === '\\') {
                    $at = min($at + 2, $size);
                }
                $at++;
            } elseif ($c === '{') {
                $depth++;
            } elseif (--$depth === 0) {
                return $at;
            }
            if ($at >= $size) {
                break;
            }
        }

        return $size;
    }

    /** The document without its values, or `null` when it is not whole. */
    private static function document(string $text, string $command = ''): ?string
    {
        json_decode($text);
        if (json_last_error() !== JSON_ERROR_NONE) {
            return null;
        }
        $out = QueryDocument::hide($text, true, $command);

        // what comes after that size was not read
        return strlen($out) > QueryDocument::MAX_OUT ? null : $out;
    }

    /** The document as it is in a text inside another, with the backslashes of each: it goes out the same way. */
    private static function escaped(string $written, string $quote): ?string
    {
        $mark = preg_match(self::IS_ESCAPED, $written) === 1 ? '"' : $quote;
        $text = $written;
        for ($level = 0; $level <= self::MAX_LEVELS; $level++) {
            $hidden = self::document($text);
            if ($hidden !== null) {
                return $level === 0 ? $hidden : self::escape($hidden, $mark, $level);
            }
            if (!str_contains($text, '\\')) {
                return null;
            }
            $text = preg_replace_callback(self::ESCAPED, self::unescape(...), $text);
            if ($text === null) {
                return null;
            }
        }

        return null;
    }

    private static function escape(string $text, string $mark, int $levels): string
    {
        $pairs = ['\\' => '\\\\'] + ($mark === '' ? [] : [$mark => '\\' . $mark]);
        for (; $levels > 0; $levels--) {
            $text = strtr($text, $pairs);
        }

        return $text;
    }

    /** @param array<array-key, string> $m */
    private static function unescape(array $m): string
    {
        $c = $m[0][1];
        if (($c === 'u' || $c === 'x') && strlen($m[0]) > 2) {
            // the two halves of a character come together
            $read = json_decode('"' . str_replace('\x', '\u00', $m[0]) . '"');

            return is_string($read) ? $read : "\u{FFFD}";
        }

        return self::LETTERS[$c] ?? $c;
    }

    /**
     * The arguments of the command that Elixir's driver logs.
     *
     * @return list<Edit>
     */
    public static function elixirEdits(string $text): array
    {
        if (!str_contains($text, 'CMD ') || preg_match(self::ELIXIR, $text, $m, PREG_OFFSET_CAPTURE) !== 1) {
            return [];
        }
        $from = $m[0][1] + strlen($m[0][0]);
        // what comes last: a value may have one too
        $to = strlen($text);
        while (($to = strrpos(substr($text, 0, $to), ' db=')) !== false && $to >= $from) {
            if (preg_match(self::ELIXIR_END, $text, $m, 0, $to) === 1) {
                return [new Edit($from, $to, Redact::REDACTED)];
            }
        }

        return [new Edit($from, strlen($text), Redact::REDACTED)];
    }
}
