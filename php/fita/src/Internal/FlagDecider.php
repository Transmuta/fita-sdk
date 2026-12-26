<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The decision of a flag for the current user, and what it leaves behind: the variant in the user's logs
 * and trace, and the exposure, once per flag, user and variant every 24 h.
 *
 * @internal
 */
final class FlagDecider
{
    private const EXPOSURE_TTL = 86400;

    /** Past this, a long process starts over empty: what is kept between requests still answers. */
    private const MAX_EXPOSED = 10000;

    private bool $closed = false;

    /** @var array<string, float> the exposures this process has already seen, and when they expire */
    private array $exposed = [];

    /** @param \Closure(array<string, mixed>, int): void $event sends an event, with its priority */
    public function __construct(
        public readonly FlagRules $rules,
        public readonly Cohorts $cohorts,
        private readonly Scopes $scopes,
        private readonly \Closure $event,
        private readonly Store $store,
        private readonly Clock $clock,
        private readonly Alerts $alerts,
    ) {
    }

    /** @return array{variant: string, value: string, kind: mixed}|null `null` without the flag's rules */
    public function decide(string $name): ?array
    {
        $flag = $this->rules->get($name);
        if ($flag === null) {
            return null;
        }
        $scope = $this->scopes->current();
        $context = $this->context($scope);
        [$variant, $value] = $this->answer($flag, $context);
        Bridge::tell(static fn (TracingBridge $t) => $t->onFlag($name, $variant));
        if ($scope !== null) {
            $scope->flags[$name] = $variant;
            // an answer that is about to change does not count: the experiment would keep the user in the wrong variant
            if (!Flags::citesCohort($flag) || $this->cohorts->knows($context)) {
                $this->expose($name, $variant, $scope->id);
            }
        }

        return ['variant' => $variant, 'value' => $value, 'kind' => $flag['kind'] ?? null];
    }

    /**
     * Every flag decided for the user, as the browser takes them (`bootstrap`), without counting exposure. `$browser`
     * keeps only those Fita marks for the browser; a Fita that does not say which ones gives none.
     *
     * @return array<string, array{variant: string, value: string}>
     */
    public function decideAll(bool $browser): array
    {
        $flags = $this->rules->all();
        if ($browser && $flags !== [] && array_filter($flags, static fn (array $f): bool => array_key_exists('client_side', $f)) === []) {
            $this->alerts->alert('getBrowserFlags', 'this Fita does not say which flags the browser may see: getBrowserFlags() gives none, so no flag meant for the server shows in the page.');

            return [];
        }
        $context = $this->context($this->scopes->current());
        $out = [];
        foreach ($flags as $name => $flag) {
            if (!$browser || ($flag['client_side'] ?? null) === true) {
                [$variant, $value] = $this->answer($flag, $context);
                $out[$name] = ['variant' => $variant, 'value' => $value];
            }
        }

        return $out;
    }

    /**
     * The variant and the value.
     *
     * @param array<string, mixed> $flag
     * @param array<string, mixed> $context
     * @return array{0: string, 1: string}
     */
    private function answer(array $flag, array $context): array
    {
        $decision = Flags::citesCohort($flag) ? $this->cohorts->answer(Flags::text($flag['key']), $context) : null;
        $decision ??= Flags::evaluate($flag, $context);

        return [Flags::text($decision['variant']), $decision['value']];
    }

    /** After the client's `close`, the last rules keep answering, and no exposure is sent. */
    public function close(): void
    {
        $this->closed = true;
    }

    private function expose(string $name, string $variant, string $person): void
    {
        if ($this->closed) {
            return;
        }
        $key = hash('sha256', $name . "\0" . $person . "\0" . $variant);
        $now = $this->clock->now();
        if (($this->exposed[$key] ?? 0.0) > $now) {
            return;
        }
        if (count($this->exposed) >= self::MAX_EXPOSED) {
            $this->exposed = [];
        }
        $this->exposed[$key] = $now + self::EXPOSURE_TTL;
        if ($this->store->once('exp:' . $key, self::EXPOSURE_TTL)) {
            ($this->event)(['type' => 'exposure', 'flag' => $name, 'variant' => $variant] + Recorder::person($person), 1);
        }
    }

    /**
     * What the rules can ask about the user. Their name is not here: no rule uses it.
     *
     * @return array<string, mixed>
     */
    private function context(?UserScope $scope): array
    {
        return Person::context($scope?->id, $scope->traits ?? [], $this->scopes->context()?->device);
    }
}
