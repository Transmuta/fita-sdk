<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * A log line the app wrote as JSON (`contract/log-lines.json`): the object becomes a log with its own message, level
 * and fields. Without this the whole JSON was the message: no field could be filtered, and a `"severity":"warning"`
 * arrived as `info`.
 *
 * @internal
 */
final class LogLine
{
    /** Lines over this stay as text, unread: parsing is paid in the app's process. */
    private const MAX_BYTES = 65536;

    /** Fita's level for each logger's level name. */
    private const LEVEL_OF_NAME = [
        'debug' => 'debug', 'dbug' => 'debug', 'trace' => 'debug', 'verbose' => 'debug', 'silly' => 'debug',
        'fine' => 'debug', 'finer' => 'debug', 'finest' => 'debug',
        'info' => 'info', 'information' => 'info', 'informational' => 'info', 'notice' => 'info', 'http' => 'info',
        'log' => 'info', 'config' => 'info',
        'warn' => 'warn', 'warning' => 'warn',
        'error' => 'error', 'eror' => 'error', 'err' => 'error', 'severe' => 'error', 'fatal' => 'error',
        'panic' => 'error', 'dpanic' => 'error', 'crit' => 'error', 'critical' => 'error', 'alert' => 'error',
        'emerg' => 'error', 'emergency' => 'error',
    ];

    /** The names loggers give the message, the level and the time, in the order they are read. */
    private const MESSAGE = ['message', 'msg', '@m', 'short_message'];
    private const LEVEL = ['level', 'severity', 'lvl', 'levelname', 'loglevel', '@l', 'log.level'];
    private const TIME = ['timestamp', 'time', 'ts', '@t', '@timestamp'];

    /**
     * The log in a JSON line, or `null` when the line is not one (it stays as text). `$level` is the one the line came
     * with, used when the object does not say its own.
     *
     * @return array{message: string, level: string, fields: array<array-key, mixed>}|null
     */
    public static function read(string $line, string $level): ?array
    {
        if (strlen($line) > self::MAX_BYTES) {
            return null;
        }
        $text = trim($line);
        if (!str_starts_with($text, '{') || !str_ends_with($text, '}')) {
            return null;
        }
        $parsed = json_decode($text);
        if (!$parsed instanceof \stdClass) {
            return null;
        }
        $record = (array) $parsed;
        $message = $text;
        foreach (self::MESSAGE as $name) {
            if (is_string($record[$name] ?? null) && $record[$name] !== '') {
                $message = $record[$name];
                break;
            }
        }
        foreach (self::LEVEL as $name) {
            $said = self::level($record[$name] ?? null);
            if ($said !== null) {
                $level = $said;
                break;
            }
        }

        return ['message' => $message, 'level' => $level, 'fields' => array_diff_key($record, array_flip([...self::MESSAGE, ...self::LEVEL, ...self::TIME]))];
    }

    /** Fita's level for a logger's, by name or by pino's number; `null` when it is not one. */
    private static function level(mixed $raw): ?string
    {
        if (is_int($raw) || is_float($raw)) {
            return match (true) {
                $raw >= 50 => 'error',
                $raw >= 40 => 'warn',
                $raw >= 30 => 'info',
                default => 'debug',
            };
        }

        return is_string($raw) ? self::LEVEL_OF_NAME[strtolower($raw)] ?? null : null;
    }
}
