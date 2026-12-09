<?php
// PHP's standard functions as phpcompat maps them. expected/phpstd.out is
// what PHP prints.

function title(string $s): string {
    return ucfirst(strtolower(trim($s)));
}

function main(): void {
    $words = explode(",", "pear,Apple,fig");
    echo implode("|", $words) . " " . count($words) . "\n";
    echo strtoupper("abc") . " " . str_repeat("ab", 3) . " " . strlen("hello") . "\n";
    echo str_replace("o", "0", "foo boo") . " " . substr("abcdef", 2, 3) . " " . substr("abcdef", -2) . "\n";
    echo title("  hELLO world ") . "\n";
    echo (str_contains("haystack", "st") ? "yes" : "no") . " " . (str_starts_with("haystack", "hay") ? "yes" : "no") . "\n";
    $pos = strpos("hello", "l");
    echo $pos . " " . (strpos("hello", "z") === false ? "none" : "some") . "\n";
    $nums = [3, 1, 2];
    sort($nums);
    echo implode(",", $nums) . " " . array_sum($nums) . " " . max($nums) . " " . min($nums) . "\n";
    echo (in_array(2, $nums) ? "in" : "out") . " " . intdiv(7, 2) . " " . abs(-5) . "\n";
    $r = array_reverse($nums);
    echo implode(",", $r) . " " . str_pad("7", 3, "0", STR_PAD_LEFT) . " " . ltrim("  x") . "|" . rtrim("x  ") . "|\n";
}

main();
