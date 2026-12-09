use std::collections::HashMap;

trait Shape {
    fn area(&self) -> f64;
    fn name(&self) -> String;
}

struct Circle {
    r: f64,
}

struct Rect {
    w: f64,
    h: f64,
}

impl Shape for Circle {
    fn area(&self) -> f64 {
        3.0 * self.r * self.r
    }
    fn name(&self) -> String {
        String::from("circle")
    }
}

impl Shape for Rect {
    fn area(&self) -> f64 {
        self.w * self.h
    }
    fn name(&self) -> String {
        "rect".to_string()
    }
}

impl Rect {
    fn new(w: f64, h: f64) -> Rect {
        Rect { w, h }
    }
    fn grow(&mut self, by: f64) {
        self.w += by;
        self.h += by;
    }
}

#[derive(Clone, Copy, PartialEq)]
enum Color {
    Red,
    Green,
    Blue,
}

fn describe(c: Color) -> &'static str {
    match c {
        Color::Red => "warm",
        Color::Blue => "cool",
        _ => "plain",
    }
}

fn fib(n: u32) -> u64 {
    let mut a: u64 = 0;
    let mut b: u64 = 1;
    for _ in 0..n {
        let t = a + b;
        a = b;
        b = t;
    }
    a
}

fn sum(xs: &[i64]) -> i64 {
    let mut total = 0;
    for x in xs {
        total += x;
    }
    total
}

fn main() {
    let mut r = Rect::new(2.0, 3.0);
    r.grow(1.0);
    println!("rect {} {}", r.name(), r.area());
    let c = Circle { r: 1.5 };
    println!("{} {:.2}", c.name(), c.area());
    let v = vec![1, 2, 3, 4];
    println!("sum={}", sum(&v));
    let mut counts: HashMap<String, i32> = HashMap::new();
    for w in "a b a c".split(' ') {
        *counts.entry(w.to_string()).or_insert(0) += 1;
    }
    println!("a={}", counts["a"]);
    println!("{} {}", describe(Color::Red), describe(Color::Green));
    let mut i = 0;
    while i < 3 {
        i += 1;
    }
    let label = if i == 3 { "three" } else { "other" };
    println!("{} fib10={}", label, fib(10));
}
