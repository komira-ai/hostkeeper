# =============================================================================
# host_health.mojo -- the host's hardware health as the daemon keeps it: the keeper over the state file.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/host_health.rs (docs/design/host-health-alerts.md sections 4.1, 4.4 and 4.5):
# `HealthKeeper`, over the state file of `health_state`, which the heartbeat loop asks for the health of each heartbeat
# (`HostHealthSource`) and tells the records the coordinator wrote.
#
# At start (`HealthKeeper.__init__`, the Rust `open`) the daemon reads its state file and the boot (`BootFacts`: the boot id of
# the clock, the second the boot began, the machine id), and writes the file again with the marker `running`. In a boot the
# file was not last written in, the boot before ended cleanly when the file's marker is `clean`; in the same boot (the daemon
# restarted, or crashed) what the first start of the boot found is kept. With no file, a file moved aside or a boot id that
# cannot be read, the boot before is not known to have ended cleanly. So a kill of the daemon, a crash or a power loss leaves
# `running` behind, which the next boot reads as unclean.
#
# At SIGTERM (`HealthKeeper.stopping`) it writes `clean` only when its `ShutdownProbe` says the system is going down; a SIGTERM
# of a daemon restart leaves `running`.
#
# Records. A source of the host's hardware gives what it read with `HealthKeeper.record`: the records, held until the
# coordinator writes them, and its new high-water mark, both written to the state file before it returns, so they survive a
# restart of the daemon. The first read of a source on a host (no mark yet) is its history: a record of it older than
# `HISTORY_SECS` is kept as `info`, its message starting `HISTORY_PREFIX`, and raises nothing. Each heartbeat carries at most
# six held records, the most severe first, then the oldest; each is held with its texts cut to their bounds.
#
# Source states. Each read of a source (`HealthKeeper.read()`, from the workers of `hardware_sources`) also says whether the source
# could be read; the last word of each source is kept in memory, by its token, and every heartbeat lists them in `sources` (at
# most twelve, in the order of their tokens), so a source that reports nothing is never taken for one that found nothing wrong.
# When the records and the states together would encode to more than the bound of 4096 bytes, the heartbeat carries fewer
# records, the least severe and newest left for the next.
#
# Capacity (`set_capacity`, `reading_capacity`, `at_host`): a Mac's capacity is kept in memory and sent in every heartbeat's
# `baseline`; on Linux every heartbeat's health carries the host's capacity as `capacity.read()` reads it then, and the source
# state `smbios` among the other sources' states. In a kdump boot it carries none. When the records, the states and the capacity
# together would encode past the bound, the memory devices and the filesystems go first, then the latest records; the source
# states are kept. The devices go in every heartbeat that has room for them, not in a count of first ones.
#
# Filesystems (`reading_filesystems`): every heartbeat's health carries how full the host's local filesystems are then, as
# `filesystems.read()` reads them. They go with the memory devices when the health would pass its 4096 bytes: an empty list is no
# word on fullness.
#
# The boot before (`unclean_previous_boot`): in a boot whose first start found the file last written in another boot, with no
# clean-shutdown marker, that boot. It is kept in the file, so a later start of the daemon in the same boot still knows it. A
# boot whose first start found no file, a file moved aside or a file with no boot id, or a start whose boot id cannot be read,
# has no boot before to judge: the first start on a host never reads as an unexpected restart.
#
# A state file that cannot be written is logged and tried again at the next change; what the daemon holds in memory is still
# sent.
#
# Deviations from the Rust:
#   * `HealthKeeper[L, P]` is generic over its `Log` and its `ShutdownProbe` where Rust boxes both (a probe a test can build over
#     a fake runner is `shutdown_probe.Systemd`, so a generic parameter, not `PlatformProbe`, keeps every probe a test names).
#     A keeper is a handle: its copies share one state behind an `ArcPointer` and a `SpinMutex`, as H20's `Ctx` does, where
#     Rust shares an `Arc`. `open` is the constructor; `reading_capacity` and `reading_filesystems` take `var self`.
#   * The `runs` ring of a Mac is `HealthKeeper.runs`, over `mac_runs.record` and the `RunsRing` of `health_state`; the state file
#     is written when the ring changed, as in the Rust.
#   * `BootFacts.read()` on a Mac runs `sysctl -n kern.boottime` through the `CommandRunner` it is given (the Rust `Launchctl`
#     port): the boot time is the `sec` `parse_kern_boottime` reads when the program exited 0, and 0 otherwise. `at_host` takes the
#     runner (the Rust builds a `LaunchctlProcess` over `SYSCTL` inside it), so a test scripts the program.
#   * `at_host` takes the root the host's files are read under (the Rust passes `/`) and OpenRC's run directory (the Rust reads
#     `hostkeeper_openrc.manager.OPENRC_RUN_DIR`, a package this one does not import), so a test reads a scratch tree; the
#     keeper is not behind an `Arc` (it is a handle).
#   * `fit` measures a health with komira's `proto_codec` (the Rust `prost` `encoded_len`); an encoding that fails, which nothing
#     makes fail, counts as past the bound.
#   * A `Poison` of the Rust mutex has no Mojo equivalent: the lock is a spin lock held only over code that does not raise.
# =============================================================================

