# =============================================================================
# testing_core.mojo -- what the tests of the health core share: the keeper over a scratch state directory, records, and files.
# =============================================================================
#
# The helpers of crates/hostkeeper-daemon/tests/host_health.rs (`Says`, `boot`, `start`, `on_file`, `event`, `ids`) and of
# tests/capacity.rs (`file`), and the stand-in of `check_health` (crates/hostkeeper-proto/src/health.rs, which comes with the
# heartbeat, step H18) the tests hold a health to. Production modules never import this one.
#
# Deviations from the Rust:
#   * The recording log is `hostkeeper_steps.fakes.Notes` behind `NotesLog`, a `Log` of `link_seam`.
#   * `within_bounds` is not `check_health`: it holds a `HostHealth` to the counts, the text bounds and the 4096 encoded bytes of
#     `health_bounds`, which is what `check_health` holds it to, and raises the first thing past a bound.
# =============================================================================

from proto_codec import encode_proto

from hostkeeper_proto.host_health import (
    HardwareComponent,
    HardwareEvent,
    HardwareEventState,
    HardwareSeverity,
    HostHealth,
)
from hostkeeper_steps._sys import mkdir_p, write_private
from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon_health.health_bounds import (
    MAX_BOOT_ID,
    MAX_CODE,
    MAX_DISK_NAME,
    MAX_DISKS,
    MAX_EVENT_ID,
    MAX_EVENTS,
    MAX_FILESYSTEMS,
    MAX_HEALTH_BYTES,
    MAX_LOCATOR,
    MAX_MEMORY_DEVICES,
    MAX_MESSAGE,
    MAX_MOUNT,
    MAX_NIC_NAME,
    MAX_NICS,
    MAX_RAW,
    MAX_SOURCE,
    MAX_SOURCE_REASON,
    MAX_SOURCES,
    MAX_SUBJECT,
)
from hostkeeper_daemon_health.host_health import BootFacts, HealthKeeper
from hostkeeper_daemon_health.health_state import HealthFile
from hostkeeper_daemon_health.health_state_io import Read, read
from hostkeeper_daemon_health.link_seam import Log
from hostkeeper_daemon_health.shutdown_probe import GoingDown, ShutdownProbe

comptime NOW: UInt64 = 1795662000
"""The second the tests read at."""

comptime INFO: Int = HardwareSeverity.HARDWARE_SEVERITY_INFO
comptime WARNING: Int = HardwareSeverity.HARDWARE_SEVERITY_WARNING
comptime CRITICAL: Int = HardwareSeverity.HARDWARE_SEVERITY_CRITICAL


struct NotesLog(Log, Copyable, Movable):
    """A `Log` that keeps its lines in `Notes`, which the test reads."""

    var notes: Notes

    def __init__(out self, notes: Notes):
        self.notes = notes.copy()

    def line(self, text: String):
        self.notes.add(text)


struct Says(ShutdownProbe, Copyable, Movable):
    """A probe that answers what the test says."""

    var found: GoingDown

    def __init__(out self, found: GoingDown):
        self.found = found.copy()

    def going_down(self) -> GoingDown:
        return self.found.copy()


comptime Keeper = HealthKeeper[NotesLog, Says]
"""The keeper the tests start: its log is `Notes`, its probe `Says`."""


def boot(id: String) -> BootFacts:
    """The boot `id` of the machine `m-1`, begun at 1795000000."""
    return BootFacts(Optional[String](id.copy()), 1795000000, "m-1")


def yes() -> GoingDown:
    """What a probe says when the system is going down."""
    return GoingDown.yes("the system is stopping")


def start(dir: String, var boot: BootFacts, probe: GoingDown, log: Notes) -> Keeper:
    """A daemon's start in `boot`, over the state directory `dir`, its probe answering `probe`, its lines going to `log`."""
    return Keeper(dir, boot^, Says(probe), NotesLog(log))


def on_file(dir: String) raises -> HealthFile:
    """The state file of `dir`, read as the keeper reads it; raises when there is none."""
    var state = read(dir, "")
    if state.kind != Read.READ:
        raise Error("no state file in " + dir)
    return state.file.copy()


def event(id: String, severity: Int, time_unix: UInt64, source: String) -> HardwareEvent:
    """A record `id` of `severity` read from `source` at `time_unix`, its message `record <id>`."""
    return HardwareEvent(
        id.copy(),
        time_unix,
        False,
        HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_UNSPECIFIED),
        String(),
        HardwareSeverity(severity),
        HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_EVENT),
        source.copy(),
        "memory_uncorrectable",
        "record " + id,
        String(),
        String(),
    )


