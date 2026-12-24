from mojoorb import CounterVec


def main() raises:
    # expect: label names must be unique
    _ = CounterVec["bad-name"]("v", "Help.")
