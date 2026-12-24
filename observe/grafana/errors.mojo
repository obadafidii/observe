"""The errors that the generators raise."""


enum AlertErrorKind(Equatable, ImplicitlyCopyable):
    """Why an alert can't be created."""

    case unknown_metric
    """No metric in the registry has this name."""
    case wrong_type
    """The metric's type doesn't suit this alert."""
    case invalid_threshold
    """A threshold can't be used."""


@fieldwise_init
struct AlertError(Copyable, Equatable, Writable):
    """An alert can't be created."""

    var kind: AlertErrorKind
    """Why it can't be created."""
    var detail: String
    """The metric or value at fault."""

    def write_to(self, mut writer: Some[Writer]):
        """Writes the error message.

        Args:
            writer: The object to write to.
        """
        match self.kind:
            case .unknown_metric:
                writer.write(t"no such metric in the registry: {self.detail}")
            case .wrong_type:
                writer.write(t"wrong type of metric: {self.detail}")
            case .invalid_threshold:
                writer.write(t"invalid threshold: {self.detail}")


enum FileErrorKind(Equatable, ImplicitlyCopyable):
    """Why a generated file can't be saved, or isn't current."""

    case would_overwrite
    """The file has other content, which saving would replace."""
    case missing
    """The file to check doesn't exist."""
    case out_of_date
    """The file to check isn't what the code generates now."""
    case io
    """The file can't be read or written."""


@fieldwise_init
struct FileError(Copyable, Equatable, Writable):
    """A generated file can't be saved, or isn't current."""

    var kind: FileErrorKind
    """What went wrong."""
    var path: String
    """The file."""
    var detail: String
    """Where the file differs, or the system's error message."""

    def write_to(self, mut writer: Some[Writer]):
        """Writes the error message.

        Args:
            writer: The object to write to.
        """
        match self.kind:
            case .would_overwrite:
                writer.write(
                    t"{self.path} has other content ({self.detail}): pass"
                    t" overwrite=True to replace it"
                )
            case .missing:
                writer.write(t"{self.path} doesn't exist: generate it first")
            case .out_of_date:
                writer.write(
                    t"{self.path} is out of date ({self.detail}): generate it"
                    t" again"
                )
            case .io:
                writer.write(t"can't use {self.path}: {self.detail}")
