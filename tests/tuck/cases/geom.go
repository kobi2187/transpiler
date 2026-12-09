package main

import (
	"fmt"
	"math"
)

type Shape interface {
	Area() float64
	Perimeter() float64
}

type Rect struct {
	W float64
	H float64
}

type Circle struct {
	R float64
}

func (r Rect) Area() float64      { return r.W * r.H }
func (r Rect) Perimeter() float64 { return 2 * (r.W + r.H) }

func (c Circle) Area() float64      { return math.Pi * c.R * c.R }
func (c Circle) Perimeter() float64 { return 2 * math.Pi * c.R }

type Counter struct {
	N int
}

func (c *Counter) Inc(by int) {
	c.N = c.N + by
}

func gcd(a, b int) int {
	for b != 0 {
		t := b
		b = a % b
		a = t
	}
	return a
}

func collatz(n int) int {
	steps := 0
	for n != 1 {
		if n%2 == 0 {
			n = n / 2
		} else {
			n = 3*n + 1
		}
		steps++
	}
	return steps
}

func sumTo(n int) int {
	total := 0
	for i := 1; i <= n; i++ {
		if i%3 == 0 {
			continue
		}
		total = total + i
	}
	return total
}

func grade(score int) string {
	switch {
	case score >= 90:
		return "A"
	case score >= 80:
		return "B"
	default:
		return "C"
	}
}

func main() {
	var r Rect
	r.W = 3
	r.H = 4
	var c Circle
	c.R = 1
	var shapes []Shape
	shapes = append(shapes, r)
	shapes = append(shapes, c)
	total := 0.0
	for i := 0; i < len(shapes); i++ {
		total = total + shapes[i].Area()
	}
	fmt.Println("area", r.Area(), "perimeter", r.Perimeter())
	var k Counter
	k.Inc(2)
	k.Inc(3)
	fmt.Println("counter", k.N, "collatz", collatz(27), "sum", sumTo(10))
	fmt.Println(grade(95), grade(85), grade(10), "gcd", gcd(84, 36))
	if total > 15.0 {
		fmt.Println("total ok")
	}
}
