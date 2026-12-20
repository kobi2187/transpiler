package main

import "fmt"

func classify(n int) string {
	s := ""
	switch n {
	case 0:
	case 1:
		s = "one"
		fallthrough
	case 2:
		s = s + "two"
	case 3, 4:
		s = "few"
	case -1:
		// a negative label is not a Tuck pattern: the switch becomes an if-chain
		s = "minus"
	default:
		s = "many"
	}
	return s
}

func scan(limit int) int {
	acc := 0
	for i := 0; i < limit; i++ {
		switch i % 3 {
		case 0:
			if i > 4 {
				break
			}
			acc += 100
		case 1:
			acc += 1
		default:
			acc += 10
		}
	}
	return acc
}

func grade(x int) string {
	switch {
	case x < 0, x > 100, x == 50:
		return "odd"
	case x%2 == 0:
		return "even"
	}
	return "other"
}

func main() {
	fmt.Println(classify(0), classify(1), classify(2), classify(4), classify(9), classify(-1))
	fmt.Println(scan(9))
	fmt.Println(grade(-1), grade(101), grade(50), grade(4), grade(7))
}
