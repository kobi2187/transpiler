// TypeScript's language constructs, as the TypeScript front end reads them:
// interfaces, abstract classes and super, enums, switch with fallthrough,
// lambdas, destructuring, default parameters, template literals, `??` and
// `?.`, getters and setters, statics, generics, labeled loops. Few library
// calls: those are the compat layer's. expected/tsconstructs.out is what
// `tsx tsconstructs.ts` prints.
//
// Known gap (expected/tsconstructs.gap is what the translation prints):
// `Base.made` is a mutable static; Tuck's only module state is an actor's,
// so its writes are left out and it reads 0.

interface Shape {
  area(): number;
  label(): string;
}

abstract class Base implements Shape {
  static made = 0;
  constructor(protected kind: string) {
    Base.made++;
  }
  abstract area(): number;
  label(): string {
    return this.kind + ":" + this.area();
  }
}

class Rect extends Base {
  constructor(private w: number, private h: number) {
    super("rect");
  }
  area(): number {
    return this.w * this.h;
  }
}

class Circle extends Base {
  constructor(private r: number) {
    super("circle");
  }
  area(): number {
    return 3 * this.r * this.r;
  }
  label(): string {
    return "round " + super.label();
  }
}

enum Color { Red, Green, Blue }
enum Mode { Fast = "fast", Slow = "slow" }

class Temp {
  private c = 0;
  get celsius(): number { return this.c; }
  set celsius(v: number) { this.c = v; }
  get fahrenheit(): number { return this.c * 9 / 5 + 32; }
}

function describe(c: Color): string {
  switch (c) {
    case Color.Red:
      return "red";
    case Color.Green:
    case Color.Blue:
      return "cool";
    default:
      return "?";
  }
}

// (a closure that captures a local is a Tuck gap of its own: Tuck has no
// closures, so the lambdas here capture nothing)
const twice = (x: number): number => x * 2;

function greet(name: string, greeting: string = "hello"): string {
  return `${greeting}, ${name}!`;
}

function first<T>(xs: T[], fallback: T): T {
  return xs.length > 0 ? xs[0] : fallback;
}

function findPair(limit: number): string {
  outer:
  for (let i = 1; i < limit; i++) {
    for (let j = 1; j < limit; j++) {
      if (i * j === 12) {
        return `${i}x${j}`;
      }
      if (j > i) continue outer;
    }
  }
  return "none";
}

function main(): void {
  const shapes: Shape[] = [new Rect(2, 3), new Circle(1)];
  for (const s of shapes) {
    console.log(s.label());
  }
  console.log("made " + Base.made);
  console.log(describe(Color.Red) + " " + describe(Color.Blue) + " " + Mode.Slow);
  const t = new Temp();
  t.celsius = 100;
  console.log(`${t.celsius}C is ${t.fahrenheit}F`);
  console.log(twice(6));
  console.log(greet("ada") + " " + greet("bob", "hi"));
  const point = { x: 3, y: 4 };
  const { x, y } = point;
  const [p, q] = [x * 2, y * 2];
  console.log(p + q, x / y, 7 % 3, 2 ** 10);
  const missing: string | null = null;
  console.log(missing ?? "default", first([5, 6], 0), first<number>([], -1));
  let i = 0;
  do {
    i += 2;
  } while (i < 7);
  console.log(i, findPair(10), 0.1 + 0.2, 1 / 3);
  // typed arrays: n zeros, and a store wraps to the element's width
  const bytes = new Uint8Array(4);
  bytes[0] = 300;
  bytes[1] = -1;
  const words = new Int16Array(2);
  words[0] = 40000;
  const fs = new Float64Array(2);
  fs[1] = 2.5;
  console.log(bytes[0], bytes[1], bytes[2], bytes.length, words[0], fs[1]);
}

main();
