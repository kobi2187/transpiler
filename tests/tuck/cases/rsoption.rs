struct Node {
    val: i32,
    next: Option<i32>,
}

fn find(xs: &Vec<i32>, want: i32) -> Option<usize> {
    for i in 0..xs.len() {
        if xs[i] == want {
            return Some(i);
        }
    }
    None
}

fn half(n: i32) -> Option<i32> {
    if n % 2 == 0 { Some(n / 2) } else { None }
}

fn quarter(n: i32) -> Option<i32> {
    let h = half(n)?;
    let q = half(h)?;
    Some(q)
}

fn describe(o: Option<i32>) -> String {
    match o {
        Some(0) => String::from("zero"),
        Some(n) if n < 0 => format!("neg {}", n),
        Some(n) => format!("pos {}", n),
        None => String::from("none"),
    }
}

fn main() {
    let xs = vec![4, 8, 15, 16, 23, 42];
    match find(&xs, 15) {
        Some(i) => println!("found at {}", i),
        None => println!("missing"),
    }
    if let Some(i) = find(&xs, 99) {
        println!("odd {}", i);
    } else {
        println!("99 missing");
    }
    let a = find(&xs, 42);
    println!("is_some {} is_none {}", a.is_some(), a.is_none());
    println!("unwrap {}", a.unwrap());
    println!("unwrap_or {}", find(&xs, 7).unwrap_or(100));
    println!("quarter 12 {:?} quarter 6 {:?}", quarter(12), quarter(6));
    println!("{} {} {} {}", describe(Some(0)), describe(Some(-3)), describe(Some(5)), describe(None));
    let mut stack = vec![1, 2, 3, 4];
    let mut total = 0;
    while let Some(top) = stack.pop() {
        total += top;
    }
    println!("total {}", total);
    let n = Node { val: 1, next: None };
    let m = Node { val: 2, next: Some(n.val) };
    match m.next {
        Some(v) => println!("m.next {} n.next {}", v, n.next.is_none()),
        None => println!("no next"),
    }
    let mut opt: Option<i32> = None;
    if opt.is_none() {
        opt = Some(7);
    }
    let mut c = 0;
    if let Some(v) = opt {
        c = v * 2;
    }
    println!("c {} {:?} {:?}", c, opt, half(3));
}
