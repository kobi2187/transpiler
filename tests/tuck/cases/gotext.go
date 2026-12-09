package main

import (
	"errors"
	"fmt"
	"strconv"
	"strings"
)

type ParseError struct {
	Pos int
}

func (e ParseError) Error() string {
	return fmt.Sprintf("parse error at %d", e.Pos)
}

var ErrEmpty = errors.New("empty input")

func parseDigits(s string) (int, error) {
	if s == "" {
		return 0, ErrEmpty
	}
	n := 0
	for i, c := range s {
		if c < '0' || c > '9' {
			return 0, ParseError{Pos: i}
		}
		n = n*10 + int(c-'0')
	}
	return n, nil
}

func sum(fields string) (int, error) {
	total := 0
	for _, f := range strings.Split(fields, ",") {
		v, err := strconv.Atoi(strings.TrimSpace(f))
		if err != nil {
			return 0, fmt.Errorf("field %q: %v", f, err)
		}
		total += v
	}
	return total, nil
}

func join(xs []string) string {
	var sb strings.Builder
	for i, x := range xs {
		if i > 0 {
			sb.WriteString(", ")
		}
		sb.WriteString(x)
	}
	sb.WriteByte('!')
	return sb.String()
}

func title(s string) string {
	words := strings.Fields(s)
	out := make([]string, 0, len(words))
	for _, w := range words {
		out = append(out, strings.ToUpper(w[:1])+strings.ToLower(w[1:]))
	}
	return strings.Join(out, " ")
}

func runes(s string) string {
	res := ""
	for i, r := range s {
		res += fmt.Sprintf("%d:%c ", i, r)
	}
	return res
}

func main() {
	n, err := parseDigits("123")
	fmt.Println(n, err == nil)
	_, err = parseDigits("12x4")
	if err != nil {
		fmt.Println("error:", err.Error())
	}
	_, err = parseDigits("")
	fmt.Println(err, errors.Is(err, ErrEmpty))
	t, err := sum("1, 2,3")
	fmt.Println(t, err)
	_, err = sum("1,x")
	fmt.Println(err)
	fmt.Println(join([]string{"a", "b", "c"}))
	fmt.Println(title("hello  WORLD of go"))
	fmt.Println(runes("aé€"))
	xs := []int{1, 2, 3, 4, 5}
	fmt.Println(len(xs[1:3]), xs[3:][0], strings.Repeat("=", 3), strings.Contains("seafood", "foo"))
	fmt.Printf("%s has %d items, hex %x, %v%%\n", "list", len(xs), 255, 1.5)
	zeros := make([]int, 3)
	fmt.Println(len(zeros), zeros[2], strings.Index("chicken", "ken"), strings.HasSuffix("a.go", ".go"))
	fmt.Println(strings.ReplaceAll("a-b-c", "-", "+"), string(rune(65)), strconv.Itoa(42)+"!")
}
