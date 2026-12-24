"""The registry that collectors register with and scrapes read from."""

from std.experimental.sync import Mutex
from std.ffi import _Global
from std.memory import ArcPointer, OwnedPointer, Pointer
from std.os import abort

from ._names import is_valid_metric_name
from .errors import MetricError
from .family import MetricFamily
from .format import Format
from .process import ProcessCollector
from .text import encode_text


trait Collector(Copyable, Deinitable):
    """Something that produces metrics when scraped.

    `Counter`, `Gauge`, `Histogram`, `Summary` and their `Vec` forms all
    conform. Implement it yourself to export numbers that another system
    already tracks.

    A registry calls `collect()` from whichever thread handles the scrape, so
    it must be safe to call while other threads use the collector.
    """

    def describe(self) -> List[String]:
        """Returns every sample name this collector can produce, which the
        registry uses to reject duplicates.

        Returns:
            The names, without duplicates.
        """
        ...

    def collect(self) -> List[MetricFamily]:
        """Returns the current metrics.

        Returns:
            The metric families.
        """
        ...


comptime _Raw = Pointer[NoneType, MutUntrackedOrigin]


def _collect_impl[C: Collector](raw: _Raw) -> List[MetricFamily]:
    # SAFETY: `_AnyCollector` only calls this with the `C` it was made from.
    return raw.unsafe_bitcast[C]()[].collect()


def _drop_impl[C: Collector](raw: _Raw):
    # SAFETY: `raw` was leaked from an `OwnedPointer[C]`, and `_AnyCollector`
    # calls this once, when it's destroyed.
    _ = OwnedPointer[C](unsafe_from_opaque_pointer=raw)


struct _AnyCollector(Movable):
    """A collector whose type is erased behind a hand-written vtable, since
    Mojo has no trait objects yet."""

    var _raw: _Raw
    var _collect: def(_Raw) thin -> List[MetricFamily]
    var _drop: def(_Raw) thin -> None

    def __init__[C: Collector](out self, var collector: C):
        # SAFETY: `__deinit__` takes the allocation back.
        self._raw = (
            OwnedPointer(collector^)
            .unsafe_take_allocation()
            .unsafe_leak()
            .unsafe_bitcast[NoneType]()
        )
        self._collect = _collect_impl[C]
        self._drop = _drop_impl[C]

    def collect(self) -> List[MetricFamily]:
        """Returns the current metrics.

        Returns:
            One family, with a metric for each time series.
        """
        return self._collect(self._raw)

    def __deinit__(deinit self):
        self._drop(self._raw)


struct _Entry(Copyable):
    var names: List[String]
    var collector: ArcPointer[_AnyCollector]

    def __init__[C: Collector](out self, var names: List[String], var c: C):
        self.names = names^
        self.collector = ArcPointer(_AnyCollector(c^))


def _new_entries() -> Mutex[List[_Entry]]:
    return Mutex(List[_Entry]())


