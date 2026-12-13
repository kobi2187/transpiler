package geo;

public class Named {
    protected String name;

    public Named(String name) { this.name = name; }

    public String tag() { return "<" + name + ">"; }
}
