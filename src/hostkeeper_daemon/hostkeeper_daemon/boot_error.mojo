# =============================================================================
# boot_error.mojo -- why the start pass could not list the step records.
# =============================================================================
#
# The port of `BootError` of crates/hostkeeper-daemon/src/boot.rs (line 273). A leaf over `IoError` alone, so that `start_error`
# (which wraps it) stays a leaf, and `boot_types` (which returns it from the start pass) imports it from here.
# =============================================================================

from hostkeeper_steps._sys import IoError


struct BootError(Copyable, Equatable, Movable, Writable):
    """The start pass could not list the step records under a directory."""

    var dir: String
    """The directory of the step records."""
    var source: IoError
    """Why it could not be listed."""

    def __init__(out self, dir: String, source: IoError):
        self.dir = dir.copy()
        self.source = source.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.dir == other.dir and self.source == other.source

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """`cannot list the step records under {dir}: {source}`."""
        writer.write("cannot list the step records under ", self.dir, ": ", self.source)
