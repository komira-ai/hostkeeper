# =============================================================================
# prerequisites.mojo -- the host's prerequisites (`prerequisites-v1`): the `PrerequisitesSink` of the daemon's heartbeat loop.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/prerequisites.rs. The coordinator sends the set of the host's group whole, and this
# makes sure of each prerequisite of it that applies to the host's platform: on a Mac the Command Line Tools
# (`hostkeeper_daemon_mac.xcode_clt`), on a Linux host, under systemd or OpenRC, the distribution's packages its group names
# (`apt_packages`), each looked at and installed by the steps of its platform (`PrerequisiteSteps`).
#
# A set (`Prerequisites.apply`) is held when its digest is the digest of its names (`hostkeeper_wire.prerequisites`) and the
# names keep the rules of a set; otherwise it is refused: the report names it and why, and the set held stays. A set that is held
# clears the refusal; one whose digest is the one held changes nothing else. A name that was in the old set keeps its state, so a
# set sent again never resets the wait of a failure; a new name of this platform starts `PENDING`, a name of another platform is
# `NOT_APPLICABLE` and a name this release does not know is `UNKNOWN`; neither of the two is ever looked at.
#
# The work is started by `Prerequisites.report` and `Prerequisites.apply`, on a worker, one pass at a time, and neither waits for
# it. A pass is started when a prerequisite that applies is `PENDING`, is `PRESENT` and was looked at an hour or more ago, or is
# `FAILED` and its next try has come. The pass looks at each such prerequisite and installs it when it is not there. The state is
# updated as each step is reached, and never held locked while a program runs, so a report made during an install says
# `INSTALLING`.
#
# A failure sets `FAILED` with the reason, counts it, and sets the next try: 30 minutes after the first failure, doubled after
# each next one, at most 24 hours. A success counts the failures back to 0. The count and the wait are kept in memory only. Every
# outcome is a line of the daemon's log.
#
# Deviations from the Rust:
#   * `HostSteps` is the trait `PrerequisiteSteps` with `MacSteps` and `LinuxSteps`, as a platform is a type here; the Mac's steps
#     hold the log their install says its lines to.
#   * The dispatcher is a mode of the sink (`Passes`) and not a `Dispatch` port: the link's `Dispatch` takes the job of an order,
#     which Mojo cannot make a closure of. `Passes.THREAD` runs each pass on a komira `NamedThread` ("hk-prereq", detached, as the
#     Rust's `ThreadDispatch` detaches), `Passes.INLINE` runs it where it is started and `Passes.MANUAL` keeps it until
#     `run_pending` runs it or `drop_pending` drops it (the dispatcher that dropped the job without running it); the last two are
#     for tests.
#   * A pass that ends is ended by `_end_pass` at once (Mojo has no panic that unwinds), and a thread that could not be started
#     is a dropped job.
#   * The sink of a platform is `mac_at_host()` or `linux_at_host(lock, wait)` (the Rust's `Prerequisites::at_host(kind, ...)`): the
#     platform is a type here.
#
# Not ported: nothing.
# =============================================================================

from async_rt.runtime.named_thread import NamedThread, ThreadBody
from std.io.file_descriptor import FileDescriptor
from std.memory import ArcPointer
from sync import SpinMutex

from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolRunner
from hostkeeper_daemon_mac.say import Say
from hostkeeper_daemon_mac.xcode_clt import CommandLineTools, HostFiles, at_host as mac_tools_at_host
from hostkeeper_daemon_mac.xcode_clt import FileCheck as MacFileCheck
from hostkeeper_launchd.launchctl import Launchctl, LaunchctlProcess
from hostkeeper_link.port_traits import SystemUnixClock, UnixClock
from hostkeeper_link.ports import Log
from hostkeeper_link.prerequisites import (
    MAX_PREREQUISITE_REASON,
    MAX_PREREQUISITE_VERSION,
    PrerequisiteState,
    PrerequisiteStatus,
    PrerequisitesRefusal,
    PrerequisitesReport,
    PrerequisitesSink,
    PushedPrerequisites,
)
from hostkeeper_wire.prerequisites import Prerequisite, check_set, digest

from hostkeeper_daemon.apt_packages import AptPackages, DiskFiles, apt_at_host
from hostkeeper_daemon.apt_packages import FileCheck as AptFileCheck

