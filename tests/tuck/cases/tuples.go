package main

import "fmt"

type Point struct {
	X, Y int
}

var primes = []int{2, 3, 5, 7}
var home = Point{X: 1, Y: 2}
var title = "tuples"

func divmod(a, b int) (int, int) {
	return a / b, a % b
}

// named results, a bare return
func minmax(xs []int) (lo, hi int) {
	lo, hi = xs[0], xs[0]
	for _, x := range xs {
		if x < lo {
			lo = x
		}
		if x > hi {
			hi = x
		}
	}
	return
}

// a tuple-valued call forwarded as the result
func thirds(a int) (int, int) {
	return divmod(a, 3)
}

func vowel(c rune) bool {
	switch c {
	case 'a', 'e', 'i', 'o', 'u':
		return true
	}
	return false
}

func fib(n int) int {
	a, b := 0, 1
	for i := 0; i < n; i++ {
		a, b = b, a+b
	}
	return a
}

func main() {
	q, r := divmod(17, 5)
	_, r2 := divmod(9, 4)
	lo, hi := minmax(primes)
	t1, t2 := thirds(10)
	q, _ = divmod(100, 7)
	xs := []int{1, 2, 3}
	xs[0], xs[2] = xs[2], xs[0]
	fmt.Println(q, r, r2, lo, hi, t1, t2, xs[0], xs[2])
	fmt.Println(fib(10), vowel('e'), vowel('z'), home.X+home.Y, len(primes), title)
	total := 0
	for i, p := range primes {
		total += i * p
	}
	for i := range xs {
		total += i
	}
	fmt.Println(total)
}