struct Registry(ImplicitlyCopyable):
    """A set of collectors that are scraped together.

    A `Registry` is a handle: copies refer to the same collectors, and all of
    them are safe to use from any thread.
    """

    var _entries: ArcPointer[Mutex[List[_Entry]]]

    def __init__(out self):
        """Creates an empty registry."""
        self._entries = ArcPointer(init_with=_new_entries)

    def register(self, collector: Some[Collector]) raises MetricError:
        """Adds a collector.

        Args:
            collector: The collector. The registry keeps its own copy, which
                for the built-in metrics is another handle to the same data.

        Raises:
            If a name is invalid, or already registered.
        """
        var names = collector.describe()
        for name in names:
            if not is_valid_metric_name(name):
                raise MetricError(.invalid_name, name)
        var entry = _Entry(names.copy(), collector.copy())
        var locked = self._entries[].lock()
        for existing in locked[]:
            for name in names:
                if name in existing.names:
                    raise MetricError(.already_registered, name)
        locked[].append(entry^)

    def unregister(self, name: StringSpan) -> Bool:
        """Removes the collector that produces `name`.

        Args:
            name: Any name the collector describes.

        Returns:
            Whether a collector was removed.
        """
        var key = String(name)
        var removed: Optional[_Entry] = None
        var locked = self._entries[].lock()
        for i in range(len(locked[])):
            if key in locked[][i].names:
                removed = locked[].pop(i)
                break
        # Unlock before the collector is destroyed: its destructor is user
        # code, which may use this registry.
        _ = locked^
        return Bool(removed)

    def names(self) -> List[String]:
        """Returns every sample name that the collectors describe.

        Unlike `gather()`, this includes metrics that can't be read right now,
        such as `process_*` ones that this system doesn't have.

        Returns:
            The names, in no particular order.
        """
        var out = List[String]()
        var locked = self._entries[].lock()
        for entry in locked[]:
            for name in entry.names:
                out.append(name)
        return out^

    def gather(self) -> List[MetricFamily]:
        """Collects every metric, sorted by name.

        Returns:
            The metric families.
        """
        # Collect outside the lock, so that a slow collector doesn't block
        # registration, and one that uses this registry doesn't deadlock.
        var entries = self._entries[].lock()[].copy()
        var families = List[MetricFamily]()
        for entry in entries:
            families.extend(entry.collector[].collect())
        sort(
            families,
            lambda (a: MetricFamily, b: MetricFamily) -> Bool: a.name < b.name,
        )
        return families^

    def expose(self) -> String:
        """Collects every metric and encodes it in the text format.

        Returns:
            The body of a `/metrics` response.
        """
        return encode_text(self.gather())

    def encode(self, format: Format) -> List[Byte]:
        """Collects every metric and encodes it in any format.

        To serve metrics from your own HTTP server, pass the request's
        `Accept` header to `Format.negotiate()`.

        Args:
            format: The format.

        Returns:
            The body of a `/metrics` response.
        """
        return format.encode(self.gather())


def _new_default_registry() -> Registry:
    var registry = Registry()
    try:
        registry.register(ProcessCollector())
    except:
        abort("mojoorb: cannot register the process collector")
    return registry


comptime _DefaultRegistry = _Global[
    "mojoorb_default_registry", _new_default_registry
]


def default_registry() -> Registry:
    """Returns the process-wide registry that metrics join by default.

    It starts with a `ProcessCollector`. To leave that out, call
    `default_registry().unregister("process_cpu_seconds_total")`.

    Returns:
        A handle to the registry.
    """
    try:
        return _DefaultRegistry.get_or_create_ptr()[]
    except:
        abort("mojoorb: cannot create the default registry")


struct RegistryChoice(Copyable):
    """The `registry` argument of a metric: the default registry, a given
    one, or none.

    A `Registry` and `None` both convert to it. It exists because Mojo
    evaluates default arguments at compile time, when there is no registry.
    """

    var _registry: Optional[Registry]
    var _is_default: Bool

    comptime default = Self(_is_default=True)
    """The registry that `default_registry()` returns."""

    @doc_hidden
    def __init__(out self, *, _is_default: Bool):
        self._registry = None
        self._is_default = _is_default

    @implicit
    def __init__(out self, registry: Registry):
        """Chooses a registry.

        Args:
            registry: The registry.
        """
        self._registry = registry
        self._is_default = False

    @implicit
    def __init__(out self, none: NoneType._mlir_type):
        """Chooses not to register.

        Args:
            none: `None`.
        """
        self = Self(_is_default=False)

    def register(self, collector: Some[Collector]) raises MetricError:
        """Registers a collector with the choice, if it isn't `None`.

        Args:
            collector: The collector.

        Raises:
            If a name is invalid, or already registered.
        """
        if self._is_default:
            default_registry().register(collector)
        elif case .some(registry) = self._registry:
            registry.register(collector)

    def resolve(self) -> Registry:
        """Returns the chosen registry, or a new empty one for `None`.

        Returns:
            The registry.
        """
        if self._is_default:
            return default_registry()
        return self._registry.or_else(Registry())
