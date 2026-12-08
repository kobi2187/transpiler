// The Scala probe: a class, loops, a buffer, string building. expected/scprobe.out
// is what Scala 2.13 prints.
import scala.collection.mutable.ArrayBuffer

class Counter(var n: Int) {
  def inc(by: Int): Unit = {
    n += by
  }
}

object ScProbe {
  def fib(n: Int): Int = {
    var a = 0
    var b = 1
    for (i <- 0 until n) {
      val t = a + b
      a = b
      b = t
    }
    a
  }

  def classify(x: Int): String = {
    if (x < 0) {
      return "neg"
    } else if (x == 0) {
      return "zero"
    }
    "pos"
  }

  def main(args: Array[String]): Unit = {
    val c = new Counter(3)
    c.inc(4)
    println("counter " + c.n)
    val xs = ArrayBuffer(5, 3, 8)
    xs += 1
    var total = 0
    for (x <- xs) {
      total += x
    }
    println("fib " + fib(10) + " total " + total + " " + xs.length)
    println(classify(-2) + " " + classify(0) + " " + classify(7))
  }
}
