"""Pushes metrics to a Pushgateway."""

from std.base64 import b64encode

from .._http import HttpEndpoint, HttpResponse
from ._names import is_valid_label_name
from .errors import PushError
from .family import Label
from .format import Format
from .registry import Registry, RegistryChoice


struct Pusher(Copyable):
    """Pushes a registry to a Pushgateway, for batch jobs that end before
    Prometheus could scrape them.

    ```mojo
    var registry = Registry()
    var done = Gauge("backup_last_success_time_seconds", "...", registry=registry)
    done.set_to_current_time()
    Pusher("http://localhost:9091", job="backup", registry=registry).push()
    ```

    A service that keeps running should use `MetricsServer`.
    """

    var _endpoint: HttpEndpoint
    var _grouping: List[Label]
    var _headers: List[String]
    """The names of the added headers."""
    var _registry: Registry

    def __init__(
        out self,
        url: String,
        *,
        job: String,
        registry: RegistryChoice = .default,
    ) raises PushError:
        """Creates a pusher. It doesn't connect until you push.

        Args:
            url: The address of the Pushgateway, such as
                `http://localhost:9091` or `https://push.example.com`.
            job: The value of the `job` label.
            registry: What to push.

        Raises:
            If the URL isn't valid or `job` is empty.
        """
        if job.byte_length() == 0:
            raise PushError(.invalid_grouping, "the job needs a name")
        try:
            self._endpoint = HttpEndpoint(url)
        except error:
            raise PushError(.invalid_url, error.detail)
        self._grouping = [Label("job", job)]
        self._headers = []
        self._registry = registry.resolve()

    def group_by(mut self, name: String, value: String) raises PushError:
        """Adds a label to the group that this pushes to, such as `instance`.

        Args:
            name: The label's name.
            value: The label's value.

        Raises:
            If the label name is invalid or already used.
        """
        if not is_valid_label_name(name):
            raise PushError(
                .invalid_grouping, String(t"invalid label name '{name}'")
            )
        for label in self._grouping:
            if label.name == name:
                raise PushError(
                    .invalid_grouping, String(t"'{name}' is already used")
                )
        self._grouping.append(Label(name, value))

    def set_header(mut self, name: String, value: String) raises PushError:
        """Sends a header with each request, such as `Authorization`.

        Use `https` for secrets: with `http`, anyone on the way can read them.

        Args:
            name: The header's name.
            value: The header's value.

        Raises:
            If the name or value isn't valid, or the header is already set.
        """
        for header in self._headers:
            if header.lower() == name.lower():
                raise PushError(
                    .invalid_header,
                    String(t"the header '{name}' is already set"),
                )
        try:
            self._endpoint.add_header(name, value)
        except error:
            raise PushError(.invalid_header, error.detail)
        self._headers.append(name)

    def basic_auth(
        mut self, username: String, password: String
    ) raises PushError:
        """Sends a user name and password with each request.

        Use `https` for them: with `http`, anyone on the way can read them.

        Args:
            username: The user name.
            password: The password.

        Raises:
            If the header `Authorization` is already set.
        """
        self.set_header(
            "Authorization",
            "Basic " + b64encode(String(username, ":", password)),
        )

    def push(self) raises PushError:
        """Replaces every metric in the group with the registry's.

        Raises:
            If a metric already has one of the group's labels, or the push
            fails.
        """
        self._send("PUT", self._body())

    def add(self) raises PushError:
        """Replaces the metrics in the group that have the same name as one of
        the registry's, and keeps the others.

        Raises:
            If a metric already has one of the group's labels, or the push
            fails.
        """
        self._send("POST", self._body())

    def delete(self) raises PushError:
        """Deletes every metric in the group.

        Raises:
            If the request fails.
        """
        self._send("DELETE", List[Byte]())

    def _body(self) raises PushError -> List[Byte]:
        var families = self._registry.gather()
        for family in families:
            for metric in family.metrics:
                for label in metric.labels:
                    for group in self._grouping:
                        if label.name == group.name:
                            raise PushError(
                                .invalid_grouping,
                                String(
                                    t"{family.name} already has the label"
                                    t" '{label.name}'"
                                ),
                            )
        return Format.protobuf.encode(families)

    def _path(self) -> String:
        var out = String("/metrics")
        for label in self._grouping:
            out.write("/", label.name)
            _write_path_value(out, label.value)
        return out^

    def _send(self, method: StaticString, body: List[Byte]) raises PushError:
        var response: HttpResponse
        try:
            response = self._endpoint.send(
                method,
                self._path(),
                body,
                content_type=Format.protobuf.content_type(),
            )
        except error:
            raise PushError(.connection, error.detail)
        if response.status != 200 and response.status != 202:
            raise PushError(
                kind=.rejected, detail=response.body, status=response.status
            )


def _write_path_value(mut out: String, value: String):
    """Writes the rest of a path segment after a label's name, and its value.

    A value that a path can't hold is sent as base64, which the Pushgateway
    reads when the name ends in `@base64`.
    """
    if value.byte_length() == 0:
        out.write("@base64/=")
        return
    if "/" in value or value == "." or value == "..":
        var encoded = b64encode(value).replace("+", "-").replace("/", "_")
        out.write("@base64/", encoded.rstrip("="))
        return
    out.write("/")
    comptime hex_digits = "0123456789ABCDEF"
    for c in value.as_bytes():
        var is_plain = (
            (c >= Byte(ord("a")) and c <= Byte(ord("z")))
            or (c >= Byte(ord("A")) and c <= Byte(ord("Z")))
            or (c >= Byte(ord("0")) and c <= Byte(ord("9")))
            or c == Byte(ord("-"))
            or c == Byte(ord("_"))
            or c == Byte(ord("."))
            or c == Byte(ord("~"))
        )
        if is_plain:
            out.write(chr(Int(c)))
        else:
            var high = Int(c >> 4)
            var low = Int(c & 15)
            out.write(
                "%",
                hex_digits[byte = high : high + 1],
                hex_digits[byte = low : low + 1],
            )
