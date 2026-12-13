# Python constructs the Tuck backend maps: comprehensions, enumerate,
# dict iteration, truthiness, divmod, str methods, sorted/set, min/max,
# classes with fields set in methods. expected/pyprobe.out is what Python
# prints.
import math
from typing import Dict, List


class Counter:
    def __init__(self, name: str) -> None:
        self.name = name
        self.counts = {}
        self.order = []

    def add(self, word: str) -> None:
        if word not in self.counts:
            self.order.append(word)
            self.counts[word] = 0
        self.counts[word] = self.counts[word] + 1

    def top(self) -> str:
        best = ""
        n = 0
        for w in self.order:
            if self.counts[w] > n:
                best = w
                n = self.counts[w]
        return best


def digits(n: int, base: int) -> List[int]:
    out = []
    while n:
        n, d = divmod(n, base)
        out.append(d)
    return out[::-1]


def squares(xs: List[int]) -> List[int]:
    return [x * x for x in xs if x % 2 == 1]


def index_of(words: List[str]) -> Dict[str, int]:
    return {w: i for i, w in enumerate(words)}


def describe(s: str) -> str:
    if not s:
        return "empty"
    if s.lower().startswith(("a", "e", "i", "o", "u")):
        return "vowel:" + s.upper()
    return s.replace("o", "0") + "!" * 2


def main() -> None:
    print(digits(255, 16))
    print(squares([1, 2, 3, 4, 5]))
    idx = index_of(["x", "y", "z"])
    for k, v in idx.items():
        print(k, v)
    print(describe(""), describe("apple"), describe("door"))
    letters = sorted(set("mississippi"))
    print("".join(letters), len(letters))
    print(max([3, 9, 2]), min([3, 9, 2]))
    total = sum([n * 2 for n in range(4)])
    print(total)
    c = Counter("words")
    for w in "the cat and the hat and the bat".split(" "):
        c.add(w)
    print(c.name, c.top(), c.counts["the"], c.counts.get("dog", -1))
    for i, ch in enumerate("abc"):
        print(i, ch)
    print("-".join(str(d) for d in digits(1234, 10)))
    print(int("42") + 1, "ab" * 3, "racecar"[::-1])
    # float `%` and `//` are floored; math.fmod truncates
    a, b = 7.5, -7.5
    print(a % 2.0, b % 2.0, a % -2.0, a // 2.0, b // 2.0, 1e300 // 3.0, math.fmod(b, 2.0))


if __name__ == "__main__":
    main()