def repeat(text: String, times: Int) -> String:
    """`text` written `times` times."""
    var out = String()
    for _ in range(times):
        out += text
    return out^


def padded(text: String, width: Int, fill: String) -> String:
    """`text` with `fill` written in front of it up to `width` bytes."""
    var out = String()
    for _ in range(width - text.byte_length()):
        out += fill
    return out + text


def full_event(n: UInt64) -> HardwareEvent:
    """A warning with every text at its bound, read at second `n`, its `event_id` the number padded with zeros to 64."""
    var made = event("", WARNING, n, "sel")
    made.event_id = padded(String(n), 64, "0")
    made.subject = repeat("s", 32)
    made.source = repeat("s", 16)
    made.code = repeat("c", 32)
    made.message = repeat("m", 120)
    made.raw = repeat("r", 256)
    made.about = repeat("a", 64)
    return made^


def ids(health: HostHealth) -> List[String]:
    """The `event_id` of each record of `health`."""
    var out = List[String]()
    for i in range(len(health.events)):
        out.append(health.events[i].event_id.copy())
    return out^


def joined(items: List[String]) -> String:
    """`items` joined by commas, for an assertion on a list."""
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += ","
        out += items[i]
    return out^


def _past(what: String, got: Int, max: Int) raises:
    if got > max:
        raise Error(what + " is " + String(got) + ", past its bound of " + String(max))


def within_bounds(health: HostHealth) raises:
    """Raises the first count or text of `health` past its bound, or its encoded size past `MAX_HEALTH_BYTES`: what
    `check_health` holds a heartbeat's health to."""
    _past("events", len(health.events), MAX_EVENTS)
    _past("sources", len(health.sources), MAX_SOURCES)
    _past("filesystems", len(health.filesystems), MAX_FILESYSTEMS)
    _past("boot_id", health.boot_id.byte_length(), MAX_BOOT_ID)
    for i in range(len(health.events)):
        ref e = health.events[i]
        _past("event_id", e.event_id.byte_length(), MAX_EVENT_ID)
        _past("subject", e.subject.byte_length(), MAX_SUBJECT)
        _past("source", e.source.byte_length(), MAX_SOURCE)
        _past("code", e.code.byte_length(), MAX_CODE)
        _past("message", e.message.byte_length(), MAX_MESSAGE)
        _past("raw", e.raw.byte_length(), MAX_RAW)
        _past("about", e.about.byte_length(), MAX_EVENT_ID)
    for i in range(len(health.sources)):
        _past("source state", health.sources[i].source.byte_length(), MAX_SOURCE)
        _past("source reason", health.sources[i].reason.byte_length(), MAX_SOURCE_REASON)
    for i in range(len(health.filesystems)):
        _past("mount", health.filesystems[i].mount.byte_length(), MAX_MOUNT)
    if health.baseline:
        ref b = health.baseline.value()
        _past("memory devices", len(b.memory_devices), MAX_MEMORY_DEVICES)
        _past("disks", len(b.disks), MAX_DISKS)
        _past("nics", len(b.nics), MAX_NICS)
        for i in range(len(b.memory_devices)):
            _past("locator", b.memory_devices[i].locator.byte_length(), MAX_LOCATOR)
        for i in range(len(b.disks)):
            _past("disk name", b.disks[i].name.byte_length(), MAX_DISK_NAME)
        for i in range(len(b.nics)):
            _past("nic name", b.nics[i].name.byte_length(), MAX_NIC_NAME)
    _past("encoded health", encoded_len(health), MAX_HEALTH_BYTES)


def encoded_len(health: HostHealth) raises -> Int:
    """The bytes `health` encodes to."""
    return len(encode_proto(health))


def parent_of(path: String) -> String:
    """The directory above `path`."""
    var cut = path.rfind("/").or_else(-1)
    if cut <= 0:
        return String("/")
    return String(path[byte=:cut])


def put_bytes(path: String, data: List[UInt8]) raises:
    """Writes the file `path` with `data`, making its directories."""
    mkdir_p(parent_of(path))
    write_private(path, Span(data))


def put_text(path: String, text: String) raises:
    """Writes the file `path` with `text`, making its directories."""
    mkdir_p(parent_of(path))
    write_private(path, text.as_bytes())
