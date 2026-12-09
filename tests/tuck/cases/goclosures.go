package main

import (
	"fmt"
	"sort"
	"strings"
)

type person struct {
	name string
	age  int
}

func byAge(people []person, desc bool) []person {
	out := make([]person, len(people))
	copy(out, people)
	sort.Slice(out, func(i, j int) bool {
		if desc {
			return out[i].age > out[j].age
		}
		return out[i].age < out[j].age
	})
	return out
}

func scale(xs []int, k int) []int {
	mul := func(x int) int { return x * k }
	var out []int
	for _, x := range xs {
		out = append(out, mul(x))
	}
	return out
}

func describe(words []string, sep string) string {
	wrap := func(w string, n int) string {
		return strings.Repeat(sep, n) + w + strings.Repeat(sep, n)
	}
	parts := []string{}
	for i, w := range words {
		parts = append(parts, wrap(w, i))
	}
	return strings.Join(parts, " ")
}

func main() {
	people := []person{{"ann", 31}, {"bob", 25}, {"cy", 40}, {"di", 25}}
	for _, p := range byAge(people, false) {
		fmt.Print(p.name, ":", p.age, " ")
	}
	fmt.Println()
	for _, p := range byAge(people, true) {
		fmt.Print(p.name, ":", p.age, " ")
	}
	fmt.Println()
	fmt.Println(scale([]int{1, 2, 3}, 7), describe([]string{"a", "b", "c"}, "*"))
	words := strings.Fields("pear fig apple banana kiwi")
	sort.SliceStable(words, func(i, j int) bool { return len(words[i]) < len(words[j]) })
	fmt.Println(words)
	nums := []int{5, 2, 9, 1}
	limit := 4
	sort.Slice(nums, func(a, b int) bool {
		da, db := nums[a]-limit, nums[b]-limit
		if da < 0 {
			da = -da
		}
		if db < 0 {
			db = -db
		}
		return da < db
	})
	fmt.Println(nums)
}
