# GAPS.md, "Dynamic typing". One function over values of several types,
# chosen at run time; a list holding several types. Python checks nothing
# ahead of time. expected/gap_dynamic.out is CPython's output.


def twice(x):
    return x * 2


def describe(v):
    if isinstance(v, int):
        return "int " + str(v)
    if isinstance(v, str):
        return "str " + v
    return "list of " + str(len(v))


def main() -> None:
    print(twice(21))          # 42
    print(twice("ab"))        # abab
    print(twice([1]))         # [1, 1]
    for v in [7, "x", [1, 2, 3]]:
        print(describe(v))


main()
