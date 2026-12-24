"""One alerting rule."""


enum Severity(Equatable, ImplicitlyCopyable):
    case warning
    case critical


@fieldwise_init
struct Rule(Copyable):
    var name: String
    var expr: String
    var wait: String
    """How long the condition has to hold."""
    var severity: Severity
    var summary: String
