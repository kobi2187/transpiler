package main

import (
	"fmt"
	"math"
)

// neg shares its name with a field the float helpers read
func neg(x float64) float64 { return -x }

func main() {
	for _, x := range []float64{0, 1, 253, 2.5, 123456, 1234567, 12345678, 1e20, 1e21, 1e-4, 1.5e-5, 0.1, 1.0 / 3, -0.0, 100000, 1000000, 3e6, math.Inf(1), math.NaN(), 1.7976931348623157e308, 5e-324} {
		fmt.Println(x, fmt.Sprintf("%v|%g", x, x))
	}
	var f32 float32 = 0.1
	fmt.Println(f32)
	z := 0.0
	fmt.Println(neg(z), z*-1, -0.0, neg(math.Inf(1)))
	fmt.Println(math.Mod(7.5, 2), math.Mod(-7.5, 2), math.Mod(1e300, 3))
	fmt.Println(math.Round(-2.5), math.Trunc(-2.5), math.Exp(0), math.Hypot(3, 4), math.Atan2(0, 1), math.Cbrt(8))
}
