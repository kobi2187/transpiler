// A `for` over tuples takes each element apart: three fields, and two,
// which are a pair's fields, not an index and an element.
// expected/rstupleloop.out is what rustc's build prints.
fn main() {
    let xs = vec![(1, 2, 3), (4, 5, 6)];
    let mut t = 0;
    for (a, b, c) in xs.iter() {
        t += a * 100 + b * 10 + c;
    }
    let pairs = vec![(1, 10), (2, 20)];
    for (k, v) in pairs.iter() {
        t += k * v;
    }
    println!("{}", t);
}
