# The Nim probe: an object, loops, a seq, string building. expected/nimprobe.out
# is what Nim's build prints.

type Counter = object
  n: int

proc inc(c: var Counter, by: int) =
  c.n += by

proc fib(n: int): int =
  var a = 0
  var b = 1
  for i in 0 ..< n:
    let t = a + b
    a = b
    b = t
  return a

proc classify(x: int): string =
  if x < 0:
    return "neg"
  elif x == 0:
    return "zero"
  return "pos"

proc main() =
  var c = Counter(n: 3)
  c.inc(4)
  echo "counter " & $c.n
  var xs = @[5, 3, 8]
  xs.add(1)
  var total = 0
  for x in xs:
    total += x
  echo "fib " & $fib(10) & " total " & $total & " " & $xs.len
  echo classify(-2) & " " & classify(0) & " " & classify(7)

main()
