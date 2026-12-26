<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The `ignore_errors` option (`contract/ignore_errors.json`), as in Sentry: errors that never go to Fita, by their
 * type or message. A text matches when it appears, with the same case, in the message or in `Type: message`; an
 * expression, when it finds itself in either.
 *
 * @internal
 */
final class IgnoreErrors
{
    /** @var list<string> */
    private array $texts = [];

    /** @var list<string> */
    private array $expressions = [];

    /**
     * @param mixed $option a list of texts and of `['regex' => '/pattern/']`
     * @param \Closure(string): void $warn
     */
    public function __construct(mixed $option, \Closure $warn)
    {
        if ($option === null) {
            return;
        }
        if (!is_array($option) || !array_is_list($option)) {
            $warn('ignore_errors must be a list of texts or of [\'regex\' => \'/pattern/\']: none is ignored.');

            return;
        }
        $wrong = false;
        foreach ($option as $item) {
            if (is_string($item)) {
                // an empty text would ignore every error
                if ($item !== '') {
                    $this->texts[] = $item;
                }
            } elseif (is_array($item) && is_string($item['regex'] ?? null) && @preg_match($item['regex'], '') !== false) {
                $this->expressions[] = $item['regex'];
            } else {
                $wrong = true;
            }
        }
        if ($wrong) {
            $warn('ignore_errors takes texts and [\'regex\' => \'/pattern/\'] with a valid expression: the other items are left out.');
        }
    }

    public function matches(string $type, string $message): bool
    {
        // the message is inside the second one, but an expression with ^ needs each on its own
        foreach ([$message, $type . ': ' . $message] as $text) {
            foreach ($this->texts as $wanted) {
                if (str_contains($text, $wanted)) {
                    return true;
                }
            }
            foreach ($this->expressions as $pattern) {
                if (@preg_match($pattern, $text) === 1) {
                    return true;
                }
            }
        }

        return false;
    }
}
