use std::collections::HashMap;

struct Stack {
    items: Vec<i64>,
}

impl Stack {
    fn new() -> Self {
        Stack { items: Vec::new() }
    }
    fn push(&mut self, v: i64) {
        self.items.push(v);
    }
    fn pop(&mut self) -> i64 {
        let n = self.items.len();
        let v = self.items[n - 1];
        self.items.truncate(n - 1);
        v
    }
    fn size(&self) -> usize {
        self.items.len()
    }
}

fn word_freq(text: &str) -> HashMap<String, i32> {
    let mut m: HashMap<String, i32> = HashMap::new();
    for w in text.split_whitespace() {
        *m.entry(w.to_lowercase()).or_insert(0) += 1;
    }
    m
}

fn caesar(s: &str, k: u8) -> String {
    let mut out = String::new();
    for b in s.bytes() {
        if b >= 97 && b <= 122 {
            out.push_str(&((((b - 97 + k) % 26) + 97) as char).to_string());
        } else {
            out.push_str(&(b as char).to_string());
        }
    }
    out
}

fn mean(xs: &Vec<f64>) -> f64 {
    let mut total = 0.0;
    for x in xs.iter() {
        total += *x;
    }
    total / xs.len() as f64
}

fn take_last(v: &mut Vec<i64>) -> i64 {
    v.pop().unwrap()
}

fn main() {
    let mut st = Stack::new();
    for i in 1..=5 {
        st.push(i * i);
    }
    let top = st.pop();
    println!("top={} size={}", top, st.size());

    let freq = word_freq("The cat the DOG the end");
    let mut keys: Vec<String> = freq.keys().cloned().collect();
    keys.sort();
    for k in keys.iter() {
        println!("{}: {}", k, freq[k]);
    }
    println!("has cat: {}, has cow: {}", freq.contains_key("cat"), freq.contains_key("cow"));

    let s = String::from("  Hello, World  ");
    let t = s.trim();
    println!("[{}] upper={} lower={} len={}", t, t.to_uppercase(), t.to_lowercase(), t.len());
    println!("starts={} ends={} contains={}", t.starts_with("Hello"), t.ends_with("!"), t.contains("World"));
    println!("{}", t.replace("World", "Tuck"));
    let parts: Vec<&str> = "a,b,,c".split(",").collect();
    println!("{} parts, joined={}", parts.len(), parts.join("+"));
    println!("{}", "ab".repeat(3));
    println!("{}", caesar("hello, world", 3));

    let mut v = vec![5, 3, 8, 1, 9, 2];
    v.sort();
    println!("{:?} min={} max={}", v, v[0], v[v.len() - 1]);
    v.reverse();
    v.insert(0, 42);
    v.remove(1);
    println!("{:?} contains 8: {}", v, v.contains(&8));
    let total: i64 = v.iter().sum();
    println!("sum={}", total);

    let xs = vec![1.5, 2.5, 4.0];
    println!("mean={:.3} sqrt2={:.6} pow={}", mean(&xs), (2.0f64).sqrt(), 2i64.pow(10));
    println!("abs={} max={} min={}", (-7i64).abs(), std::cmp::max(3, 9), std::cmp::min(3, 9));
    let zeros = vec![0; 4];
    println!("{:?} {}", zeros, zeros.len());

    let mut w = vec![10, 20, 30, 40];
    let a = w.remove(1);
    w.pop();
    let b = take_last(&mut w);
    println!("removed={} last={} left={:?}", a, b, w);
}
