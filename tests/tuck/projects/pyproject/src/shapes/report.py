from shapes.geometry import Rect, scaled


def describe(r: Rect) -> str:
    return "rect " + str(r.w) + "x" + str(r.h) + " area " + str(r.area())


def describe_scaled(r: Rect) -> str:
    return describe(scaled(r))
