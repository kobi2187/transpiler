// The TypeScript probe: a class, loops, an array, string building.
// expected/tsprobe.out is what `tsx tsprobe.ts` prints.

class Counter {
  n: number;
  constructor(start: number) { this.n = start; }
  inc(by: number): void { this.n += by; }
}

function fib(n: number): number {
  let a = 0;
  let b = 1;
  for (let i = 0; i < n; i++) {
    const t = a + b;
    a = b;
    b = t;
  }
  return a;
}

function classify(x: number): string {
  if (x < 0) {
    return "neg";
  } else if (x === 0) {
    return "zero";
  }
  return "pos";
}

function main(): void {
  const c = new Counter(3);
  c.inc(4);
  console.log("counter " + c.n);
  const xs: number[] = [5, 3, 8];
  xs.push(1);
  let total = 0;
  for (const x of xs) {
    total += x;
  }
  console.log("fib " + fib(10) + " total " + total + " " + xs.length);
  console.log(classify(-2) + " " + classify(0) + " " + classify(7));
}

main();
