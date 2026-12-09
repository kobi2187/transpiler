package app;

public class Pair {
    public final int left;
    public final Counter counter;

    public Pair(int left, Counter counter) {
        this.left = left;
        this.counter = counter;
    }

    public int total() { return left + counter.value(); }
}
