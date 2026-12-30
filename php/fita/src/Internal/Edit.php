<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * A piece of a text and what goes in its place (`Edits`).
 *
 * @internal
 */
final class Edit
{
    /** @param bool $isWhole a whole document: what starts inside it, as a sentence in one of its values, also ends inside it */
    public function __construct(
        public readonly int $from,
        public readonly int $to,
        public readonly string $instead,
        public readonly bool $isWhole = false,
    ) {}
}
