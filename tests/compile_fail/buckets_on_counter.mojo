from observe import CounterVec


def main() raises:
    # expect: no matching function in initialization
    _ = CounterVec["a"]("v", "Help.", buckets=[1.0])
