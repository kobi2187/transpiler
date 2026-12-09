// Scala's language constructs, as the Scala front end reads them: traits,
// case classes, match, while, for-comprehensions, lambdas, tuples, Option,
// string interpolation, if as a value. Few library calls: those are the
// compat layer's. expected/scconstructs.out is what Scala 2.13 prints.
//
// Known gaps (expected/scconstructs.gap is what the translation prints):
// - `made` is a mutable static; Tuck's only module state is an actor's, so
//   the write is left out and `made` reads 0
// - `Option.isEmpty` is library (stage D): a pending stub reads 0

trait Shape {
  def area: Double
  def name: String = "shape"
}

case class Rect(w: Double, h: Double) extends Shape {
  def area: Double = w * h
  override def name: String = "rect"
}

case class Circle(r: Double) extends Shape {
  def area: Double = 3.0 * r * r
}

object Geometry {
  val unit = 1
  var made = 0

  def describe(s: Shape): String = s match {
    case Rect(w, h) if w == h => "square " + w
    case Rect(w, h) => "rect " + w + "x" + h
    case Circle(r) => "circle " + r
    case _ => "other"
  }

  def grade(n: Int): String = {
    val g = if (n >= 90) "A" else if (n >= 80) "B" else "C"
    g
  }

  def sumTo(n: Int): Int = {
    var i = 0
    var total = 0
    while (i <= n) {
      total += i
      i += 1
    }
    total
  }

  def firstEven(xs: List[Int]): Option[Int] = {
    for (x <- xs) {
      if (x % 2 == 0) return Some(x)
    }
    None
  }

  def minMax(a: Int, b: Int): (Int, Int) = if (a < b) (a, b) else (b, a)

  def main(args: Array[String]): Unit = {
    val shapes = List(Rect(2.0, 2.0), Rect(2.0, 3.0), Circle(1.0))
    for (s <- shapes) {
      made += 1
      println(describe(s) + " " + s.name + " " + s.area)
    }
    println(grade(95) + grade(85) + grade(10) + " " + sumTo(10))
    val squares = for (i <- 1 to 4) yield i * i
    var acc = 0
    for (q <- squares) acc += q
    println(s"squares sum $acc made $made unit $unit")
    val double = (x: Int) => x * 2
    println(double(21))
    val (lo, hi) = minMax(9, 4)
    println(s"lo=$lo hi=$hi")
    firstEven(List(3, 5, 8, 7)) match {
      case Some(v) => println("first even " + v)
      case None => println("no even")
    }
    println(firstEven(List(1, 3)).isEmpty)
    val n = 7
    val parity = n % 2 match {
      case 0 => "even"
      case _ => "odd"
    }
    println(s"$n is $parity")
  }
}
