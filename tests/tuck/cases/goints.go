package main

import "fmt"

const (
	offset32 = 2166136261
	prime32  = 16777619
	offset64 = 14695981039346656037
	prime64  = 1099511628211
	mask     = 1<<12 - 1
	big      = mask &^ 0xF0
	name     = "fnv" + "-" + "1a"
	nameLen  = len(name)
)

func fnv32(s string) uint32 {
	h := uint32(offset32)
	for i := 0; i < len(s); i++ {
		h ^= uint32(s[i])
		h *= prime32
	}
	return h
}

func fnv64(s string) uint64 {
	var h uint64 = offset64
	for i := 0; i < len(s); i++ {
		h ^= uint64(s[i])
		h *= prime64
	}
	return h
}

func narrow() {
	var b byte = 250
	for i := 0; i < 10; i++ {
		b++
	}
	var i8 int8 = 127
	i8++
	var u16 uint16 = 3
	u16 -= 5
	one, zero, five := int32(1), uint32(0), uint8(5)
	x := one << 31
	y := zero - 1
	fmt.Println(b, i8, u16, x, y, ^five, -(zero + 1))
	v200, v300, vn, m1, v3g := 200, 300, -40000, -1, 3000000000
	fmt.Println(int8(v200), uint8(v300), int16(vn), uint32(m1), int32(v3g))
	f := 3.99
	fmt.Println(int(f), uint8(f*100), int(-f))
}

func unsigned() {
	var a uint64 = 1 << 63
	var b uint64 = 3
	fmt.Println(a, a+a, a > b, b < a, a/b, a%b, a*b, a-b, b-a)
	c := a >> 62
	fmt.Println(c, ^uint64(0), ^uint64(0)/10)
	var w uint64 = 18446744073709551615
	w += 2
	fmt.Println(w, float64(a))
}

func main() {
	fmt.Println(fnv32(""), fnv32("hello"), fnv32("The quick brown fox"))
	fmt.Println(fnv64(""), fnv64("hello"), fnv64("The quick brown fox"))
	fmt.Println(mask, big, name, nameLen)
	narrow()
	unsigned()
	fmt.Println(7&^5, -7/2, -7%2, 7>>1, -8>>1, 1<<10)
}
