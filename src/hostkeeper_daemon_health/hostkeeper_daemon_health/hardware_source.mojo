# =============================================================================
# hardware_source.mojo -- one reader of the host's hardware, and what one read of it came to.
# =============================================================================
#
# The port of `SourceRead` and `HardwareSource` of crates/hostkeeper-daemon/src/hardware_sources.rs (docs/design/
# host-health-alerts.md sections 3.1, 4.1, 4.2 and 4.5), and of the constants of src/host_health.rs that the sources read
# by: the host's boot time (`PROC_STAT`) and what a source's first read keeps as history (`HISTORY_SECS`,
# `HISTORY_PREFIX`). The workers that run a source (`poll`, `run`, `start`) are in `hardware_sources`.
#
# A source is given the high-water mark it kept last (its own words; none before its first read on this host) and the
# second it reads at, and answers a `SourceRead`: whether it could read (`ok`, `unsupported`, `unreadable` with a reason),
# its records, and its new mark. A source that cannot read at all keeps its mark.
#
# Deviations from the Rust:
#   * The trait is a generic bound; `hardware_sources` runs a closed set of source types, not boxes.
#   * `SourceRead` is not `Equatable`: the generated `HardwareEvent` has no equality. Tests compare its fields.
# =============================================================================

from hostkeeper_proto.host_health import HardwareEvent, SourceStatus

comptime HISTORY_SECS: UInt64 = 7 * 24 * 60 * 60
"""How old a record of a source's first read must be to be history: seven days."""

comptime HISTORY_PREFIX = "history: "
"""The start of a history record's message."""

comptime MACHINE_ID = "etc/machine-id"
"""Linux's machine id, under the host's root."""

comptime PROC_STAT = "proc/stat"
"""Linux's boot time (`btime`), under the host's root."""


struct SourceRead(Copyable, Movable):
    """What one read of a source came to."""

    var status: SourceStatus
    """Whether it could read."""
    var reason: String
    """Why it is unsupported or unreadable, in plain words; empty when it read."""
    var mark: Optional[String]
    """Its new high-water mark; none keeps the mark it had."""
    var events: List[HardwareEvent]
    """The records it made."""

    def __init__(out self, status: SourceStatus, var reason: String, var mark: Optional[String], var events: List[HardwareEvent]):
        self.status = status
        self.reason = reason^
        self.mark = mark^
        self.events = events^

    @staticmethod
    def ok(var mark: String, var events: List[HardwareEvent]) -> Self:
        """A read that worked, with its new `mark` and its `events`."""
        return Self(SourceStatus(SourceStatus.SOURCE_STATUS_OK), String(), Optional[String](mark^), events^)

    @staticmethod
    def unsupported(var reason: String) -> Self:
        """The host does not have the source (`reason`): no records, and the mark kept."""
        return Self(SourceStatus(SourceStatus.SOURCE_STATUS_UNSUPPORTED), reason^, Optional[String](), List[HardwareEvent]())

    @staticmethod
    def unreadable(var reason: String) -> Self:
        """The host has the source and reading it failed (`reason`): no records, and the mark kept."""
        return Self(SourceStatus(SourceStatus.SOURCE_STATUS_UNREADABLE), reason^, Optional[String](), List[HardwareEvent]())


trait HardwareSource(Movable, Deinitable):
    """One reader of the host's hardware."""

    def name(self) -> String:
        """Its token, as its records' `source` and its `SourceState` name it."""
        ...

    def every_secs(self) -> UInt64:
        """The seconds between two reads."""
        ...

    def read(mut self, mark: Optional[String], now_unix: UInt64) -> SourceRead:
        """Reads the source at `now_unix`, after the read that kept `mark` (none before its first read on this host). It never
        fails: what goes wrong is its status and reason."""
        ...
