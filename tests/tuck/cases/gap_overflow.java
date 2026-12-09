// GAPS.md, "Integer overflow". Java's int is 32 bits and wraps; a string
// hash relies on it (h = 31*h + c). Tuck's int is 64 bits and unchecked,
// its i32 traps unless the type says [wrapping]. expected/gap_overflow.out
// is Java's output.

class Overflow {
    static int hash(String s) {
        int h = 0;
        for (int i = 0; i < s.length(); i++) {
            h = 31 * h + s.charAt(i);
        }
        return h;
    }

    public static void main(String[] args) {
        int big = Integer.MAX_VALUE;
        System.out.println(big + 1);                         // -2147483648
        System.out.println(hash("hello world, overflow"));  // wraps
        System.out.println("hello world, overflow".hashCode());
        long l = Long.MAX_VALUE;
        System.out.println(l + 1);                           // -9223372036854775808
    }
}
