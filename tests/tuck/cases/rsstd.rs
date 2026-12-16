// Rust's std as rscompat maps it: str and char methods, Vec changes, sets,
// maps, integer methods. expected/rsstd.out is what Rust prints.
use std::collections::{BTreeSet, HashMap, HashSet};

fn caesar(s: &str, k: u32) -> String {
    let mut out = String::new();
    for c in s.chars() {
        if c.is_ascii_lowercase() {
            let d = c.to_digit(36).unwrap() - 10;
            let shifted = (d + k) % 26 + 10;
            out.push_str(&std::char::from_digit(shifted, 36).unwrap().to_string());
        } else if c.is_ascii_uppercase() {
            out.push(c.to_ascii_lowercase());
        } else {
            out.push(c);
        }
    }
    out
}

fn main() {
    let text = "  Hello Wide World  ";
    let t = text.trim();
    println!("[{}] [{}] [{}]", t, text.trim_start(), text.trim_end());
    println!("{:?} {:?} {}", t.find("o"), t.rfind("o"), t.contains("Wide"));
    println!("{}", caesar("Abc xyz", 3));
    let parts: Vec<&str> = "a,,b".split(",").collect();
    println!("{} {}", parts.len(), "x".repeat(3));
    let mut v = vec![3, 1, 3, 3, 2, 2, 5];
    v.dedup();
    v.swap(0, 1);
    v.truncate(4);
    v.insert(0, 9);
    println!("{:?} {:?} {:?} {}", v, v.first(), v.get(10), v.contains(&2));
    let mut w = v.clone();
    w.sort();
    w.reverse();
    let total: i64 = w.iter().sum();
    println!("{:?} {}", w, total);
    let mut seen = HashSet::new();
    let mut order = BTreeSet::new();
    for x in [4, 1, 4, 2, 1] {
        seen.insert(x);
        order.insert(x);
    }
    println!("{} {} {}", seen.len(), seen.contains(&2), order.len());
    let mut m: HashMap<String, i64> = HashMap::new();
    m.insert("a".to_string(), 1);
    m.insert("b".to_string(), 2);
    m.remove("a");
    println!("{} {:?} {:?}", m.contains_key("b"), m.get("b"), m.get("a"));
    let n: i64 = -7;
    println!("{} {} {} {}", n.rem_euclid(3), n.div_euclid(3), n.signum(), 2i64.pow(10));
    let c = '7';
    println!("{} {} {:?}", c.is_numeric(), c.is_alphabetic(), c.to_digit(10));
    // libm, through Tuck's std.math: round is a half away from zero
    let x: f64 = -2.5;
    println!("{} {} {} {} {}", x.round(), x.trunc(), 0.0f64.exp(), 3.0f64.hypot(4.0), 0.0f64.atan2(1.0));
}
