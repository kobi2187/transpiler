<?php

class Counter {
    public int $n;
    public function __construct(int $start) { $this->n = $start; }
    public function inc(int $by): void { $this->n += $by; }
}

function fib(int $n): int {
    $a = 0;
    $b = 1;
    for ($i = 0; $i < $n; $i++) {
        $t = $a + $b;
        $a = $b;
        $b = $t;
    }
    return $a;
}

function classify(int $x): string {
    if ($x < 0) {
        return "neg";
    } elseif ($x == 0) {
        return "zero";
    }
    return "pos";
}

function main(): void {
    $c = new Counter(3);
    $c->inc(4);
    echo "counter " . $c->n . "\n";
    $xs = [5, 3, 8];
    $xs[] = 1;
    $total = 0;
    foreach ($xs as $x) {
        $total += $x;
    }
    echo "fib " . fib(10) . " total " . $total . " " . count($xs) . "\n";
    echo classify(-2) . " " . classify(0) . " " . classify(7) . "\n";
}

main();
