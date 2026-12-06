package main

import (
	"fmt"
	"sort"
	"strings"
)

func wordCount(text string) map[string]int {
	counts := make(map[string]int)
	for _, w := range strings.Fields(text) {
		counts[strings.ToLower(w)]++
	}
	return counts
}

func sortedKeys(m map[string]int) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

var romans = map[string]int{"I": 1, "V": 5, "X": 10}

func roman(s string) int {
	total := 0
	prev := 0
	for i := len(s) - 1; i >= 0; i-- {
		v := romans[s[i:i+1]]
		if v < prev {
			total -= v
		} else {
			total += v
			prev = v
		}
	}
	return total
}

func main() {
	c := wordCount("the cat The dog the end")
	for _, k := range sortedKeys(c) {
		fmt.Println(k, c[k])
	}
	if n, ok := c["cat"]; ok {
		fmt.Println("cat", n)
	}
	_, found := c["bird"]
	fmt.Println(found, len(c))
	delete(c, "the")
	c["dog"] += 10
	c["new"] = 7
	sum := 0
	for _, v := range c {
		sum += v
	}
	fmt.Println(len(c), sum, c["missing"])
	fmt.Println(roman("XIV"), roman("VIII"))
	ages := map[string]int{}
	ages["bob"] = 30
	nums := []int{3, 1, 2}
	sort.Ints(nums)
	fmt.Println(ages["bob"], nums)
}
