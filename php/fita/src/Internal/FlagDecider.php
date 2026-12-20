<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The decision of a flag for the current user, and what it leaves behind: the variant in the user's logs
 * and trace, and the exposure, once per flag and user every 24 h.
 *
 * @internal
 *
 * @phpstan-import-type Scope from Scopes
 */
final class FlagDecider
{
    private const EXPOSURE_TTL = 86400;

    private bool $closed = false;

    /** @var array<string, true> the exposures this process has already seen */
    private array $exposed = [];

    /** @param \Closure(array<string, mixed>, int): void $event sends an event, with its priority */
    public function __construct(
        public readonly FlagRules $rules,
        public readonly Cohorts $cohorts,
        private readonly Scopes $scopes,
        private readonly \Closure $event,
        private readonly Store $store,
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
        $context = self::context($scope);
        $decision = Flags::citesCohort($flag) ? $this->cohorts->answer($name, $context) : null;
        $decision ??= Flags::evaluate($flag, $context);
        $variant = Flags::text($decision['variant']);
        Bridge::tell(static fn (TracingBridge $t) => $t->onFlag($name, $variant));
        if ($scope !== null) {
            $this->scopes->sawFlag($name, $variant);
            $this->expose($name, $variant, $scope['user']['id']);
        }

        return ['variant' => $variant, 'value' => $decision['value'], 'kind' => $flag['kind'] ?? null];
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
        $key = hash('sha256', $name . "\0" . $person);
        if (isset($this->exposed[$key])) {
            return;
        }
        $this->exposed[$key] = true;
        if ($this->store->once('exp:' . $key, self::EXPOSURE_TTL)) {
            ($this->event)(['type' => 'exposure', 'flag' => $name, 'variant' => $variant] + Recorder::person($person), 1);
        }
    }

    /**
     * What the rules can ask about the user. Their name is not here: no rule uses it.
     *
     * @param Scope|null $scope
     * @return array<string, string>
     */
    private static function context(?array $scope): array
    {
        return $scope === null ? [] : array_filter(
            array_intersect_key($scope['user'], ['id' => true, 'email' => true, 'company' => true]),
            static fn (string $v): bool => $v !== '',
        );
    }
}
