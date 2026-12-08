// GAPS.md, "Concurrency". Goroutines send on a channel and main gathers:
// a fan-in. expected/gap_concurrency.out is `go run`'s output.
package main

import "fmt"

func square(n int, out chan<- int) {
	out <- n * n
}

func main() {
	out := make(chan int)
	for i := 1; i <= 4; i++ {
		go square(i, out)
	}
	sum := 0
	for i := 0; i < 4; i++ {
		sum += <-out
	}
	fmt.Println(sum) // 30
}
