package main

import (
	"fmt"
	"strings"
)

func sum(label string, xs ...int) string {
	t := 0
	for _, x := range xs {
		t += x
	}
	return fmt.Sprintf("%s=%d(%d)", label, t, len(xs))
}

func reverseBytes(s string) string {
	b := []byte(s)
	for i, j := 0, len(b)-1; i < j; i, j = i+1, j-1 {
		b[i], b[j] = b[j], b[i]
	}
	return string(b)
}

func reverseRunes(s string) string {
	r := []rune(s)
	for i, j := 0, len(r)-1; i < j; i, j = i+1, j-1 {
		r[i], r[j] = r[j], r[i]
	}
	return string(r)
}

type stack struct {
	items []int
}

func (s *stack) push(vs ...int) {
	s.items = append(s.items, vs...)
}

func (s *stack) empty() bool {
	return s.items == nil || len(s.items) == 0
}

func main() {
	fmt.Println(sum("none"), sum("one", 4), sum("three", 1, 2, 3))
	ns := []int{5, 6, 7}
	fmt.Println(sum("spread", ns...))
	fmt.Println(reverseBytes("hello"), reverseRunes("héllo wörld"))
	var buf []byte
	if buf == nil {
		buf = append(buf, 'a', 'b')
	}
	buf = append(buf, "cde"...)
	fmt.Println(string(buf), len(buf))
	dst := make([]int, 3)
	n := copy(dst, []int{9, 8, 7, 6})
	fmt.Println(dst, n)
	m := copy(dst, []int{1})
	fmt.Println(dst, m)
	bs := make([]byte, 4)
	copy(bs, "xyz")
	fmt.Println(bs, string(bs[:3]))
	s := "a/b/c"
	fmt.Println(strings.IndexByte(s, '/'), strings.LastIndexByte(s, '/'), strings.IndexRune("héllo", 'l'), strings.ContainsRune(s, 'c'))
	fmt.Println(s[0] == 'a', s[1], int(s[2]))
	st := &stack{}
	fmt.Println(st.empty())
	st.push(1, 2)
	st.push()
	st.push(ns...)
	fmt.Println(st.items, st.empty())
	var mm map[string]int
	fmt.Println(mm == nil, len(mm))
}
