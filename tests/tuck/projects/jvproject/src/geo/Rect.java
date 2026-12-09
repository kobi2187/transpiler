package geo;

public class Rect implements Shape {
    private final double w, h;

    public Rect(double w, double h) {
        this.w = w;
        this.h = h;
    }

    public double area() { return w * h; }

    public String label() { return "rect " + Util.fmt(area()); }
}
