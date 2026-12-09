from shapes.geometry import Rect, SCALE
from shapes.report import describe, describe_scaled


def main() -> None:
    r = Rect(2, 5)
    print(describe(r))
    print(describe_scaled(r))
    print("scale", SCALE)


main()