comptime RECHECK_SECS: UInt64 = 60 * 60
"""How long a present prerequisite goes unlooked at, in seconds."""
comptime FIRST_WAIT_SECS: UInt64 = 30 * 60
"""The wait after the first failure, in seconds."""
comptime MAX_WAIT_SECS: UInt64 = 24 * 60 * 60
"""The longest wait after a failure, in seconds."""
comptime _PASS_THREAD = "hk-prereq"
"""The name of the thread a pass runs on (at most 15 bytes)."""


# ----------------------------------------------------------------------------------------------------------------------
# The steps of a platform.
# ----------------------------------------------------------------------------------------------------------------------


trait PrerequisiteSteps(Deinitable, Movable):
    """The steps that look at and install a prerequisite, one kind for each platform."""

    def applies(self, prerequisite: Prerequisite) -> Bool:
        """Whether `prerequisite` applies to this platform."""
        ...

    def check(self, name: String) raises String -> Optional[String]:
        """The version of the prerequisite `name` when it is on the host, none when it is not; the error is why it could not be
        looked at."""
        ...

    def install(self, name: String) raises String -> String:
        """Installs the prerequisite `name` and returns its version; the error is why it could not be."""
        ...


struct LogSay[G: Log](Say, Copyable, Movable):
    """The lines an install says, written to the daemon's log."""

    var log: Self.G

    def __init__(out self, var log: Self.G):
        self.log = log^

    def say(self, line: String):
        self.log.line(line)


struct MacSteps[T: Launchctl, F: MacFileCheck, G: Log](PrerequisiteSteps, Movable):
    """A Mac's: the Command Line Tools, the one prerequisite of macOS."""

    var tools: CommandLineTools[Self.T, Self.F]
    var log: Self.G

    def __init__(out self, var tools: CommandLineTools[Self.T, Self.F], var log: Self.G):
        self.tools = tools^
        self.log = log^

    def applies(self, prerequisite: Prerequisite) -> Bool:
        return prerequisite.on_macos()

    def check(self, name: String) raises String -> Optional[String]:
        try:
            return self.tools.check()
        except e:
            raise String(e)

    def install(self, name: String) raises String -> String:
        try:
            return self.tools.install(LogSay[Self.G](self.log.copy()))
        except e:
            raise String(e)


struct LinuxSteps[Q: ToolRunner, I: ToolRunner, F: AptFileCheck](PrerequisiteSteps, Movable):
    """A Linux host's, under systemd or OpenRC: each prerequisite is a distribution package of its name."""

    var packages: AptPackages[Self.Q, Self.I, Self.F]

    def __init__(out self, var packages: AptPackages[Self.Q, Self.I, Self.F]):
        self.packages = packages^

    def applies(self, prerequisite: Prerequisite) -> Bool:
        return prerequisite.on_linux()

    def check(self, name: String) raises String -> Optional[String]:
        try:
            return self.packages.check(name)
        except e:
            raise String(e)

    def install(self, name: String) raises String -> String:
        try:
            return self.packages.install(name)
        except e:
            raise String(e)


# ----------------------------------------------------------------------------------------------------------------------
# The sink.
# ----------------------------------------------------------------------------------------------------------------------


