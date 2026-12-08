// GAPS.md, "Closures that capture". A function value that reads or writes a
// variable of the scope it was made in: a counter factory, a lambda over a
// local passed to map, and a callback list. expected/gap_closures.out is
// tsx's output.

function makeCounter(): () => number {
  let n = 0;
  return () => {
    n += 1;
    return n;
  };
}

function scaleAll(xs: number[], k: number): number[] {
  return xs.map(x => x * k);
}

function main(): void {
  const c = makeCounter();
  c();
  c();
  console.log(c());                        // 3
  const d = makeCounter();
  console.log(d());                        // 1: its own n
  console.log(scaleAll([1, 2, 3], 10).join(","));   // 10,20,30
  const log: string[] = [];
  const handlers: Array<(s: string) => void> = [];
  handlers.push(s => log.push("first " + s));
  handlers.push(s => log.push("second " + s));
  for (const h of handlers) h("event");
  console.log(log.join("; "));             // first event; second event
}

main();
