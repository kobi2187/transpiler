SCALE = 3


class Rect:
    def __init__(self, w: int, h: int):
        self.w = w
        self.h = h

    def area(self) -> int:
        return self.w * self.h


def scaled(r: Rect) -> Rect:
    return Rect(r.w * SCALE, r.h * SCALE)
