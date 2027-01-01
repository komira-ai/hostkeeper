# =============================================================================
# mac_health.mojo -- a Mac's hardware sources, each a `HardwareSource` the daemon runs on a worker of its own: its kernel panic
# reports with its unexpected restarts, its capacity, its internal disk's SMART verdict and its thermal pressure.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/mac_health.rs (docs/host-health-alerts.md sections 3.2, 4.4 and 4.5), so a slow program
# holds no heartbeat: the panic reports and restarts here, the capacity here (`mac_capacity` judges it), the disk's verdict
# (`mac_disk`) and the thermal pressure (`mac_thermal`). Each reads through ports, so all of it runs against fakes; `for_host`
# gives a Mac's own.
#
# **Panic reports** (`PanicSource`, source `PANIC_SOURCE`): the `.panic` and `.ips` files of `DIAGNOSTIC_REPORTS` itself, regular
# files only (so `Retired/` and links are not read), the newest `MAX_MARKED` of them by their time (a directory of more passes over
# the older ones), each read once, to at most `MAX_REPORT_BYTES`, and parsed by `mac_panic`. The source's mark is the names of the
# reports read that are still among them, so a report is not read again while it stays and the mark does not grow past its bound; a
# read that changes neither the mark nor the records keeps the mark as it is, and the state file is not written. A directory that
# does not exist has no reports. One that cannot be listed is the source `unreadable` with its reason. A report that cannot be read
# makes the source `unreadable` (naming the first such report) while the others are still read, and is read again next time; an
# entry that leaves the directory while it is listed has no time (0) and is such a report. Read at the start, again after
# `JUDGE_AFTER_SECS`, then every `PANIC_PERIOD_SECS`.
#
# **An unexpected restart** (`judge_shutdown`, source `SHUTDOWN_SOURCE`, at the panic source's second read, `JUDGE_AFTER_SECS`
# after the start, by when macOS has written the panic report of the boot before): in a boot whose boot before ended with no
# clean-shutdown marker (`HealthKeeper.unclean_previous_boot`, which a restart of the daemon in that boot still knows), one `host`
# record, a warning, `unexpected_reboot`, whose id is `SHUTDOWN_SOURCE` and the boot id; the source's mark is the boot id judged,
# so the boot gives one record however often the daemon starts in it. It is merged with the newest panic report of that boot (made
# after it began, and before this one did) read since the start, whose class its message names and whose panic line is its `raw`.
# On a Mac the marker is advisory (launchd's SIGTERM of a shutdown and of a `bootout` look alike), so the record is evidence for the
# coordinator, which judges it with the heartbeats' gap.
#
# **Capacity** (`CapacitySource`, source `CAPACITY_SOURCE`): `sysctl` and `system_profiler`, each a fixed argument list through a
# `CommandRunner` (capped output, killed at `TOOL_DEADLINE_MS`), judged by `mac_capacity` and kept as the heartbeat's `baseline`
# (`HealthKeeper.set_capacity`). Either failing makes the source `unreadable`, with the first failure's reason; the capacity is
# still what the other gave. Read at the start, again after `CAPACITY_AGAIN_SECS` (early values can settle), then every
# `CAPACITY_PERIOD_SECS`.
#
# Deviations from the Rust:
#   * Every source is generic over the keeper's `Log` and `ShutdownProbe` and over what it reads through (`ReportDir`,
#     `CommandRunner`), where the Rust boxes them; `for_host` gives `MacSources`, a struct of the four concrete sources, and
#     `hardware_sources` starts them (`start_mac_sources`). The programs run through `hostkeeper_observe`'s `CommandRunner`, the
#     program first in the argv; `run_bytes` and `run_text` are `mac_run`'s.
#   * `HostReportDir` reads a file without following a link at its end (`open_nofollow`; a link is never listed), and an entry of
#     the directory whose name is not UTF-8 fails the listing (komira's `list_dir` refuses it), where the Rust reads it lossily.
#   * A directory's errors are `IoError`s of `hostkeeper_steps._sys`; `NotFound` is `IoError.NOT_FOUND`.
#
# Not ported: the_macs_own_programs_give_its_capacity's subject needs no code here; the real `sysctl` and `system_profiler` run on
# a Mac only.
# =============================================================================

