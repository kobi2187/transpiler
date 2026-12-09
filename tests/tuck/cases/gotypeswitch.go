package main

import "fmt"

type Shape interface {
	Area() float64
}

type Circle struct{ R float64 }
type Rect struct{ W, H float64 }
type Tri struct{ B, H float64 }

func (c Circle) Area() float64 { return 3 * c.R * c.R }
func (r *Rect) Area() float64  { return r.W * r.H }
func (t Tri) Area() float64    { return t.B * t.H / 2 }

func describe(s Shape) string {
	switch v := s.(type) {
	case Circle:
		return fmt.Sprintf("circle r=%v", v.R)
	case *Rect:
		if v.W == v.H {
			return "square"
		}
		return fmt.Sprintf("rect %vx%v", v.W, v.H)
	default:
		return fmt.Sprintf("other %v", v.Area())
	}
}

func count(shapes []Shape) (int, int) {
	round, flat := 0, 0
	for _, s := range shapes {
		switch s.(type) {
		case Circle:
			round++
		case *Rect, Tri:
			flat++
		}
	}
	return round, flat
}

func firstBig(shapes []Shape) float64 {
	total := 0.0
	for i, s := range shapes {
		switch x := s.(type) {
		case Tri:
			if x.B > 5 {
				break
			}
			total += x.Area()
		case nil:
			total = -1
		default:
			if i > 2 {
				continue
			}
			total += x.Area() * 10
		}
	}
	return total
}

func main() {
	shapes := []Shape{Circle{1}, &Rect{2, 3}, &Rect{4, 4}, Tri{6, 2}, Tri{2, 3}}
	for _, s := range shapes {
		fmt.Println(describe(s))
	}
	r, f := count(shapes)
	fmt.Println(r, f)
	fmt.Println(firstBig(shapes))
}
