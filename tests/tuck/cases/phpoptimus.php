<?php
// Optimus (github.com/jenssegers/optimus, MIT): integer id obfuscation by a
// prime, its modular inverse and a xor mask, with a main exercising it.
// expected/phpoptimus.out is what php prints.

namespace Jenssegers\Optimus;


class Optimus
{
    /**
     * Default bit size for of the max integer value.
     */
    const DEFAULT_SIZE = 31;

    /**
     * @var string
     */
    private $mode = 'native';

    /**
     * Use GMP extension functions.
     */
    const MODE_GMP = 'gmp';

    /**
     * Use native PHP implementation.
     */
    const MODE_NATIVE = 'native';

    /**
     * @var int
     */
    private $prime;

    /**
     * @var int
     */
    private $inverse;

    /**
     * @var int
     */
    private $xor;

    /**
     * @var int
     */
    private $max;

    public function __construct(int $prime, int $inverse, int $xor = 0, int $size = self::DEFAULT_SIZE)
    {
        $this->prime = $prime;
        $this->inverse = $inverse;
        $this->xor = $xor;
        $this->max = 2 ** $size - 1;

        // Switch to GMP if 32 bit system, or working with larger primes.
        if (PHP_INT_SIZE === 4 || $size > 31) {
            $this->setMode(static::MODE_GMP);
        }
    }

    public function encode(int $value): int
    {
        if ($this->mode === self::MODE_GMP) {
            return (gmp_intval(gmp_mul($value, $this->prime)) & $this->max) ^ $this->xor;
        }

        return (($value * $this->prime) & $this->max) ^ $this->xor;
    }

    public function decode(int $value): int
    {
        if ($this->mode === static::MODE_GMP) {
            return gmp_intval(gmp_mul($value ^ $this->xor, $this->inverse)) & $this->max;
        }

        return (($value ^ $this->xor) * $this->inverse) & $this->max;
    }

    public function setMode(string $mode)
    {
        if (!in_array($mode, [static::MODE_GMP, static::MODE_NATIVE])) {
            throw new InvalidArgumentException('Unknown mode: ' . $mode);
        }

        if ($mode === static::MODE_GMP && !extension_loaded('gmp')) {
            throw new InvalidArgumentException(
                'The GNU Multiple Precision functions are required for calculations on your system.'
            );
        }

        $this->mode = $mode;
    }
}

function main(): void
{
    $o = new Optimus(1580030173, 59260789, 1163945558);
    $ids = [0, 1, 2, 15, 1000, 123456, 2147483647];
    foreach ($ids as $id) {
        $enc = $o->encode($id);
        $dec = $o->decode($enc);
        echo $id . " " . $enc . " " . $dec . "\n";
    }
    $plain = new Optimus(1580030173, 59260789);
    echo $plain->encode(20) . " " . $plain->decode($plain->encode(20)) . "\n";
    $small = new Optimus(7, 3, 0, 4);
    for ($i = 0; $i < 16; $i++) {
        echo $small->encode($i) . " ";
    }
    echo "\n";
}

main();
