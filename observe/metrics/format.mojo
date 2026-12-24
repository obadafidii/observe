"""Chooses an exposition format from an `Accept` header."""

from .family import MetricFamily
from .openmetrics import openmetrics_content_type, encode_openmetrics
from .protobuf import protobuf_content_type, encode_protobuf
from .text import text_content_type, encode_text


enum Format(Equatable, ImplicitlyCopyable):
    """An exposition format."""

    case text
    """The Prometheus text format 0.0.4, which everything can read."""
    case openmetrics
    """OpenMetrics 1.0, which adds exemplars."""
    case protobuf
    """The Prometheus protobuf format, which adds exemplars and native
    histograms."""

    def content_type(self) -> StaticString:
        """Returns the value of the `Content-Type` header.

        Returns:
            The media type, with its parameters.
        """
        match self:
            case .text:
                return text_content_type
            case .openmetrics:
                return openmetrics_content_type
            case .protobuf:
                return protobuf_content_type

    def encode(self, families: List[MetricFamily]) -> List[Byte]:
        """Encodes metric families in this format.

        Args:
            families: The families, such as from `Registry.gather()`.

        Returns:
            The body of a `/metrics` response.
        """
        match self:
            case .text:
                return List[Byte](encode_text(families).as_bytes())
            case .openmetrics:
                return List[Byte](encode_openmetrics(families).as_bytes())
            case .protobuf:
                return encode_protobuf(families)

    @staticmethod
    def negotiate(accept: StringSpan) -> Self:
        """Returns the format that an `Accept` header prefers, or the text
        format if it names none of them.

        Args:
            accept: The header's value.

        Returns:
            The format.
        """
        var best = Self.text
        var best_quality = Float64(0)
        for item in accept.split(","):
            var parts = item.split(";")
            var media_type = String(parts[0].strip()).lower()
            var quality = Float64(1)
            var version = String()
            var proto = String()
            var encoding = String()
            for i in range(1, len(parts)):
                var pair = parts[i].split("=", 1)
                if len(pair) != 2:
                    continue
                var key = String(pair[0].strip()).lower()
                var value = String(pair[1].strip().strip('"'))
                if key == "q":
                    try:
                        quality = atof(value)
                    except:
                        quality = 0
                elif key == "version":
                    version = value
                elif key == "proto":
                    proto = value
                elif key == "encoding":
                    encoding = value

            var format: Self
            if (
                media_type == "application/vnd.google.protobuf"
                and proto == "io.prometheus.client.MetricFamily"
                and encoding == "delimited"
            ):
                format = .protobuf
            elif media_type == "application/openmetrics-text" and (
                version in ("", "0.0.1", "1.0.0")
            ):
                format = .openmetrics
            elif media_type in ("text/plain", "text/*", "*/*") and (
                version in ("", "0.0.4")
            ):
                format = .text
            else:
                continue
            if quality > best_quality:
                best = format
                best_quality = quality
        return best
