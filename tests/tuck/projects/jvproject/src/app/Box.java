package app;

import geo.Named;

public class Box extends Named {
    private final int size;

    public Box(String name, int size) {
        super(name);
        this.size = size;
    }

    public String show() { return tag() + " size " + size; }
}
