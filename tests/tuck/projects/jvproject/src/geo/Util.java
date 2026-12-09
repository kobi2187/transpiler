package geo;

public class Util {
    public static final int SCALE = 10;

    public static String fmt(double x) {
        return String.valueOf((int) (x * SCALE) / SCALE);
    }
}
