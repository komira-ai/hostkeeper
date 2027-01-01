# =============================================================================
# health.mojo -- the alerts a host's last health says by itself: a nearly full filesystem and a source of hardware facts the host is
# expected to have and cannot read.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_health.rs: `HealthAlert`, `used_percent`, `storage_failing` (`filesystem_full/<mount>`)
# and `host_not_monitored` (`not_monitored/<source>`), each answering none for a health that lists no filesystem, or no source, and so
# says nothing of it (the alerts it raised before stand).
#
# Differences from the Rust: `used_percent` does its 128-bit arithmetic in `UInt64`, by building 100 * used / size bit by bit, so the
# answer is the same for every size (the tests hold it at the largest). The sources the daemons report are those of health_bounds.mojo.
#
# Not here: the derivation that reads these is log_alerts.mojo's.
# =============================================================================

from hostkeeper_proto.host_health import FilesystemUse, HostHealth, SourceStatus
from hostkeeper_proto.operator import AlertKind, AlertSeverity

from hostkeeper_coordinator_alerts.health_bounds import expected_linux_sources, expected_mac_sources

comptime FULL_WARNING_PERCENT: UInt64 = 90
"""A filesystem this full (percent of its size used) is a warning."""

comptime FULL_CRITICAL_PERCENT: UInt64 = 97
"""A filesystem this full is critical."""

comptime FILESYSTEM_FULL: StaticString = "filesystem_full"
"""The first word of the finding of a full filesystem, `filesystem_full/<mount>`."""

comptime NOT_MONITORED: StaticString = "not_monitored"
"""The first word of the finding of a source not read, `not_monitored/<source>`."""


struct HealthAlert(Copyable, Equatable, Movable, Writable):
    """One alert a health says by itself."""

    var kind: AlertKind
    """Its kind."""
    var severity: AlertSeverity
    """Its severity."""
    var finding: String
    """What within its kind it is about."""
    var message: String
    """What it says."""
    var cordons: Bool
    """Whether it cordons the host for repair: none of these does."""

    def __init__(
        out self, kind: AlertKind, severity: AlertSeverity, var finding: String, var message: String, cordons: Bool
    ):
        self.kind = kind
        self.severity = severity
        self.finding = finding^
        self.message = message^
        self.cordons = cordons

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind.number() == other.kind.number()
            and self.severity.number() == other.severity.number()
            and self.finding == other.finding
            and self.message == other.message
            and self.cordons == other.cordons
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the alert's kind, severity, finding and message."""
        writer.write(
            "HealthAlert(", self.kind.number(), ", ", self.severity.number(), ", ", self.finding, ", ", self.message, ")"
        )


def used_percent(filesystem: FilesystemUse) -> Optional[UInt64]:
    """The percent of `filesystem` that is used, cut down; none for a filesystem of no size. The available bytes are cut to the
    size (a filesystem that says it has more than its size is not full)."""
    var size = filesystem.size_bytes
    if size == 0:
        return Optional[UInt64]()
    var available = filesystem.available_bytes
    if available > size:
        available = size
    var used = size - available
    # 100 * used / size, cut down, without passing UInt64 (the Rust does it in 128 bits): the product is built bit by bit of 100
    # (1100100), keeping the quotient and the remainder of the partial product by the size.
    var quotient: UInt64 = 0
    var rest: UInt64 = 0
    for bit in [1, 1, 0, 0, 1, 0, 0]:
        quotient *= 2
        if rest >= size - rest:
            rest = rest - (size - rest)
            quotient += 1
        else:
            rest += rest
        if bit == 1:
            if rest >= size - used:
                rest = rest - (size - used)
                quotient += 1
            else:
                rest += used
    return Optional[UInt64](quotient)


def storage_failing(health: HostHealth) -> Optional[List[HealthAlert]]:
    """The `storage_failing` alerts of `health`: one for each filesystem at least 90% used (critical at 97%), in the order the health
    lists them. None when the health lists no filesystem: it says nothing of fullness."""
    if len(health.filesystems) == 0:
        return Optional[List[HealthAlert]]()
    var out = List[HealthAlert]()
    for i in range(len(health.filesystems)):
        ref filesystem = health.filesystems[i]
        var found = used_percent(filesystem)
        if not found:
            continue
        var percent = found.value()
        var severity: AlertSeverity
        if percent >= FULL_CRITICAL_PERCENT:
            severity = AlertSeverity(AlertSeverity.ALERT_SEVERITY_CRITICAL)
        elif percent >= FULL_WARNING_PERCENT:
            severity = AlertSeverity(AlertSeverity.ALERT_SEVERITY_WARNING)
        else:
            continue
        out.append(
            HealthAlert(
                AlertKind(AlertKind.ALERT_KIND_STORAGE_FAILING),
                severity,
                String(FILESYSTEM_FULL) + "/" + filesystem.mount,
                "filesystem "
                + filesystem.mount
                + " is "
                + String(percent)
                + "% full: "
                + String(filesystem.available_bytes)
                + " of "
                + String(filesystem.size_bytes)
                + " bytes available",
                False,
            )
        )
    return Optional[List[HealthAlert]](out^)


def _is_expected(source: String) -> Bool:
    var linux = expected_linux_sources()
    for i in range(len(linux)):
        if linux[i] == source:
            return True
    var mac = expected_mac_sources()
    for i in range(len(mac)):
        if mac[i] == source:
            return True
    return False


def host_not_monitored(health: HostHealth) -> Optional[List[HealthAlert]]:
    """The `host_not_monitored` alerts of `health`: one for each source a host is expected to have (`sel`, `rasdaemon`, `smart`,
    `journal`; on a Mac `panic`, `diskutil`, `thermal`, `system_profiler`) that the host reports unsupported or unreadable, in the
    order the health lists them. None when the health lists no source: it says nothing of them."""
    if len(health.sources) == 0:
        return Optional[List[HealthAlert]]()
    var out = List[HealthAlert]()
    for i in range(len(health.sources)):
        ref state = health.sources[i]
        if not _is_expected(state.source):
            continue
        var status: String
        if state.status.number() == SourceStatus.SOURCE_STATUS_UNSUPPORTED:
            status = "unsupported"
        elif state.status.number() == SourceStatus.SOURCE_STATUS_UNREADABLE:
            status = "unreadable"
        else:
            continue
        var why = String()
        if state.reason != "":
            why = ": " + state.reason
        out.append(
            HealthAlert(
                AlertKind(AlertKind.ALERT_KIND_HOST_NOT_MONITORED),
                AlertSeverity(AlertSeverity.ALERT_SEVERITY_WARNING),
                String(NOT_MONITORED) + "/" + state.source,
                state.source + " is not monitored, " + status + why,
                False,
            )
        )
    return Optional[List[HealthAlert]](out^)
