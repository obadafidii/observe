from observe import CounterVec


def main() raises:
    # expect: wrong number of label values
    var v = CounterVec["a", "b"]("v", "Help.")
    v.labels("x").inc()