from hostkeeper_observe.command import MAX_STDOUT, ProcessRunner
from hostkeeper_observe.ports import CommandRunner
from hostkeeper_proto.host_health import (
    HardwareComponent,
    HardwareEvent,
    HardwareEventState,
    HardwareSeverity,
    SourceStatus,
)
from hostkeeper_steps._sys import IoError, list_entries, open_nofollow, read_some
from libc.path_calls import FileKind

from hostkeeper_daemon_health.hardware_source import HardwareSource, SourceRead
from hostkeeper_daemon_health.health_bounds import MAX_EVENT_ID, MAX_MESSAGE, MAX_RAW, cut
from hostkeeper_daemon_health.host_health import HealthKeeper, UncleanBoot
from hostkeeper_daemon_health.kernel_text import lines
from hostkeeper_daemon_health.link_seam import Log
from hostkeeper_daemon_health.mac_capacity import (
    Profile,
    Sysctls,
    capacity,
    capacity_sysctl_argv,
    parse_profile,
    parse_sysctls,
    profiler_argv,
)
from hostkeeper_daemon_health.mac_disk import DiskutilSource
from hostkeeper_daemon_health.mac_panic import PANIC_SOURCE, PanicReport, is_candidate, parse
from hostkeeper_daemon_health.mac_run import run_text
from hostkeeper_daemon_health.mac_thermal import ThermalSource
from hostkeeper_daemon_health.platform_kind import PlatformKind
from hostkeeper_daemon_health.shutdown_probe import ShutdownProbe

comptime DIAGNOSTIC_REPORTS = "/Library/Logs/DiagnosticReports"
"""Where macOS writes its diagnostic reports, panic reports among them."""

comptime MAX_REPORT_BYTES: Int = 256 * 1024
"""The most bytes of a report read: a panic report's panic line is near its start, and a report cut here is still read."""

comptime MAX_MARKED: Int = 512
"""The most reports read and kept in the panic source's mark: the newest."""

comptime SHUTDOWN_SOURCE = "shutdown"
"""The source token of an unexpected restart's record."""

comptime UNEXPECTED_REBOOT = "unexpected_reboot"
"""The `code` of an unexpected restart's record."""

comptime HOST_SUBJECT = "host"
"""The subject of an unexpected restart's record."""

comptime CAPACITY_SOURCE = "system_profiler"
"""The source token of the capacity's state."""

comptime JUDGE_AFTER_SECS: UInt64 = 120
"""The seconds from the panic source's first read to its second, at which the restart is judged."""

comptime PANIC_PERIOD_SECS: UInt64 = 300
"""The seconds between two reads of the panic reports after the second."""

comptime CAPACITY_AGAIN_SECS: UInt64 = 120
"""The seconds from the capacity's first read to its second."""

comptime CAPACITY_PERIOD_SECS: UInt64 = 24 * 60 * 60
"""The seconds between two reads of the capacity after the second: a day."""


struct ReportFile(Copyable, Movable):
    """One file of the report directory."""

    var name: String
    """Its name."""
    var modified_unix: UInt64
    """When it was last modified, Unix seconds; 0 when not known."""

    def __init__(out self, name: String, modified_unix: UInt64):
        self.name = name.copy()
        self.modified_unix = modified_unix


trait ReportDir(Copyable, Movable, Deinitable):
    """The directory the panic reports are read from."""

    def list(self) raises IoError -> List[ReportFile]:
        """Its regular files, a link not followed and a directory left out. Raises the listing's own error; `NOT_FOUND` when
        there is no directory."""
        ...

    def read(self, name: String, max: Int) raises IoError -> List[UInt8]:
        """At most `max` bytes of the file `name`, from its start. Raises the read's own error."""
        ...


