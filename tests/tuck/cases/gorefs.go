package main

import "fmt"

type Point struct{ X, Y int }

type Counter struct{ n int }

func (c *Counter) Inc()        { c.n++ }
func (c Counter) Peek() int    { c.n += 100; return c.n }
func (p Point) Moved(dx int) Point {
	p.X += dx
	return p
}

func scale(p *Point, k int) {
	p.X *= k
	p.Y *= k
}

func reset(p *Point) bool {
	if p.X == 0 {
		return false
	}
	*p = Point{}
	return true
}

func fill(xs []int, v int) {
	for i := range xs {
		xs[i] = v
	}
}

func grow(xs []int) []int {
	xs = append(xs, 9)
	return xs
}

func tally(m map[string]int, words []string) int {
	for _, w := range words {
		m[w]++
	}
	return len(m)
}

func scaleTwice(p *Point) { scale(p, 2); scale(p, 3) }

func swapMin(a, b *int) (int, int) {
	if *b < *a {
		*a, *b = *b, *a
	}
	return *a, *b
}

func main() {
	p := Point{1, 2}
	scale(&p, 10)
	fmt.Println(p.X, p.Y)
	scaleTwice(&p)
	fmt.Println(p.X, p.Y)
	ok := reset(&p)
	fmt.Println(ok, p.X, p.Y)
	q := Point{5, 5}.Moved(3)
	fmt.Println(q.X, q.Y)
	xs := make([]int, 3)
	fill(xs, 7)
	ys := grow(xs)
	fmt.Println(xs, ys)
	m := map[string]int{}
	n := tally(m, []string{"a", "b", "a"})
	fmt.Println(n, m["a"])
	var c Counter
	c.Inc()
	c.Inc()
	fmt.Println(c.Peek(), c.n)
	a, b := 9, 4
	lo, hi := swapMin(&a, &b)
	fmt.Println(lo, hi, a, b)
}
