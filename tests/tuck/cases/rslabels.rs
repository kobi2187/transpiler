fn main() {
    let mut found = 0;
    'outer: for i in 1..10 {
        for j in 1..10 {
            if i * j == 42 { found = i * 100 + j; break 'outer; }
            if j > i { continue 'outer; }
        }
    }
    println!("{}", found);
    let mut n = 0;
    'scan: while n < 20 {
        n += 1;
        let mut k = 0;
        while k < 5 {
            k += 1;
            if (n + k) % 7 == 0 { continue 'scan; }
        }
        if n > 15 { break; }
    }
    println!("{}", n);
}