struct HostReportDir(ReportDir, Copyable, Movable):
    """A directory of the host."""

    var dir: String

    def __init__(out self, dir: String):
        self.dir = dir.copy()

    def list(self) raises IoError -> List[ReportFile]:
        var files = List[ReportFile]()
        var entries = list_entries(self.dir)
        for i in range(len(entries)):
            if entries[i].stat.kind != FileKind.REGULAR:
                continue
            var modified = UInt64(0)
            if entries[i].stat.mtime_ns > 0:
                modified = UInt64(entries[i].stat.mtime_ns // 1_000_000_000)
            files.append(ReportFile(entries[i].path, modified))
        return files^

    def read(self, name: String, max: Int) raises IoError -> List[UInt8]:
        var fd = open_nofollow(self.dir + "/" + name, False)
        var out = List[UInt8]()
        var chunk = List[UInt8]()
        while len(out) < max:
            var n = read_some(fd, chunk, min(65536, max - len(out)))
            if n == 0:
                break
            out.extend(Span(chunk)[0:n])
        return out^


def _newer(a: ReportFile, b: ReportFile) -> Bool:
    """Whether `a` sorts before `b` newest first: by time, then by name, the greater first."""
    if a.modified_unix != b.modified_unix:
        return a.modified_unix > b.modified_unix
    return a.name > b.name


def _sorted_newest(var files: List[ReportFile]) -> List[ReportFile]:
    """`files` newest first (a merge sort, so a directory of many files costs n log n)."""
    var width = 1
    while width < len(files):
        var merged = List[ReportFile]()
        var at = 0
        while at < len(files):
            var mid = min(at + width, len(files))
            var end = min(at + 2 * width, len(files))
            var left = at
            var right = mid
            while left < mid and right < end:
                if _newer(files[right], files[left]):
                    merged.append(files[right].copy())
                    right += 1
                else:
                    merged.append(files[left].copy())
                    left += 1
            while left < mid:
                merged.append(files[left].copy())
                left += 1
            while right < end:
                merged.append(files[right].copy())
                right += 1
            at = end
        files = merged^
        width *= 2
    return files^


def _sorted_names(var names: List[String]) -> List[String]:
    """`names` in byte order."""
    for i in range(1, len(names)):
        var j = i
        while j > 0 and names[j] < names[j - 1]:
            var held = names[j].copy()
            names[j] = names[j - 1].copy()
            names[j - 1] = held^
            j -= 1
    return names^


struct _Reports(Movable):
    var read: SourceRead
    var reports: List[PanicReport]

    def __init__(out self, var read: SourceRead, var reports: List[PanicReport]):
        self.read = read^
        self.reports = reports^


struct PanicSource[L: Log, P: ShutdownProbe, D: ReportDir](HardwareSource, Movable):
    """The panic reports, and the unexpected restart judged at the second read."""

    var keeper: HealthKeeper[Self.L, Self.P]
    var reports: Self.D
    var read_since_start: List[PanicReport]
    """The reports read since the start, until the restart is judged."""
    var reads: UInt64
    """How many times the source was read."""

    def __init__(out self, var keeper: HealthKeeper[Self.L, Self.P], var reports: Self.D):
        """The panic reports of `reports`, whose restart is judged into `keeper`."""
        self.keeper = keeper^
        self.reports = reports^
        self.read_since_start = List[PanicReport]()
        self.reads = 0

    def name(self) -> String:
        return String(PANIC_SOURCE)

    def every_secs(self) -> UInt64:
        if self.reads < 2:
            return JUDGE_AFTER_SECS
        return PANIC_PERIOD_SECS

    def _read_reports(self, mark: Optional[String]) -> _Reports:
        var files: List[ReportFile]
        try:
            files = self.reports.list()
        except e:
            if e.kind == IoError.NOT_FOUND:
                files = List[ReportFile]()
            else:
                return _Reports(SourceRead.unreadable("not listed: " + String(e)), List[PanicReport]())
        var marked = List[String]()
        if mark:
            marked = lines(mark.value())
        var candidates = List[ReportFile]()
        for i in range(len(files)):
            if is_candidate(files[i].name):
                candidates.append(files[i].copy())
        var newest = _sorted_newest(candidates^)
        var reports = List[PanicReport]()
        var kept = List[String]()
        var failed = Optional[String]()
        for i in range(min(len(newest), MAX_MARKED)):
            var file = newest[i].copy()
            var known = False
            for m in range(len(marked)):
                if marked[m] == file.name:
                    known = True
            if known:
                kept.append(file.name.copy())
                continue
            try:
                var bytes = self.reports.read(file.name, MAX_REPORT_BYTES)
                var parsed = parse(file.name, Span(bytes), file.modified_unix)
                if parsed:
                    reports.append(parsed.take())
                kept.append(file.name.copy())
            except e:
                if not failed:
                    failed = Optional[String](file.name + " not read: " + String(e))
        var sorted_kept = _sorted_names(kept^)
        var new_mark = String()
        for i in range(len(sorted_kept)):
            if i > 0:
                new_mark += "\n"
            new_mark += sorted_kept[i]
        var boot_unix = self.keeper.boot_unix()
        var events = List[HardwareEvent]()
        for i in range(len(reports)):
            events.append(reports[i].event(boot_unix))
        var changed = not mark or mark.value() != new_mark or len(events) > 0
        var status = SourceStatus.SOURCE_STATUS_OK
        var reason = String()
        if failed:
            status = SourceStatus.SOURCE_STATUS_UNREADABLE
            reason = failed.value()
        var next = Optional[String]()
        if changed:
            next = Optional[String](new_mark^)
        return _Reports(SourceRead(SourceStatus(status), reason^, next^, events^), reports^)

    def read(mut self, mark: Optional[String], now_unix: UInt64) -> SourceRead:
        var got = self._read_reports(mark)
        self.reads += 1
        if self.reads <= 2:
            self.read_since_start.extend(got.reports.copy())
        if self.reads == 2:
            _ = judge_shutdown(self.keeper, self.read_since_start, now_unix)
            self.read_since_start = List[PanicReport]()
        return got.read.copy()


def judge_shutdown[
    L: Log, P: ShutdownProbe
](keeper: HealthKeeper[L, P], reports: List[PanicReport], now_unix: UInt64) -> Bool:
    """Holds the record of an unexpected restart when the boot before this one ended unclean and this boot was not judged yet,
    merged with the newest of `reports` of that boot (the module's header); whether it held one."""
    var previous = keeper.unclean_previous_boot()
    var boot = keeper.boot_id()
    if not previous or not boot:
        return False
    var boot_id = boot.value().copy()
    var judged = keeper.mark(SHUTDOWN_SOURCE)
    if judged and judged.value() == boot_id:
        return False
    var boot_unix = keeper.boot_unix()
    var found = -1
    for i in range(len(reports)):
        if not _of_boot(reports[i], previous.value(), boot_unix):
            continue
        if found < 0 or reports[i].time_unix > reports[found].time_unix:
            found = i
        elif reports[i].time_unix == reports[found].time_unix and reports[i].event_id >= reports[found].event_id:
            found = i
    var message: String
    var raw: String
    if found >= 0:
        message = "Unexpected restart after a kernel panic (" + reports[found].class_.word() + ")"
        raw = reports[found].panic_line.copy()
    else:
        message = "Unexpected restart: the boot before ended with no clean shutdown"
        raw = "boot " + previous.value().boot_id + " ended with no clean-shutdown marker"
    var events = List[HardwareEvent]()
    events.append(
        HardwareEvent(
            cut(String(SHUTDOWN_SOURCE) + ":" + boot_id, MAX_EVENT_ID),
            boot_unix,
            True,
            HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_HOST),
            String(HOST_SUBJECT),
            HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_WARNING),
            HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_EVENT),
            String(SHUTDOWN_SOURCE),
            String(UNEXPECTED_REBOOT),
            cut(message, MAX_MESSAGE),
            cut(raw, MAX_RAW),
            String(),
        )
    )
    return keeper.record(SHUTDOWN_SOURCE, boot_id, events, now_unix) > 0


