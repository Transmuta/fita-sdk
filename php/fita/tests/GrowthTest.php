<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Tests\Support\Contract;
use FitaSh\Tests\Support\Growth;
use PHPUnit\Framework\TestCase;

/** The measure of the cost tests: it has to see a rule that is quadratic. */
final class GrowthTest extends TestCase
{
    use Contract;

    public function testAQuadraticRuleIsSeen(): void
    {
        $limits = self::load('driver_text.json')['cost_growth'];
        // each `ab` looks for an end that is not there
        $quadratic = static function (string $text): void {
            for ($i = 0; $i < strlen($text); $i += 2) {
                strcspn($text, 'z', $i);
            }
        };
        // a busy machine may make the part look slow once
        for ($i = 0, $ratio = 0; $i < 3 && $ratio <= $limits['max_ratio']; $i++) {
            $ratio = Growth::ratio($limits, [['ab', 8000]], $quadratic);
        }
        self::assertGreaterThan($limits['max_ratio'], $ratio);
        self::assertLessThanOrEqual($limits['max_ratio'], Growth::ratio($limits, [['ab', 8000]], static fn (string $text): int => substr_count($text, 'ab')));
    }
}
