<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * Says, of the queries of a text in order, whether a sentence of a driver starts before one of them. What comes first is
 * what the text is: that query may be in the value the sentence repeats, which whoever fills in a form chooses.
 *
 * @internal
 */
final class Sequence
{
    /** The size of what comes after the first of those queries, in the text where it is the largest. */
    public int $rest = 0;

    private string $text = '';

    /** @var list<string>|null */
    private ?array $starts = null;

    /** @var array<string, int> */
    private array $found = [];

    private int $line = 0;

    private int $next = -1;

    /** The next queries are of this text. */
    public function of(string $text): self
    {
        $this->text = $text;
        $this->starts = null;
        $this->found = [];
        $this->next = -1;

        return $this;
    }

    /** Does a sentence start from `$from` on, and before the query at `$query`? */
    public function isBefore(int $from, int $query): bool
    {
        if ($this->starts === null) {
            [$this->starts, $this->line] = DriverText::startsIn($this->text);
        }
        if ($this->next < $from) {
            $this->next = min($this->line < $from ? strlen($this->text) : $this->line, DriverText::seek($this->text, $this->starts, $from, $this->found));
        }
        if ($this->next >= $query) {
            return false;
        }
        $this->rest = max($this->rest, strlen($this->text) - $query);

        return true;
    }
}