def _of_boot(report: PanicReport, previous: UncleanBoot, boot_unix: UInt64) -> Bool:
    """Whether `report` happened in the boot `previous`, which the boot that began at `boot_unix` followed: at or after `previous`
    began (when known), and before this one began (when known)."""
    return report.time_unix >= previous.boot_unix and (boot_unix == 0 or report.time_unix < boot_unix)


struct CapacitySource[L: Log, P: ShutdownProbe, R: CommandRunner](HardwareSource, Movable):
    """The capacity, from `sysctl` and `system_profiler`."""

    var keeper: HealthKeeper[Self.L, Self.P]
    var runner: Self.R
    """What runs both programs, the program first in each argv."""
    var reads: UInt64
    """How many times the source was read."""

    def __init__(out self, var keeper: HealthKeeper[Self.L, Self.P], var runner: Self.R):
        """The capacity from the programs `capacity_sysctl_argv` and `profiler_argv` name, run by `runner`, kept in `keeper`."""
        self.keeper = keeper^
        self.runner = runner^
        self.reads = 0

    def name(self) -> String:
        return String(CAPACITY_SOURCE)

    def every_secs(self) -> UInt64:
        if self.reads < 2:
            return CAPACITY_AGAIN_SECS
        return CAPACITY_PERIOD_SECS

    def read(mut self, mark: Optional[String], now_unix: UInt64) -> SourceRead:
        self.reads += 1
        var failures = List[String]()
        var sysctls = Optional[Sysctls]()
        try:
            var text = run_text(self.runner, capacity_sysctl_argv(), "sysctl")
            sysctls = parse_sysctls(text)
            if not sysctls:
                raise Error("sysctl printed no three numbers")
        except e:
            failures.append(String(e))
        var profile = Optional[Profile]()
        try:
            var text = run_text(self.runner, profiler_argv(), "system_profiler")
            profile = parse_profile(text)
            if not profile:
                raise Error("system_profiler printed no JSON")
        except e:
            failures.append(String(e))
        self.keeper.set_capacity(capacity(sysctls, profile))
        if len(failures) > 0:
            return SourceRead.unreadable(failures[0].copy())
        return SourceRead(
            SourceStatus(SourceStatus.SOURCE_STATUS_OK), String(), Optional[String](), List[HardwareEvent]()
        )


