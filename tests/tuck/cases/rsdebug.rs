#[derive(Debug, Clone)]
struct Point {
    x: i32,
    y: i32,
}

#[derive(Debug, Clone)]
struct Meters(f64);

#[derive(Debug, Clone)]
enum Shape {
    Circle { center: Point, radius: f64 },
    Poly(Vec<Point>),
    Label(String, char),
    Nothing,
}

#[derive(Debug)]
enum List {
    Cons(i64, Box<List>),
    Nil,
}

#[derive(Debug)]
struct Scene {
    name: String,
    shapes: Vec<Shape>,
    focus: Option<Point>,
    scale: Meters,
    tags: Vec<String>,
}

fn main() {
    let p = Point { x: 1, y: -2 };
    println!("{:?}", p);
    println!("{:?}", Meters(2.5));
    let shapes = vec![
        Shape::Circle { center: p.clone(), radius: 1.0 },
        Shape::Poly(vec![Point { x: 0, y: 0 }, Point { x: 3, y: 4 }]),
        Shape::Label(String::from("say \"hi\""), '\''),
        Shape::Nothing,
    ];
    for s in &shapes {
        println!("{:?}", s);
    }
    let l = List::Cons(1, Box::new(List::Cons(2, Box::new(List::Nil))));
    println!("{:?}", l);
    let scene = Scene {
        name: String::from("demo"),
        shapes: shapes.clone(),
        focus: Some(Point { x: 5, y: 6 }),
        scale: Meters(0.5),
        tags: vec![String::from("a"), String::from("b")],
    };
    println!("{:?}", scene);
    let none: Option<Point> = None;
    println!("{:?} {:?}", none, Some(Meters(3.0)));
}
