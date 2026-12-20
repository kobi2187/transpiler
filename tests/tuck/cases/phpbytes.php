<?php
// A string literal whose bytes are not UTF-8 (a file signature): PHP strings
// are bytes, built here from them (phpcompat php_binary_string).
// expected/phpbytes.out is what `php` prints.
function main(): void {
  $sig = "\xD0\xCF\x11\xE0";
  $s = "\xD0\xCF" . "ok";
  echo strlen($sig) . " " . ord($sig[1]) . " " . strlen($s) . "\n";
}
main();