struct Passes(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """Where a pass runs."""

    comptime INLINE: Int = 0
    """Where it is started."""
    comptime THREAD: Int = 1
    """On a thread of its own, detached."""
    comptime MANUAL: Int = 2
    """Kept until `run_pending` runs it or `drop_pending` drops it."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind


struct _Item(Copyable, Movable):
    """One prerequisite of the held set: what the report says of it, and how many tries in a row failed (which the report says
    only while it is `FAILED`)."""

    var state: PrerequisiteState
    var failures: UInt32

    def __init__(out self, var state: PrerequisiteState, failures: UInt32):
        self.state = state^
        self.failures = failures


struct _State(Movable):
    """What the sink keeps between two calls."""

    var digest: String
    var refused: Optional[PrerequisitesRefusal]
    var items: List[_Item]
    var running: Bool
    """Whether a pass was started and has not ended."""
    var pending: Int
    """The passes `Passes.MANUAL` keeps."""

    def __init__(out self):
        self.digest = String()
        self.refused = None
        self.items = List[_Item]()
        self.running = False
        self.pending = 0


struct _Inner[S: PrerequisiteSteps, C: UnixClock, G: Log](Movable):
    var steps: Self.S
    var clock: Self.C
    var log: Self.G
    var mode: Passes
    var lock: SpinMutex
    var state: _State

    def __init__(out self, var steps: Self.S, var clock: Self.C, var log: Self.G, mode: Passes):
        self.steps = steps^
        self.clock = clock^
        self.log = log^
        self.mode = mode
        self.lock = SpinMutex()
        self.state = _State()


trait PassRunner(Copyable, Deinitable, Movable):
    """What a thread of a pass runs."""

    def run_pass(self):
        ...


struct _PassBody[P: PassRunner](ThreadBody, Movable):
    var sink: Self.P

    def __init__(out self, var sink: Self.P):
        self.sink = sink^

    def run(mut self) raises:
        self.sink.run_pass()


def _clip(text: String, max: Int) -> String:
    """`text` cut to `max` bytes at a character boundary."""
    var bytes = text.as_bytes()
    if len(bytes) <= max:
        return text.copy()
    var end = max
    while end > 0 and (Int(bytes[end]) & 0xC0) == 0x80:
        end -= 1
    return String(unsafe_from_utf8=bytes[:end])


def _due(items: List[_Item], now: UInt64) -> Optional[Int]:
    """The index of the first prerequisite of `items` that is due at `now`."""
    for i in range(len(items)):
        var state = items[i].state.copy()
        if state.status == PrerequisiteStatus.pending():
            return Optional[Int](i)
        if state.status == PrerequisiteStatus.present() and now >= state.seen_unix + RECHECK_SECS:
            return Optional[Int](i)
        if state.status == PrerequisiteStatus.failed() and now >= state.next_try_unix:
            return Optional[Int](i)
    return Optional[Int]()


def wait_secs(failures: UInt32) -> UInt64:
    """The wait after the `failures`th failure in a row: `FIRST_WAIT_SECS`, doubled after each next one, at most
    `MAX_WAIT_SECS`."""
    var doublings = 0
    if failures > 1:
        doublings = Int(min(failures - 1, UInt32(32)))
    var wait = FIRST_WAIT_SECS
    for _ in range(doublings):
        wait = min(wait * 2, MAX_WAIT_SECS)
    return min(wait, MAX_WAIT_SECS)


struct Prerequisites[S: PrerequisiteSteps, C: UnixClock, G: Log](PrerequisitesSink, PassRunner, Copyable, Movable):
    """The daemon's host prerequisites. A handle: its copies are one sink."""

    var _inner: ArcPointer[_Inner[Self.S, Self.C, Self.G]]

    def __init__(out self, var steps: Self.S, var clock: Self.C, var log: Self.G, mode: Passes):
        """The sink of the platform of `steps`, over `clock` and `log`, whose passes run as `mode` says."""
        self._inner = ArcPointer[_Inner[Self.S, Self.C, Self.G]](_Inner[Self.S, Self.C, Self.G](steps^, clock^, log^, mode))

    # --- the set ---------------------------------------------------------------------------------------------------------

    def _first_status(self, name: String) -> PrerequisiteStatus:
        """The state a name starts in."""
        var known = Prerequisite.parse(name)
        if not known:
            return PrerequisiteStatus.unknown()
        if self._inner[].steps.applies(known.value()):
            return PrerequisiteStatus.pending()
        return PrerequisiteStatus.not_applicable()

    def _hold(self, set: PushedPrerequisites):
        """Holds `set`, or refuses it, as the module says."""
        var short = _clip(set.digest, 12)
        var reason = String()
        var refused = False
        if set.digest == digest(set.names):
            try:
                check_set(set.names)
            except e:
                refused = True
                reason = String(e)
        else:
            refused = True
            reason = String("the coordinator's digest is not the digest of its names")
        if refused:
            reason = _clip(reason, MAX_PREREQUISITE_REASON)
            self._inner[].log.line("error: host prerequisites " + short + " are refused: " + reason)
            self._inner[].lock.lock()
            self._inner[].state.refused = Optional[PrerequisitesRefusal](PrerequisitesRefusal(set.digest, reason))
            self._inner[].lock.unlock()
            return
        self._inner[].lock.lock()
        self._inner[].state.refused = None
        if self._inner[].state.digest == set.digest:
            self._inner[].lock.unlock()
            return
        var items = List[_Item]()
        for i in range(len(set.names)):
            var kept = Optional[_Item]()
            for k in range(len(self._inner[].state.items)):
                if self._inner[].state.items[k].state.name == set.names[i]:
                    kept = Optional[_Item](self._inner[].state.items[k].copy())
                    break
            if kept:
                items.append(kept.take())
            else:
                items.append(_Item(PrerequisiteState(set.names[i], self._first_status(set.names[i])), 0))
        var count = len(items)
        var noun = String("prerequisites")
        if count == 1:
            noun = String("prerequisite")
        self._inner[].state.items = items^
        self._inner[].state.digest = set.digest.copy()
        self._inner[].lock.unlock()
        self._inner[].log.line("host prerequisites " + short + ": " + String(count) + " " + noun + " held")

    # --- the work --------------------------------------------------------------------------------------------------------

    def _start_if_due(self):
        """Starts a pass when one is due and none is running."""
        var now = self._inner[].clock.unix_secs()
        self._inner[].lock.lock()
        if self._inner[].state.running or not _due(self._inner[].state.items, now):
            self._inner[].lock.unlock()
            return
        self._inner[].state.running = True
        var mode = self._inner[].mode
        if mode == Passes(Passes.MANUAL):
            self._inner[].state.pending += 1
        self._inner[].lock.unlock()
        if mode == Passes(Passes.INLINE):
            self.run_pass()
        elif mode == Passes(Passes.THREAD):
            try:
                _ = NamedThread[_PassBody[Self]](String(_PASS_THREAD), _PassBody[Self](self.copy()))
            except:
                self._end_pass()

    def run_pass(self):
        """A pass: looks at each prerequisite that is due, one after the other, and installs what is missing; then ends."""
        while True:
            var name = self._next_due()
            if not name:
                break
            var version = String()
            var reason = String()
            var ok = True
            try:
                version = self._make_sure(name.value())
            except e:
                ok = False
                reason = e
            self._finish(name.value(), ok, version, reason)
        self._end_pass()

    def _next_due(self) -> Optional[String]:
        """The name of the first prerequisite that is due now."""
        var now = self._inner[].clock.unix_secs()
        self._inner[].lock.lock()
        var at = _due(self._inner[].state.items, now)
        var name = Optional[String]()
        if at:
            name = Optional[String](self._inner[].state.items[at.value()].state.name.copy())
        self._inner[].lock.unlock()
        return name^

    def _make_sure(self, name: String) raises String -> String:
        """The version of the prerequisite `name` once it is on the host, or why it could not be made so."""
        var found = self._inner[].steps.check(name)
        if found:
            return found.take()
        self._inner[].log.line("host prerequisites: " + name + " is not on the host, installing it")
        self._set_installing(name)
        return self._inner[].steps.install(name)

    def _set_installing(self, name: String):
        """Shows the prerequisite `name` as being installed."""
        self._inner[].lock.lock()
        for i in range(len(self._inner[].state.items)):
            if self._inner[].state.items[i].state.name == name:
                self._inner[].state.items[i].state.status = PrerequisiteStatus.installing()
                self._inner[].state.items[i].state.version = String()
                self._inner[].state.items[i].state.reason = String()
                self._inner[].state.items[i].state.failures = 0
                self._inner[].state.items[i].state.next_try_unix = 0
        self._inner[].lock.unlock()

    def _finish(self, name: String, ok: Bool, version: String, reason: String):
        """Records how the look or install of `name` ended, and logs it. A name that is no longer in the held set is left out."""
        var now = self._inner[].clock.unix_secs()
        var line = String()
        self._inner[].lock.lock()
        var at = -1
        for i in range(len(self._inner[].state.items)):
            if self._inner[].state.items[i].state.name == name:
                at = i
                break
        if at < 0:
            self._inner[].lock.unlock()
            return
        self._inner[].state.items[at].state.seen_unix = now
        if ok:
            var kept = _clip(version, MAX_PREREQUISITE_VERSION)
            self._inner[].state.items[at].failures = 0
            self._inner[].state.items[at].state.status = PrerequisiteStatus.present()
            self._inner[].state.items[at].state.reason = String()
            self._inner[].state.items[at].state.failures = 0
            self._inner[].state.items[at].state.next_try_unix = 0
            self._inner[].state.items[at].state.version = kept.copy()
            line = "host prerequisites: " + name + " is present, version " + kept
        else:
            var cut = _clip(reason, MAX_PREREQUISITE_REASON)
            var failures = self._inner[].state.items[at].failures
            if failures < UInt32(4294967295):
                failures += 1
            self._inner[].state.items[at].failures = failures
            var wait = wait_secs(failures)
            self._inner[].state.items[at].state.status = PrerequisiteStatus.failed()
            self._inner[].state.items[at].state.version = String()
            self._inner[].state.items[at].state.failures = failures
            self._inner[].state.items[at].state.next_try_unix = now + wait
            self._inner[].state.items[at].state.reason = cut.copy()
            line = (
                "error: host prerequisites: "
                + name
                + " failed ("
                + String(failures)
                + " in a row), next try in "
                + String(wait)
                + " s: "
                + cut
            )
        self._inner[].lock.unlock()
        self._inner[].log.line(line)

    def _end_pass(self):
        """The pass ends, however it ends, and also when its dispatcher drops the job without running it. A prerequisite the
        pass left `INSTALLING` (it ended without an outcome) is a failure: counted, with its wait, so that it is neither shown
        installing forever nor tried again at once."""
        var unfinished = List[String]()
        self._inner[].lock.lock()
        self._inner[].state.running = False
        for i in range(len(self._inner[].state.items)):
            if self._inner[].state.items[i].state.status == PrerequisiteStatus.installing():
                unfinished.append(self._inner[].state.items[i].state.name.copy())
        self._inner[].lock.unlock()
        for i in range(len(unfinished)):
            self._finish(unfinished[i], False, String(), String("the install ended without an outcome"))

    # --- the manual dispatcher -------------------------------------------------------------------------------------------

    def pending(self) -> Int:
        """The passes `Passes.MANUAL` keeps."""
        self._inner[].lock.lock()
        var n = self._inner[].state.pending
        self._inner[].lock.unlock()
        return n

    def run_pending(self) -> Bool:
        """Runs the kept pass, on the caller's thread; false when there is none."""
        self._inner[].lock.lock()
        var have = self._inner[].state.pending > 0
        if have:
            self._inner[].state.pending -= 1
        self._inner[].lock.unlock()
        if have:
            self.run_pass()
        return have

    def drop_pending(self) -> Bool:
        """Drops the kept pass without running it, as a dispatcher that lost its job would; false when there is none."""
        self._inner[].lock.lock()
        var have = self._inner[].state.pending > 0
        if have:
            self._inner[].state.pending -= 1
        self._inner[].lock.unlock()
        if have:
            self._end_pass()
        return have

    # --- the sink --------------------------------------------------------------------------------------------------------

    def report(self) -> PrerequisitesReport:
        self._start_if_due()
        var report = PrerequisitesReport()
        self._inner[].lock.lock()
        report.digest = self._inner[].state.digest.copy()
        report.refused = self._inner[].state.refused.copy()
        for i in range(len(self._inner[].state.items)):
            report.states.append(self._inner[].state.items[i].state.copy())
        self._inner[].lock.unlock()
        return report^

    def apply(self, set: PushedPrerequisites):
        self._hold(set)
        self._start_if_due()


struct StderrLog(Log, Copyable, Movable):
    """The daemon's log: each line on standard error as `hostkeeper daemon: <line>`."""

    def __init__(out self):
        pass

    def line(self, text: String):
        print("hostkeeper daemon: " + text, file=FileDescriptor(2))


comptime MacPrerequisites = Prerequisites[MacSteps[LaunchctlProcess, HostFiles, StderrLog], SystemUnixClock, StderrLog]
"""The sink of a Mac over its own programs."""
comptime LinuxPrerequisites = Prerequisites[LinuxSteps[ProcessToolRunner, ProcessToolRunner, DiskFiles], SystemUnixClock, StderrLog]
"""The sink of a Linux host over its own programs."""


def mac_at_host() -> MacPrerequisites:
    """The sink of a Mac over its own programs: the Command Line Tools. Its clock is the host's, and each pass runs on a thread of
    its own."""
    return MacPrerequisites(
        MacSteps[LaunchctlProcess, HostFiles, StderrLog](mac_tools_at_host(), StderrLog()),
        SystemUnixClock(),
        StderrLog(),
        Passes(Passes.THREAD),
    )


def linux_at_host(lock: String, lock_wait_secs: UInt64) -> LinuxPrerequisites:
    """The sink of a Linux host, under systemd or OpenRC, over the distribution's packages, installed under the installer lock
    `lock` with the dpkg lock waited for at most `lock_wait_secs`. Its clock is the host's, and each pass runs on a thread of its
    own."""
    return LinuxPrerequisites(
        LinuxSteps[ProcessToolRunner, ProcessToolRunner, DiskFiles](apt_at_host(lock, lock_wait_secs)),
        SystemUnixClock(),
        StderrLog(),
        Passes(Passes.THREAD),
    )
