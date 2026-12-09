// A switch lowered by the shared passes (switch_breaks.nim): `fallthrough`,
// a `break` inside a case (it leaves the switch, not the loop), and a
// tagless `case a, b, c:`. `go run` prints 3021 small neg big, then 3024.
// tests/nim_backend/run.sh checks the Nim the default target writes.
package main

import "fmt"

func classify(n int) string {
	switch {
	case n == 1, n == 2, n == 3:
		return "small"
	case n < 0:
		return "neg"
	}
	return "big"
}

func main() {
	total := 0
	for i := 0; i < 6; i++ {
		switch i {
		case 0:
			total += 1
			fallthrough
		case 1:
			total += 10
		case 2:
			if total > 5 {
				break
			}
			total += 100
		default:
			total += 1000
		}
	}
	fmt.Println(total, classify(3), classify(-1), classify(7))
	for i := 0; i < 3; i++ {
		switch {
		case i == 1:
			if total > 0 {
				break
			}
			total = -1
		}
		total += 1
	}
	fmt.Println(total)
}