from std.memory import ArcPointer

from proto_codec import encode_proto
from sync import SpinMutex

from hostkeeper_observe.observe import RunUnitRestarts
from hostkeeper_observe.ports import CommandRunner
from hostkeeper_proto.host_health import (
    Baseline,
    FilesystemUse,
    HardwareEvent,
    HardwareSeverity,
    HostHealth,
    MemoryDevice,
    ServiceRestarts,
    SourceState,
)
from hostkeeper_steps._sys import join, read_text
from hostkeeper_steps._text import trim, utf8_lossy
from hostkeeper_steps.clock import StepClock

from hostkeeper_daemon_health.boot_time import TOOL_DEADLINE_MS, boottime_argv, parse_boot_time, parse_kern_boottime
from hostkeeper_daemon_health.capacity import Capacity, read as read_capacity
from hostkeeper_daemon_health.filesystems import read as read_filesystems
from hostkeeper_daemon_health.hardware_source import (
    HISTORY_PREFIX,
    HISTORY_SECS,
    MACHINE_ID,
    PROC_STAT,
    SourceRead,
)
from hostkeeper_daemon_health.health_bounds import (
    MAX_BOOT_ID,
    MAX_HEALTH_BYTES,
    MAX_MESSAGE,
    MAX_SOURCE,
    MAX_SOURCE_REASON,
    MAX_SOURCES,
    cut,
)
from hostkeeper_daemon_health.health_state import (
    HEALTH_FILE_ASIDE,
    HealthFile,
    Marker,
    SourceMark,
    byte_less,
)
from hostkeeper_daemon_health.health_state_io import Read, WriteGate, read as read_state, write
from hostkeeper_daemon_health.link_seam import HostHealthSource, Log
from hostkeeper_daemon_health.mac_runs import record as record_runs
from hostkeeper_daemon_health.platform_kind import PlatformKind
from hostkeeper_daemon_health.shutdown_probe import GoingDown, PlatformProbe, ShutdownProbe, for_platform


