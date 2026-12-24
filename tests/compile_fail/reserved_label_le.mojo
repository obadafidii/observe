from mojoorb import HistogramVec


def main() raises:
    # expect: 'le' is reserved in histograms
    _ = HistogramVec["le"]("v", "Help.")
