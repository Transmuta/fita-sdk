<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * A search PHP did not finish (a PCRE limit), in a text that then can't leave the app.
 *
 * @internal
 */
final class Unfinished extends \RuntimeException {}
