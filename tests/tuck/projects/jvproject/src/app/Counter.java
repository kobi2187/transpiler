package app;

public class Counter {
    private int n;

    public Counter(int n) { this.n = n; }

    public int value() { return n; }

    public Pair pairWith(int left) { return new Pair(left, this); }
}
