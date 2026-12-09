# GAPS.md, "Generators". `yield` suspends a function and resumes it on the
# next value asked for: an infinite sequence taken lazily.
# expected/gap_generators.out is CPython's output.


def naturals():
    n = 0
    while True:
        yield n
        n += 1


def evens(limit: int):
    for n in naturals():
        if n >= limit:
            return
        if n % 2 == 0:
            yield n


def main() -> None:
    total = 0
    for e in evens(10):
        total += e
    print(total)                 # 20
    print(list(evens(7)))        # [0, 2, 4, 6]


main()
