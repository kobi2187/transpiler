class Counter(var n: Int) {
    fun inc(by: Int) {
        n += by
    }
}

fun fib(n: Int): Int {
    var a = 0
    var b = 1
    for (i in 0 until n) {
        val t = a + b
        a = b
        b = t
    }
    return a
}

fun classify(x: Int): String {
    if (x < 0) {
        return "neg"
    } else if (x == 0) {
        return "zero"
    }
    return "pos"
}

fun main() {
    val c = Counter(3)
    c.inc(4)
    println("counter " + c.n)
    val xs = mutableListOf(5, 3, 8)
    xs.add(1)
    var total = 0
    for (x in xs) {
        total += x
    }
    println("fib " + fib(10) + " total " + total + " " + xs.size)
    println(classify(-2) + " " + classify(0) + " " + classify(7))
}
