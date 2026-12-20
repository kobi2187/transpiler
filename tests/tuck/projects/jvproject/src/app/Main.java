package app;

import geo.Rect;
import geo.Shape;
import geo.Util;
import geo.Named;

public class Main {
    public static void main(String[] args) {
        Shape s = new Rect(2, 3);
        System.out.println(s.label() + " " + Util.SCALE);
        Counter c = new Counter(5);
        System.out.println(c.pairWith(4).total());
        System.out.println(new Box("crate", 3).show());
    }
}
