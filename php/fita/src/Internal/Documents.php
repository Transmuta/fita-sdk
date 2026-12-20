<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * CPF, CNPJ (Brazilian tax ids) and card numbers in the middle of a text, found by their format and
 * verified by their check digits: an 11-digit order number is not a CPF.
 *
 * @internal
 */
final class Documents
{
    /**
     * Runs of 11 to 19 digits, with a dot, dash, slash or space between them, that touch no ASCII letter or
     * digit on either side: the release SHA, a UUID and a hexadecimal id are not documents. The cost: a CPF
     * glued to a letter ("CPF52998224725") is not found by its text (a field with a sensitive name is still
     * redacted by name).
     */
    private const DIGIT_RUN = '/(^|[^0-9A-Za-z])([0-9](?:[ .\/-]?[0-9]){10,18})(?![0-9A-Za-z])/';

    /** The text with each document replaced by `$mark`, or `null` if PCRE did not finish the search. */
    public static function hide(string $text, string $mark): ?string
    {
        return preg_replace_callback(self::DIGIT_RUN, static function (array $m) use ($mark): string {
            return self::isDocument((string) preg_replace('/[^0-9]/', '', $m[2])) ? $m[1] . $mark : $m[0];
        }, $text);
    }

    /** @param string $digits 11 to 19 digits */
    private static function isDocument(string $digits): bool
    {
        $n = strlen($digits);
        // all digits the same (a zeroed UUID) pass the arithmetic, and are not a document
        if ($digits === str_repeat($digits[0], $n)) {
            return false;
        }

        return ($n === 11 && self::isCpf($digits))
            || ($n === 14 && self::isCnpj($digits))
            || ($n >= 13 && self::isCard($digits));
    }

    /** The card, by the Luhn algorithm. */
    private static function isCard(string $digits): bool
    {
        $total = 0;
        $len = strlen($digits);
        for ($i = 0; $i < $len; $i++) {
            $d = (int) $digits[$len - 1 - $i];
            if ($i % 2 === 1) {
                $d *= 2;
                if ($d > 9) {
                    $d -= 9;
                }
            }
            $total += $d;
        }

        return $total % 10 === 0;
    }

    private static function isCpf(string $d): bool
    {
        foreach ([9, 10] as $size) {
            $total = 0;
            for ($i = 0; $i < $size; $i++) {
                $total += (int) $d[$i] * ($size + 1 - $i);
            }
            $r = ($total * 10) % 11;
            if (($r === 10 ? 0 : $r) !== (int) $d[$size]) {
                return false;
            }
        }

        return true;
    }

    private static function isCnpj(string $d): bool
    {
        $weights = [
            12 => [5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2],
            13 => [6, 5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2],
        ];
        foreach ($weights as $size => $row) {
            $total = 0;
            foreach ($row as $i => $weight) {
                $total += (int) $d[$i] * $weight;
            }
            $r = $total % 11;
            if (($r < 2 ? 0 : 11 - $r) !== (int) $d[$size]) {
                return false;
            }
        }

        return true;
    }
}
