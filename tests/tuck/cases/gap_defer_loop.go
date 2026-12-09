// GAPS.md, "defer in a loop". Go runs a deferred call when the function
// returns, so a defer in a loop body piles up and runs in reverse at the
// end. expected/gap_defer_loop.out is `go run`'s output.
package main

import "fmt"

func visit() {
	for i := 0; i < 3; i++ {
		defer fmt.Println("deferred", i)
		fmt.Println("loop", i)
	}
	fmt.Println("end of visit")
}

func main() {
	visit()
}
