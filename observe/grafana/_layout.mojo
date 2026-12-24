"""What surrounds the panels of a dashboard: its sections and menus."""

from ._panel import Panel


@fieldwise_init
struct Section(Copyable):
    """Panels under a heading."""

    var name: String
    var panels: List[Panel]


@fieldwise_init
struct Menu(Copyable):
    """A menu at the top of a dashboard, whose choice panels use in queries."""

    var name: String
    var label: String
    var query: String
    var selected: String
    """The choice at first, or empty for all."""


def job_menus(probe: String, job: String) -> List[Menu]:
    """Returns the menus for `$job` and `$instance`.

    Args:
        probe: A label matcher for a series that every instance has.
        job: The job to show at first, or empty for all.
    """
    return [
        Menu("job", "Job", String(t"label_values({{{probe}}}, job)"), job),
        Menu(
            "instance",
            "Instance",
            String(t'label_values({{{probe},job=~"$job"}}, instance)'),
            "",
        ),
    ]
