<?php

// The coverage of a folder's tests, with a floor: PHPUnit measures its own process, and what ran in the processes the
// tests start is added here (the end of the process, the fatal error, the `php -S` pages).
//
//   php scripts/coverage.php <folder> <floor> [phpunit options]
//   php scripts/coverage.php fita 90
//
// Needs the pcov extension. Outside php.ini, its path goes in PCOV_SO=/path/to/pcov.so. What each folder measures is in
// the <source> of its phpunit.xml.dist.
declare(strict_types=1);

use SebastianBergmann\CodeCoverage\Data\RawCodeCoverageData;
use SebastianBergmann\CodeCoverage\Report\Text;
use SebastianBergmann\CodeCoverage\Report\Thresholds;

[, $name, $floor] = $argv + [1 => '', 2 => ''];
$root = dirname(__DIR__) . '/' . $name;
if ($name === '' || !is_numeric($floor) || !is_file($root . '/vendor/autoload.php')) {
    fwrite(STDERR, "usage: php scripts/coverage.php <folder> <floor>, after a composer install in the folder\n");
    exit(64);
}
$extension = (string) getenv('PCOV_SO');
$dir = sys_get_temp_dir() . '/fita-coverage-' . bin2hex(random_bytes(6));
mkdir($dir, 0700);
try {
    $process = proc_open(
        [
            PHP_BINARY, ...($extension !== '' ? ['-d', 'extension=' . $extension] : []), '-d', 'pcov.enabled=1', '-d', 'pcov.directory=' . dirname(__DIR__),
            'vendor/bin/phpunit', '--no-progress', '--coverage-php', $dir . '/phpunit.cov', ...array_slice($argv, 3),
        ],
        [STDIN, STDOUT, STDERR],
        $pipes,
        $root,
        ['FITA_COVERAGE' => $dir] + getenv(),
    );
    $code = is_resource($process) ? proc_close($process) : 1;
    if ($code !== 0 || !is_file($dir . '/phpunit.cov')) {
        fwrite(STDERR, "the tests failed, or pcov is not on: there is no coverage to count\n");
        exit($code ?: 1);
    }
    require $root . '/vendor/autoload.php';
    /** @var SebastianBergmann\CodeCoverage\CodeCoverage $coverage */
    $coverage = require $dir . '/phpunit.cov';
    foreach (glob($dir . '/*.json') ?: [] as $i => $file) {
        $coverage->append(RawCodeCoverageData::fromXdebugWithoutPathCoverage(json_decode((string) file_get_contents($file), true)), 'process ' . $i);
    }
} finally {
    array_map('unlink', glob($dir . '/*') ?: []);
    rmdir($dir);
}
echo (new Text(Thresholds::default(), true))->process($coverage);
$report = $coverage->getReport();
$percent = 100 * $report->numberOfExecutedLines() / max(1, $report->numberOfExecutableLines());
printf("\n%s: %.2f%% of lines, with the processes the tests start (floor: %s%%)\n", $name, $percent, $floor);
exit($percent < (float) $floor ? 1 : 0);
