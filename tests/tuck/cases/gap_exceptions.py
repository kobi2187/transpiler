# GAPS.md, "Exceptions". A raise unwinds to the nearest matching except,
# through any number of calls; finally runs either way; the exception's type
# picks the handler. expected/gap_exceptions.out is CPython's output.


class ParseError(Exception):
    pass


def parse_digit(c: str) -> int:
    if c < "0" or c > "9":
        raise ParseError("not a digit: " + c)
    return ord(c) - ord("0")


def parse_number(s: str) -> int:
    n = 0
    for c in s:
        n = n * 10 + parse_digit(c)
    return n


def safe_parse(s: str) -> int:
    try:
        return parse_number(s)
    except ParseError as e:
        print("caught:", e)
        return -1
    finally:
        print("parsed", s)


def main() -> None:
    print(safe_parse("42"))
    print(safe_parse("4x2"))
    try:
        print(10 // int("0"))
    except ZeroDivisionError:
        print("division by zero caught")
    print("still running")


main()