struct MacSources[L: Log, P: ShutdownProbe](Movable):
    """The sources of a Mac: the closed set `for_host` gives, in the order they are started. Each is held until
    `hardware_sources.start_mac_sources` takes it to its worker."""

    var panic: Optional[PanicSource[Self.L, Self.P, HostReportDir]]
    """The panic reports and the unexpected restart."""
    var capacity: Optional[CapacitySource[Self.L, Self.P, ProcessRunner]]
    """The capacity."""
    var disk: Optional[DiskutilSource[ProcessRunner]]
    """The internal disk's SMART verdict."""
    var thermal: Optional[ThermalSource[ProcessRunner]]
    """The thermal pressure."""

    def __init__(
        out self,
        var panic: PanicSource[Self.L, Self.P, HostReportDir],
        var capacity: CapacitySource[Self.L, Self.P, ProcessRunner],
        var disk: DiskutilSource[ProcessRunner],
        var thermal: ThermalSource[ProcessRunner],
    ):
        self.panic = Optional[PanicSource[Self.L, Self.P, HostReportDir]](panic^)
        self.capacity = Optional[CapacitySource[Self.L, Self.P, ProcessRunner]](capacity^)
        self.disk = Optional[DiskutilSource[ProcessRunner]](disk^)
        self.thermal = Optional[ThermalSource[ProcessRunner]](thermal^)

    def names(self) -> List[String]:
        """The tokens of the sources not yet started, in the order they are started."""
        var out = List[String]()
        if self.panic:
            out.append(self.panic.value().name())
        if self.capacity:
            out.append(self.capacity.value().name())
        if self.disk:
            out.append(self.disk.value().name())
        if self.thermal:
            out.append(self.thermal.value().name())
        return out^


def for_host[
    L: Log, P: ShutdownProbe
](kind: PlatformKind, keeper: HealthKeeper[L, P]) -> Optional[MacSources[L, P]]:
    """The sources of a host of `kind` over `keeper`: on a Mac its own panic reports (`DIAGNOSTIC_REPORTS`), capacity (`sysctl`,
    `system_profiler`), disk's SMART verdict (`diskutil`) and thermal pressure (`pmset`, `powermetrics`); none on any other host.
    Nothing is read or made."""
    if kind != PlatformKind.MACOS:
        return Optional[MacSources[L, P]]()
    return Optional[MacSources[L, P]](
        MacSources[L, P](
            PanicSource(keeper.copy(), HostReportDir(String(DIAGNOSTIC_REPORTS))),
            CapacitySource(keeper.copy(), ProcessRunner(MAX_STDOUT)),
            DiskutilSource(ProcessRunner(MAX_STDOUT)),
            ThermalSource(ProcessRunner(MAX_STDOUT)),
        )
    )
