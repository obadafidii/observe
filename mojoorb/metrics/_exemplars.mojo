"""Checks and stamps exemplars."""

from ._names import is_valid_label_name
from .._sys import unix_time
from .errors import MetricError
from .family import Exemplar, Label

comptime _max_codepoints = 128
"""The most characters that OpenMetrics allows in an exemplar's labels."""


def make_exemplar(
    labels: List[Label], value: Float64
) raises MetricError -> Exemplar:
    """Creates an exemplar recorded now.

    Raises:
        If a label name is invalid or repeated, or the labels are too long.
    """
    var length = 0
    for i in range(len(labels)):
        ref name = labels[i].name
        if not is_valid_label_name(name):
            raise MetricError(
                .invalid_exemplar, String(t"invalid label name '{name}'")
            )
        for j in range(i):
            if labels[j].name == name:
                raise MetricError(
                    .invalid_exemplar, String(t"repeated label '{name}'")
                )
        length += name.count_codepoints() + labels[i].value.count_codepoints()
    if length > _max_codepoints:
        raise MetricError(
            .invalid_exemplar,
            String(
                t"labels have {length} characters, above the"
                t" {_max_codepoints} allowed"
            ),
        )
    return Exemplar(labels.copy(), value, unix_time())
