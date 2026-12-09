#[derive(Clone, Copy, PartialEq)]
enum Dir {
    North,
    East,
    South,
    West,
}

enum Shape {
    Circle(f64),
    Rect { w: f64, h: f64 },
    Tri(f64, f64, f64),
    Empty,
}

enum Expr {
    Num(i64),
    Neg(Box<Expr>),
    Add(Box<Expr>, Box<Expr>),
    Mul(Box<Expr>, Box<Expr>),
}

struct Point {
    x: i64,
    y: i64,
}

fn area(s: &Shape) -> f64 {
    match s {
        Shape::Circle(r) => 3.0 * r * r,
        Shape::Rect { w, h } => w * h,
        Shape::Tri(a, b, c) => {
            let p = (a + b + c) / 2.0;
            p
        }
        Shape::Empty => 0.0,
    }
}

fn eval(e: &Expr) -> i64 {
    match e {
        Expr::Num(n) => *n,
        Expr::Neg(x) => -eval(x),
        Expr::Add(a, b) => eval(a) + eval(b),
        Expr::Mul(a, b) => eval(a) * eval(b),
    }
}

fn classify(n: i64) -> &'static str {
    match n {
        0 => "zero",
        1 | 2 | 3 => "small",
        4..=9 => "digit",
        x if x < 0 => "negative",
        _ => "big",
    }
}

fn describe(s: &Shape) -> String {
    match s {
        Shape::Circle(r) if *r > 10.0 => String::from("big circle"),
        Shape::Circle(_) => String::from("circle"),
        Shape::Rect { w, h } if w == h => format!("square {}", w),
        Shape::Rect { w, .. } => format!("rect of width {}", w),
        Shape::Tri(a, _, _) => format!("tri from {}", a),
        Shape::Empty => String::from("nothing"),
    }
}

fn turn(d: Dir) -> Dir {
    match d {
        Dir::North => Dir::East,
        Dir::East => Dir::South,
        Dir::South => Dir::West,
        Dir::West => Dir::North,
    }
}

fn quadrant(p: &Point) -> i64 {
    match (p.x >= 0, p.y >= 0) {
        (true, true) => 1,
        (false, true) => 2,
        (false, false) => 3,
        (true, false) => 4,
    }
}

fn simplify(e: Expr) -> Expr {
    match e {
        Expr::Add(a, b) => match (*a, *b) {
            (Expr::Num(0), y) => y,
            (x, Expr::Num(0)) => x,
            (x, y) => Expr::Add(Box::new(x), Box::new(y)),
        },
        Expr::Mul(a, b) => match (*a, *b) {
            (Expr::Num(1), y) => y,
            (x, y) => Expr::Mul(Box::new(x), Box::new(y)),
        },
        other => other,
    }
}

fn first_circle(shapes: &Vec<Shape>) -> f64 {
    for s in shapes.iter() {
        if let Shape::Circle(r) = s {
            return *r;
        }
    }
    -1.0
}

fn sum_rects(shapes: &Vec<Shape>) -> f64 {
    let mut total = 0.0;
    for s in shapes.iter() {
        let Shape::Rect { w, h } = s else { continue };
        total += w * h;
    }
    total
}

fn countdown(n: i64) -> i64 {
    let mut stack = vec![n];
    let mut steps = 0;
    while let Some(top) = stack.pop() {
        steps += 1;
        if top > 0 {
            stack.push(top - 1);
        }
    }
    steps
}

fn main() {
    let shapes = vec![
        Shape::Circle(2.0),
        Shape::Rect { w: 3.0, h: 4.0 },
        Shape::Rect { w: 5.0, h: 5.0 },
        Shape::Tri(3.0, 4.0, 5.0),
        Shape::Circle(11.0),
        Shape::Empty,
    ];
    for s in shapes.iter() {
        println!("{} {}", describe(s), area(s));
    }
    let e = Expr::Add(Box::new(Expr::Num(2)), Box::new(Expr::Mul(Box::new(Expr::Num(3)), Box::new(Expr::Neg(Box::new(Expr::Num(4)))))));
    println!("eval={}", eval(&e));
    let s = simplify(Expr::Add(Box::new(Expr::Num(0)), Box::new(Expr::Num(7))));
    println!("simplified={}", eval(&s));
    for n in [0, 2, 7, -5, 42].iter() {
        println!("{} is {}", n, classify(*n));
    }
    let mut d = Dir::North;
    let mut turns = 0;
    loop {
        d = turn(d);
        turns += 1;
        if d == Dir::North {
            break;
        }
    }
    println!("turns={}", turns);
    let p = Point { x: -3, y: 4 };
    let Point { x, y } = p;
    println!("q={} x={} y={}", quadrant(&Point { x, y }), x, y);
    println!("first circle {} rects {} countdown {}", first_circle(&shapes), sum_rects(&shapes), countdown(3));
}
