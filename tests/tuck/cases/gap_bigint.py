# GAPS.md, "Arbitrary-precision integers". A Python int never overflows.
# Tuck's int is 64 bits. expected/gap_bigint.out is CPython's output.


def factorial(n: int) -> int:
    r = 1
    for i in range(2, n + 1):
        r *= i
    return r


def main() -> None:
    print(2 ** 64)                 # 18446744073709551616
    print(factorial(25))           # 15511210043330985984000000
    print(factorial(25) // factorial(23))   # 600


main()
