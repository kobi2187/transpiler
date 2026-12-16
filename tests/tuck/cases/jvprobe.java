import java.util.ArrayList;
import java.util.List;

class Probe {
    static class Counter {
        int n;
        Counter(int start) { this.n = start; }
        void inc(int by) { this.n += by; }
    }

    static int fib(int n) {
        int a = 0;
        int b = 1;
        for (int i = 0; i < n; i++) {
            int t = a + b;
            a = b;
            b = t;
        }
        return a;
    }

    static String classify(int x) {
        if (x < 0) {
            return "neg";
        } else if (x == 0) {
            return "zero";
        }
        return "pos";
    }

    public static void main(String[] args) {
        Counter c = new Counter(3);
        c.inc(4);
        System.out.println("counter " + c.n);
        List<Integer> xs = new ArrayList<>();
        xs.add(5); xs.add(3); xs.add(8);
        xs.add(1);
        int total = 0;
        for (int x : xs) {
            total += x;
        }
        System.out.println("fib " + fib(10) + " total " + total + " " + xs.size());
        System.out.println(classify(-2) + " " + classify(0) + " " + classify(7));
        double a = 7.5;
        double b = -7.5;
        b %= 2.0;
        System.out.println((a % 2.0) + " " + b + " " + (a % -2.0));
    }
}
