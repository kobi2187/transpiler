<?php
// foreach over an array of arrays, each value taken apart: `$k => [$a, $b]`.
// expected/phpkvlist.out is what `php` prints.
function main(): void {
  $m = ["x" => [1, 2], "y" => [3, 4]];
  $t = 0;
  foreach ($m as $k => [$a, $b]) { $t += $a * 10 + $b; }
  echo $t . "\n";
}
main();