struct BootFacts(Copyable, Movable):
    """The boot the daemon runs in, as it read it at its start."""

    var boot_id: Optional[String]
    """The boot id (Linux's `boot_id`), cut to its bound; none when it cannot be read."""
    var boot_unix: UInt64
    """When the boot began, Unix seconds; 0 when not read."""
    var machine_id: String
    """The machine id (`/etc/machine-id`); empty on a Mac, and where the file is absent or empty."""

    def __init__(out self, var boot_id: Optional[String], boot_unix: UInt64, machine_id: String):
        self.boot_id = boot_id^
        self.boot_unix = boot_unix
        self.machine_id = machine_id.copy()

    @staticmethod
    def unread() -> Self:
        """The boot of a host whose files and clock say nothing: no boot id, boot time 0, no machine id."""
        return Self(Optional[String](), 0, String())

    @staticmethod
    def read[C: StepClock, R: CommandRunner](kind: PlatformKind, root: String, clock: C, sysctl: R) -> Self:
        """The boot of a host of `kind` whose root is `root`: the boot id from `clock`; on Linux the `btime` of `PROC_STAT` and
        the `MACHINE_ID`; on a Mac the `sec` of `sysctl -n kern.boottime` run through `sysctl` (exit 0 only), and no machine id."""
        var boot_id = Optional[String]()
        try:
            boot_id = Optional[String](cut(clock.boot_id().as_str(), MAX_BOOT_ID))
        except:
            pass
        var boot = Self(boot_id^, 0, String())
        if kind == PlatformKind.MACOS:
            try:
                var output = sysctl.run(boottime_argv(), TOOL_DEADLINE_MS)
                if output.exit_code and output.exit_code.value() == 0:
                    boot.boot_unix = parse_kern_boottime(utf8_lossy(Span(output.stdout)))
            except:
                pass
            return boot^
        try:
            boot.boot_unix = parse_boot_time(read_text(join(root, PROC_STAT)))
        except:
            pass
        try:
            boot.machine_id = trim(read_text(join(root, MACHINE_ID)))
        except:
            pass
        return boot^


struct UncleanBoot(Copyable, Equatable, Movable, Writable):
    """The boot before the one the daemon runs in, which ended with no clean-shutdown marker."""

    var boot_id: String
    """Its boot id."""
    var boot_unix: UInt64
    """When it began, Unix seconds; 0 when not read."""

    def __init__(out self, boot_id: String, boot_unix: UInt64):
        self.boot_id = boot_id.copy()
        self.boot_unix = boot_unix

    def __eq__(self, other: Self) -> Bool:
        return self.boot_id == other.boot_id and self.boot_unix == other.boot_unix

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Rust's Debug text: `UncleanBoot { boot_id: "...", boot_unix: 1 }`."""
        writer.write('UncleanBoot { boot_id: "', self.boot_id, '", boot_unix: ', self.boot_unix, " }")


struct _Inner(Movable):
    """What the keeper's copies share: the file in memory and the last states, behind one lock."""

    var lock: SpinMutex
    var file: HealthFile
    """The state file's contents, written after every change."""
    var boot_known: Bool
    """Whether the boot id was read at the start; the file keeps the last one read when not."""
    var capacity: Optional[Baseline]
    """The host's capacity as last set; none before it is."""
    var states: List[SourceState]
    """The last state of each source, by its token, in the byte order of the tokens."""

    def __init__(out self, var file: HealthFile, boot_known: Bool):
        self.lock = SpinMutex()
        self.file = file^
        self.boot_known = boot_known
        self.capacity = Optional[Baseline]()
        self.states = List[SourceState]()


def _put_state(mut states: List[SourceState], var state: SourceState):
    """Keeps `state` among `states`, in the byte order of the sources, in place of the state of its source."""
    var at = 0
    while at < len(states) and byte_less(states[at].source, state.source):
        at += 1
    if at < len(states) and states[at].source == state.source:
        states[at] = state^
    else:
        states.insert(at, state^)


def _is_history(event: HardwareEvent, now_unix: UInt64) -> Bool:
    """Whether `event` of a source's first read, read at `now_unix`, is history: its time is known and more than `HISTORY_SECS`
    before."""
    if event.time_unix == 0 or event.time_unix > UInt64(18446744073709551615) - HISTORY_SECS:
        return False
    return event.time_unix + HISTORY_SECS < now_unix


def _encoded_len(health: HostHealth) -> Int:
    """The bytes `health` encodes to; the bound and one more when it cannot be encoded."""
    try:
        return len(encode_proto(health))
    except:
        return MAX_HEALTH_BYTES + 1


