from observe import CounterVec


def main() raises:
    # expect: label names must be unique
    _ = CounterVec["a", "a"]("v", "Help.")
