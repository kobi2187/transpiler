package main

import "fmt"

func findPair(grid [][]int, want int) (int, int) {
	ri, ci := -1, -1
Search:
	for i := 0; i < len(grid); i++ {
		for j := 0; j < len(grid[i]); j++ {
			if grid[i][j] == want {
				ri, ci = i, j
				break Search
			}
		}
	}
	return ri, ci
}

func skipRows(grid [][]int) int {
	total := 0
Rows:
	for i := 0; i < len(grid); i++ {
		for _, v := range grid[i] {
			if v < 0 {
				continue Rows
			}
			if v > 100 {
				break Rows
			}
			total += v
		}
		total += 1000
	}
	return total
}

func switchInLoop(xs []int) int {
	n := 0
Loop:
	for _, x := range xs {
		switch {
		case x == 0:
			continue Loop
		case x < 0:
			break Loop
		}
		n += x
	}
	return n
}

func trace(name string) string {
	fmt.Println("enter", name)
	return name
}

func un(name string) {
	fmt.Println("leave", name)
}

func work(n int) int {
	defer un(trace("work"))
	x := n
	defer fmt.Println("deferred x =", x)
	x = x * 2
	defer func() {
		fmt.Println("closure sees x =", x)
	}()
	x += 1
	return x
}

func main() {
	grid := [][]int{{1, 2, 3}, {4, 5, 6}, {7, 8, 9}}
	fmt.Println(findPair(grid, 5))
	fmt.Println(findPair(grid, 10))
	fmt.Println(skipRows([][]int{{1, 2}, {3, -1, 50}, {4}, {200, 5}, {6}}))
	fmt.Println(switchInLoop([]int{1, 0, 2, 3, -1, 4}))
	fmt.Println("result", work(5))
}
