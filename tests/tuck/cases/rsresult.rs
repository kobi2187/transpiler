#[derive(Debug, Clone, PartialEq)]
enum ParseError {
    Empty,
    BadChar(char),
    TooBig { value: i64, limit: i64 },
}

type Res<T> = Result<T, ParseError>;

fn parse_digits(s: &str) -> Res<i64> {
    if s.is_empty() {
        return Err(ParseError::Empty);
    }
    let mut n: i64 = 0;
    for c in s.chars() {
        if c < '0' || c > '9' {
            return Err(ParseError::BadChar(c));
        }
        n = n * 10 + (c as i64 - '0' as i64);
    }
    if n > 1000 {
        return Err(ParseError::TooBig { value: n, limit: 1000 });
    }
    Ok(n)
}

fn sum_two(a: &str, b: &str) -> Res<i64> {
    let x = parse_digits(a)?;
    let y = parse_digits(b)?;
    Ok(x + y)
}

fn check(n: i64) -> Result<(), String> {
    if n % 2 == 1 {
        return Err(format!("{} is odd", n));
    }
    Ok(())
}

fn check_all(xs: &Vec<i64>) -> Result<i64, String> {
    let mut count = 0;
    for x in xs {
        check(*x)?;
        count += 1;
    }
    Ok(count)
}

enum Tree<T> {
    Leaf,
    Node(Box<Tree<T>>, T, Box<Tree<T>>),
}

fn insert(t: Tree<i64>, v: i64) -> Tree<i64> {
    match t {
        Tree::Leaf => Tree::Node(Box::new(Tree::Leaf), v, Box::new(Tree::Leaf)),
        Tree::Node(l, x, r) => {
            if v < x {
                Tree::Node(Box::new(insert(*l, v)), x, r)
            } else {
                Tree::Node(l, x, Box::new(insert(*r, v)))
            }
        }
    }
}

fn total(t: &Tree<i64>) -> i64 {
    match t {
        Tree::Leaf => 0,
        Tree::Node(l, x, r) => total(l) + x + total(r),
    }
}

fn describe(r: &Res<i64>) -> String {
    match r {
        Ok(v) => format!("ok {}", v),
        Err(ParseError::Empty) => String::from("empty"),
        Err(ParseError::BadChar(c)) => format!("bad char {}", c),
        Err(ParseError::TooBig { value, limit }) => format!("{} over {}", value, limit),
    }
}

fn main() {
    for s in ["42", "", "4x2", "5000"] {
        println!("{}", describe(&parse_digits(s)));
    }
    println!("{}", describe(&sum_two("12", "30")));
    println!("{}", describe(&sum_two("12", "3y")));
    let r = parse_digits("77");
    println!("is_ok {} is_err {}", r.is_ok(), r.is_err());
    println!("unwrap {}", r.clone().unwrap());
    println!("unwrap_or {}", parse_digits("z").unwrap_or(-1));
    println!("ok {:?} err {:?}", parse_digits("9").ok(), parse_digits("").is_err());
    match check_all(&vec![2, 4, 6]) {
        Ok(n) => println!("all even {}", n),
        Err(e) => println!("error {}", e),
    }
    match check_all(&vec![2, 3, 6]) {
        Ok(n) => println!("all even {}", n),
        Err(e) => println!("error {}", e),
    }
    if let Err(e) = check(5) {
        println!("check: {}", e);
    }
    let mut t: Tree<i64> = Tree::Leaf;
    for v in [5, 3, 8, 1, 4] {
        t = insert(t, v);
    }
    println!("tree total {}", total(&t));
    let e = parse_digits("12345").unwrap_err();
    println!("{}", e == ParseError::TooBig { value: 12345, limit: 1000 });
}
