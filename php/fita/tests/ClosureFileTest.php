<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Internal\ClosureFile;
use FitaSh\Internal\Redact;
use FitaSh\Internal\Trail;
use PHPUnit\Framework\TestCase;

/** The source of a closure that Laravel serialized, which PHP gives as the name of its file. */
final class ClosureFileTest extends TestCase
{
    private const SOURCE = "laravel-serializable-closure://function () { return 'ana'; }";

    /** The one of a process that did not read it, or of a text that was cut: nothing says where it ends. */
    public function testASourceNobodyKnowsGoesToTheEnd(): void
    {
        foreach ([
            'in ' . self::SOURCE . ' on line 7' => 'in laravel-serializable-closure',
            'x ' . str_replace('/', '\\/', self::SOURCE) => 'x laravel-serializable-closure',
            "a\n" . self::SOURCE . "\nb\n" . self::SOURCE => "a\nlaravel-serializable-closure",
            'laravel-serializable-closure(7): f()' => 'laravel-serializable-closure(7): f()',
            '/app/x.php' => '/app/x.php',
        ] as $given => $clean) {
            self::assertSame($clean, ClosureFile::hide($given));
            self::assertSame($clean, (new Redact(['patterns' => false]))->text($given));
        }
        $trail = new Trail();
        $trail->log(1.0, 'info', 'in ' . self::SOURCE, new Redact());
        self::assertSame('in laravel-serializable-closure', $trail->values()[0]['message']);
    }

    /** One that this process read is only its name, wherever it is and with what comes after it. */
    public function testASourceThisProcessReadIsOnlyItsName(): void
    {
        $wrapper = new class () {
            /** @var resource|null */
            public $context;
            private string $rest = '';

            public function stream_open(string $path): bool
            {
                $this->rest = '<?php return ' . explode('://', $path, 2)[1] . ';';

                return true;
            }

            public function stream_read(int $count): string
            {
                $read = substr($this->rest, 0, $count);
                $this->rest = substr($this->rest, $count);

                return $read;
            }

            public function stream_eof(): bool
            {
                return $this->rest === '';
            }

            /** @return array{} */
            public function stream_stat(): array
            {
                return [];
            }

            public function stream_set_option(): bool
            {
                return false;
            }
        };
        stream_wrapper_register(ClosureFile::NAME, $wrapper::class);
        try {
            $short = ClosureFile::NAME . "://fn () => 'é (4): /'";
            $long = $short . " . 'ana'";
            foreach ([$short, $long] as $source) {
                (include $source)();
            }
        } finally {
            stream_wrapper_unregister(ClosureFile::NAME);
        }
        $name = ClosureFile::NAME;
        $given = "f(), called in $long on line 7\n#0 $short(3): {closure:$long:2}() " . json_encode($long) . json_encode($long, 320);
        self::assertSame("f(), called in $name on line 7\n#0 $name(3): {closure:$name:2}() \"$name\"\"$name\"", ClosureFile::hide($given));
    }
}
