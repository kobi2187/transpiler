enum Direction {
    BOTTOM, TOP, LEFT, RIGHT;
    public Direction opposite() {
        if (this == BOTTOM) return TOP;
        else if (this == TOP) return BOTTOM;
        else if (this == LEFT) return RIGHT;
        else return LEFT;
    }
    static Direction first() { return BOTTOM; }
}
class Main {
    static int code(Direction d) {
        switch (d) { case TOP: return 1; case LEFT: return 2; default: return 0; }
    }
    public static void main(String[] args) {
        Direction d = Direction.LEFT;
        Direction o = d.opposite();
        System.out.println(o + " " + code(o.opposite()) + " " + Direction.RIGHT.equals(o) + " " + (Direction.first() == Direction.BOTTOM));
        System.out.println(Direction.values().length + " " + d.ordinal() + " " + d.name());
    }
}
