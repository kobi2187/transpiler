# Nim's language constructs, as the Nim front end reads them: objects and
# inheritance, enums and `case` (ranges, `elif` branches), `result` and the
# implicit return, `if` as an expression, `div` and `mod`, ranges, tuples
# and unpacking, `var` parameters, labeled blocks, `$`, `&` and `echo`.
# Few library calls: those are the compat layer's. expected/nimconstructs.out
# is what Nim's build prints.

type
  Color = enum
    Red, Green, Blue
  Shape = ref object of RootObj
    name: string
  Rect = ref object of Shape
    w, h: float
  Point = object
    x, y: int

proc describe(c: Color): string =
  case c
  of Red: "red"
  of Green, Blue: "cool"

proc grade(n: int): string =
  case n
  of 90..100: result = "A"
  of 80..89: result = "B"
  elif n < 0: result = "?"
  else: result = "C"

proc sumTo(n: int): int =
  for i in 1..n:
    result += i

proc minMax(a, b: int): (int, int) =
  if a < b: (a, b) else: (b, a)

proc bump(p: var Point, dx: int) =
  p.x += dx
  inc p.y

proc area(r: Rect): float = r.w * r.h

proc firstAbove(xs: seq[int], limit: int): int =
  result = -1
  block search:
    for i, x in xs:
      if x > limit:
        result = i
        break search

proc main() =
  echo describe(Red), " ", describe(Blue), " ", Green
  echo grade(95), grade(85), grade(10), grade(-1), " ", sumTo(10)
  let (lo, hi) = minMax(9, 4)
  echo "lo=", lo, " hi=", hi
  var p = Point(x: 1, y: 2)
  p.bump(10)
  echo p.x, ",", p.y
  let r = Rect(name: "rect", w: 2.0, h: 3.5)
  echo r.name, " ", area(r), " ", r.area
  echo 17 div 5, " ", 17 mod 5, " ", 7 / 2, " ", -7 div 2
  let parity = if 7 mod 2 == 0: "even" else: "odd"
  echo "7 is ", parity
  var squares: seq[int] = @[]
  for i in 0 ..< 5:
    squares.add(i * i)
  echo squares.len, " ", squares[4], " ", firstAbove(squares, 5)
  var t = 0
  while t < 10:
    t += 3
  echo t, " ", $t & "!"

main()