def fit(mut health: HostHealth):
    """Takes from `health` what it must lose to encode within `MAX_HEALTH_BYTES`: the memory devices and the filesystems, then its
    records from the last; the source states are kept."""
    if _encoded_len(health) > MAX_HEALTH_BYTES:
        health.filesystems = List[FilesystemUse]()
        if health.baseline:
            var baseline = health.baseline.take()
            baseline.memory_devices = List[MemoryDevice]()
            health.baseline = Optional[Baseline](baseline^)
    var keep = len(health.events)
    while True:
        while len(health.events) > keep:
            _ = health.events.pop()
        if _encoded_len(health) <= MAX_HEALTH_BYTES or keep == 0:
            break
        keep -= 1


struct HealthKeeper[L: Log, P: ShutdownProbe](HostHealthSource, Copyable, Movable):
    """The daemon's hardware health: its state file in memory, written after every change."""

    var state_dir: String
    var probe: Self.P
    var log: Self.L
    var capacity_root: Optional[String]
    """The root the host's capacity is read under; none where it is not read."""
    var filesystems_root: Optional[String]
    """The root the host's filesystems are read under; none where they are not read."""
    var filesystems_kind: PlatformKind
    """The platform the filesystems are read for."""
    var inner: ArcPointer[_Inner]

    def __init__(out self, state_dir: String, var boot: BootFacts, var probe: Self.P, var log: Self.L):
        """The keeper of the state file of `state_dir`, at the start of the daemon in `boot`: the file read, the shutdown of the
        boot before judged, and the file written again with the marker `running` (the module's doc). `probe` is asked at
        SIGTERM; lines go to `log`."""
        var state = read_state(state_dir, boot.machine_id)
        var file = HealthFile()
        if state.kind == Read.READ:
            file = state.file.copy()
        elif state.kind == Read.ASIDE:
            if state.move_error:
                log.line(
                    "error: the health state file is not read: "
                    + state.why
                    + "; it could not be moved aside: "
                    + state.move_error.value()
                )
            else:
                log.line(
                    "error: the health state file was moved aside to "
                    + String(HEALTH_FILE_ASIDE)
                    + ": "
                    + state.why
                )
        if boot.boot_id and boot.boot_id.value() != file.boot_id:
            file.previous_boot_id = file.boot_id.copy()
            file.boot_id = String()
            file.previous_boot_unix = file.boot_unix
        if not boot.boot_id:
            file.previous_clean = False
        elif boot.boot_id.value() == file.boot_id:
            pass
        else:
            file.previous_clean = file.marker == Marker.CLEAN and file.previous_boot_id.byte_length() > 0
        if boot.boot_id:
            file.boot_id = boot.boot_id.value().copy()
        if boot.machine_id.byte_length() > 0:
            file.machine_id = boot.machine_id.copy()
        file.boot_unix = boot.boot_unix
        file.marker = Marker.RUNNING
        self.state_dir = state_dir.copy()
        self.probe = probe^
        self.log = log^
        self.capacity_root = Optional[String]()
        self.filesystems_root = Optional[String]()
        self.filesystems_kind = PlatformKind.LINUX
        self.inner = ArcPointer[_Inner](_Inner(file^, Bool(boot.boot_id)))
        self.inner[].lock.lock()
        self._save()
        self.inner[].lock.unlock()

    def reading_capacity(var self, root: Optional[String]) -> Self:
        """The keeper reporting, in each heartbeat's health, the capacity of the Linux host whose root is `root` (the module's
        doc); none reports none."""
        self.capacity_root = root.copy()
        return self^

    def reading_filesystems(var self, kind: PlatformKind, root: String) -> Self:
        """The keeper reporting, in each heartbeat's health, how full the filesystems of the host of `kind` whose root is `root`
        are (the module's doc)."""
        self.filesystems_kind = kind
        self.filesystems_root = Optional[String](root.copy())
        return self^

    def _save(self):
        """Writes the state file; a failure is logged and tried again at the next change. The lock is held by the caller."""
        try:
            write(self.state_dir, self.inner[].file, WriteGate.never())
        except e:
            self.log.line("error: the health state file is not written: " + String(e))

    def stopping(self) -> GoingDown:
        """At SIGTERM: asks the probe whether the system is going down and, when it is, writes the clean-shutdown marker; what
        the probe found, which is logged."""
        var found = self.probe.going_down()
        if found.kind == GoingDown.YES:
            self.inner[].lock.lock()
            self.inner[].file.marker = Marker.CLEAN
            self._save()
            self.inner[].lock.unlock()
            self.log.line("the clean-shutdown marker is written: " + found.why)
        elif found.kind == GoingDown.NO:
            self.log.line("the clean-shutdown marker is not written: " + found.why)
        else:
            self.log.line("error: the clean-shutdown marker is not written: " + found.why)
        return found^

    def record(self, source: String, mark: String, events: List[HardwareEvent], now_unix: UInt64) -> Int:
        """Holds the records `events` that the source `source` read, `now_unix` being the second it read them, and keeps `mark` as
        its high-water mark, the state file written before it returns; how many records it holds now that it did not before. On
        the source's first read on this host, a record older than `HISTORY_SECS` (its time known) is history. A record refused
        (`Refused`) is logged."""
        self.inner[].lock.lock()
        var at = self.inner[].file.sources.find(source)
        var first = at < 0
        if first:
            self.inner[].file.sources.put(source, SourceMark(now_unix, mark))
        else:
            self.inner[].file.sources.marks[at].mark = mark.copy()
        var held = 0
        for i in range(len(events)):
            var event = events[i].copy()
            if first and _is_history(event, now_unix):
                event.severity = HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_INFO)
                event.message = cut(String(HISTORY_PREFIX) + event.message, MAX_MESSAGE)
            try:
                if self.inner[].file.held.hold(event):
                    held += 1
            except e:
                self.log.line("error: a record of " + source + " is not held: " + String(e))
        self._save()
        self.inner[].lock.unlock()
        return held

    def read(self, source: String, var read: SourceRead, now_unix: UInt64) -> Int:
        """Takes what one read of `source` at `now_unix` came to: its state, kept for the heartbeats, with its reason cut to its
        bound; and, when it carries a mark or records, its records and its mark (none keeps the mark it had), as
        `HealthKeeper.record` holds them. How many records it holds now that it did not before. A read with neither a mark nor a
        record leaves the state file as it was, so a source the host lacks has no first read yet."""
        var name = cut(source, MAX_SOURCE)
        self.inner[].lock.lock()
        _put_state(self.inner[].states, SourceState(name^, read.status, cut(read.reason, MAX_SOURCE_REASON)))
        self.inner[].lock.unlock()
        if not read.mark and len(read.events) == 0:
            return 0
        var mark = String()
        if read.mark:
            mark = read.mark.value().copy()
        else:
            var kept = self.mark(source)
            if kept:
                mark = kept.value().copy()
        return self.record(source, mark, read.events, now_unix)

    def boot_id(self) -> Optional[String]:
        """The boot id read at the start; none when it could not be read."""
        self.inner[].lock.lock()
        var id = Optional[String]()
        if self.inner[].boot_known:
            id = Optional[String](self.inner[].file.boot_id.copy())
        self.inner[].lock.unlock()
        return id^

    def boot_unix(self) -> UInt64:
        """When the boot began, Unix seconds, as read at the start; 0 when not read."""
        self.inner[].lock.lock()
        var unix = self.inner[].file.boot_unix
        self.inner[].lock.unlock()
        return unix

    def mark(self, source: String) -> Optional[String]:
        """The mark `source` last kept; none before its first read on this host."""
        self.inner[].lock.lock()
        var found = Optional[String]()
        var at = self.inner[].file.sources.find(source)
        if at >= 0:
            found = Optional[String](self.inner[].file.sources.marks[at].mark.copy())
        self.inner[].lock.unlock()
        return found^

    def unclean_previous_boot(self) -> Optional[UncleanBoot]:
        """The boot before this one, when it ended with no clean-shutdown marker (the module's doc); none otherwise, and when this
        start's boot id was not read."""
        self.inner[].lock.lock()
        var found = Optional[UncleanBoot]()
        ref file = self.inner[].file
        if self.inner[].boot_known and not file.previous_clean and file.previous_boot_id.byte_length() > 0:
            found = Optional[UncleanBoot](UncleanBoot(file.previous_boot_id, file.previous_boot_unix))
        self.inner[].lock.unlock()
        return found^

    def set_capacity(self, capacity: Optional[Baseline]):
        """Keeps `capacity` as the host's capacity, which every heartbeat sends from now on; none sends none."""
        self.inner[].lock.lock()
        self.inner[].capacity = capacity.copy()
        self.inner[].lock.unlock()

    def health(self) -> HostHealth:
        var read = Optional[Capacity]()
        if self.capacity_root:
            read = read_capacity(self.capacity_root.value())
        var filesystems = List[FilesystemUse]()
        if self.filesystems_root:
            filesystems = read_filesystems(self.filesystems_kind, self.filesystems_root.value())
        self.inner[].lock.lock()
        var states = self.inner[].states.copy()
        var baseline = self.inner[].capacity.copy()
        if read:
            _put_state(states, read.value().smbios.copy())
            baseline = Optional[Baseline](read.value().baseline.copy())
        var sources = List[SourceState]()
        for i in range(min(len(states), MAX_SOURCES)):
            sources.append(states[i].copy())
        var boot_id = String()
        if self.inner[].boot_known:
            boot_id = self.inner[].file.boot_id.copy()
        var health = HostHealth(
            self.inner[].file.held.to_send(),
            baseline^,
            boot_id^,
            self.inner[].file.boot_unix,
            self.inner[].file.previous_clean,
            sources^,
            filesystems^,
        )
        self.inner[].lock.unlock()
        fit(health)
        return health^

    def runs(self, service: String, seen: List[RunUnitRestarts], now_unix: UInt64) -> Optional[ServiceRestarts]:
        """The restarts of `service`, whose launchd jobs counted `seen` at `now_unix`, by the `runs` ring of the state file
        (`mac_runs.record`), the file written when the ring changed; none when `seen` is empty."""
        self.inner[].lock.lock()
        var recorded = record_runs(self.inner[].file.runs, service, seen, now_unix)
        if recorded.changed:
            self._save()
        self.inner[].lock.unlock()
        return recorded.restarts.copy()

    def written(self, event_ids: List[String]):
        self.inner[].lock.lock()
        if self.inner[].file.held.written(event_ids) > 0:
            self._save()
        self.inner[].lock.unlock()


def at_host[
    L: Log, C: StepClock, R: CommandRunner
](
    kind: PlatformKind,
    root: String,
    openrc_run_dir: String,
    state_dir: String,
    clock: C,
    var log: L,
    sysctl: R,
) -> HealthKeeper[L, PlatformProbe]:
    """The keeper of a host of `kind` whose files are under `root` (`/` on a host) and whose state directory is `state_dir`, its
    boot read from the host's own files (`BootFacts.read()`), its probe the platform's (`for_platform`, OpenRC's run directory
    being `openrc_run_dir`), reading how full the host's filesystems are under `root`, and on Linux reading the host's capacity
    under `root`; a Mac's boot time is asked of `sysctl`."""
    var boot = BootFacts.read(kind, root, clock, sysctl)
    var keeper = HealthKeeper(state_dir, boot^, for_platform(kind, openrc_run_dir), log^)
    if kind == PlatformKind.MACOS:
        return keeper^.reading_filesystems(kind, root)
    return keeper^.reading_capacity(Optional[String](root.copy())).reading_filesystems(kind, root)
