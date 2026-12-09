// A unit struct (no fields) as a value: one object, a marker that a trait
// is implemented for. expected/rsunit.out is rustc's output.

struct Celsius;
struct Fahrenheit;

trait Scale {
    fn name(&self) -> String;
    fn from_c(&self, c: f64) -> f64;
}

impl Scale for Celsius {
    fn name(&self) -> String { String::from("C") }
    fn from_c(&self, c: f64) -> f64 { c }
}

impl Scale for Fahrenheit {
    fn name(&self) -> String { String::from("F") }
    fn from_c(&self, c: f64) -> f64 { c * 9.0 / 5.0 + 32.0 }
}

fn show(s: &dyn Scale, c: f64) {
    println!("{}{}", s.from_c(c), s.name());
}

fn main() {
    show(&Celsius, 100.0);
    show(&Fahrenheit, 100.0);
}
