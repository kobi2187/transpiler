package main

import (
	"fmt"
	"strings"
)

type Op func(a, b int) int

type Rule struct {
	Name  string
	Check func(string) bool
}

func add(a, b int) int { return a + b }
func mul(a, b int) int { return a * b }

func fold(xs []int, start int, op Op) int {
	acc := start
	for _, x := range xs {
		acc = op(acc, x)
	}
	return acc
}

func mapStrs(xs []string, f func(string) string) []string {
	out := []string{}
	for _, x := range xs {
		out = append(out, f(x))
	}
	return out
}

func isShort(s string) bool { return len(s) < 4 }

func apply(rules []Rule, s string) []string {
	var hits []string
	for _, r := range rules {
		if r.Check(s) {
			hits = append(hits, r.Name)
		}
	}
	return hits
}

func each(xs []int, f func(int)) {
	for _, x := range xs {
		f(x)
	}
}

func show(x int) { fmt.Println("item", x) }

func main() {
	each([]int{1, 2}, show)
	xs := []int{1, 2, 3, 4}
	fmt.Println(fold(xs, 0, add), fold(xs, 1, mul))
	fmt.Println(fold(xs, 0, func(a, b int) int { return a*10 + b }))
	up := mapStrs([]string{"a", "bc"}, strings.ToUpper)
	ex := mapStrs([]string{"a", "bc"}, func(s string) string { return s + "!" })
	fmt.Println(up, ex)
	rules := []Rule{
		{Name: "short", Check: isShort},
		{Name: "go", Check: func(s string) bool { return strings.HasPrefix(s, "go") }},
	}
	fmt.Println(apply(rules, "gopher"), apply(rules, "go"))
	var op Op = mul
	fmt.Println(op(6, 7))
}
