# =============================================================================
# shutdown_probe.mojo -- whether the system is going down, asked when the daemon is sent SIGTERM.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/shutdown_probe.rs (docs/design/host-health-alerts.md
# section 4.4): only then does the daemon write its clean-shutdown marker, so a SIGTERM of a
# daemon restart, or of a service manager stopping only the daemon, leaves the marker `running`,
# and a later crash never reads as a clean reboot.
#
#   * systemd (`Systemd`): `systemctl is-system-running` printing `stopping`, or a start job of
#     the reboot, poweroff, halt or kexec target in `systemctl list-jobs --no-legend`.
#     `is-system-running` exits non-zero for every state but `running`, so its exit status is
#     not read; only what it printed.
#   * OpenRC (`Openrc`): the runlevel OpenRC is changing to, the file `softlevel` of its run
#     directory, reading `shutdown` or `reboot`.
#   * macOS (`Advisory`): launchd sends SIGTERM at a shutdown and at a `bootout` alike, so every
#     SIGTERM counts and the marker is advisory there.
#
# A probe that cannot run, or cannot be read, says so (`GoingDown.UNKNOWN`), and the marker stays
# `running`.
#
# Deviations from the Rust: the Rust `Launchctl` port (a program fixed at construction, with an
# empty environment) is `hostkeeper_observe.ports.CommandRunner`, whose argv carries the program, so
# `Systemd` runs `[SYSTEMCTL] + args` and the runner's errors read `there is no program to run` /
# `cannot run <prog>: <why>` / `<prog> did not finish within its deadline and was killed`, where the
# Rust fake read `cannot run launchctl is-system-running: ...`; the real runner passes the daemon's
# environment less the service manager's variables, not an empty one. The Rust constants that are
# lists (`IS_SYSTEM_RUNNING`, `LIST_JOBS`, `SHUTDOWN_TARGETS`, `OPENRC_DOWN`) are functions. A
# `Box<dyn ShutdownProbe>` is the closed three-case `PlatformProbe`. Words and lines are split
# at ASCII white space (systemctl prints ASCII). `SYSTEMCTL` is `linux_rebooter`'s (one definition: the program the systemd probe
# and the reboot run).
# =============================================================================

from hostkeeper_config.debug_text import debug_str

from hostkeeper_observe.command import MAX_STDOUT, ProcessRunner
from hostkeeper_observe.ports import CommandRunner

from hostkeeper_steps._sys import IoError, join, read_text
from hostkeeper_steps._text import trim, utf8_lossy

from hostkeeper_daemon_maintenance.linux_rebooter import SYSTEMCTL

from hostkeeper_daemon.platform import PlatformKind

comptime PROBE_DEADLINE_MS: UInt64 = 5000
"""How long each probe program may run, in milliseconds."""

comptime TARGET_SUFFIX = ".target"
"""The suffix of a target unit's name."""

comptime OPENRC_SOFTLEVEL = "softlevel"
"""OpenRC's file of the runlevel it is in or changing to, in its run directory."""


def is_system_running() -> List[String]:
    """The arguments that print the system's state."""
    var out = List[String]()
    out.append("is-system-running")
    return out^


def list_jobs() -> List[String]:
    """The arguments that list the queued jobs, one a line: id, unit, type, state."""
    var out = List[String]()
    out.append("list-jobs")
    out.append("--no-legend")
    return out^


def shutdown_targets() -> List[String]:
    """The targets whose start job means the system is going down, without their `.target` suffix."""
    var out = List[String]()
    out.append("reboot")
    out.append("poweroff")
    out.append("halt")
    out.append("kexec")
    return out^


def openrc_down() -> List[String]:
    """The runlevels OpenRC goes down through."""
    var out = List[String]()
    out.append("shutdown")
    out.append("reboot")
    return out^


struct GoingDown(Copyable, Equatable, Movable, Writable):
    """What a probe found."""

    comptime YES: Int = 0
    """The system is going down; `why` is what the probe says."""
    comptime NO: Int = 1
    """It is not; `why` is what the probe read instead."""
    comptime UNKNOWN: Int = 2
    """The probe could not tell; `why` says why."""

    var kind: Int
    """Which of the three this is."""
    var why: String
    """The text of the finding."""

    def __init__(out self, kind: Int, why: String):
        self.kind = kind
        self.why = why.copy()

    @staticmethod
    def yes(why: String) -> Self:
        """The system is going down."""
        return Self(Self.YES, why)

    @staticmethod
    def no(why: String) -> Self:
        """The system is not going down."""
        return Self(Self.NO, why)

    @staticmethod
    def unknown(why: String) -> Self:
        """The probe could not tell."""
        return Self(Self.UNKNOWN, why)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: `Yes("...")`, `No("...")` or `Unknown("...")`."""
        if self.kind == Self.YES:
            writer.write("Yes(", debug_str(self.why), ")")
        elif self.kind == Self.NO:
            writer.write("No(", debug_str(self.why), ")")
        else:
            writer.write("Unknown(", debug_str(self.why), ")")


trait ShutdownProbe(Copyable, Movable, Deinitable):
    """Asks whether the system is going down."""

    def going_down(self) -> GoingDown:
        """What the probe found."""
        ...


struct ProbeText(Copyable, Movable, Writable):
    """Why a probe program did not run: the error type of `Systemd.printed`."""

    var text: String
    """What went wrong."""

    def __init__(out self, text: String):
        self.text = text.copy()

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def _is_blank(byte: UInt8) -> Bool:
    """Whether `byte` is ASCII white space."""
    return byte == 32 or (byte >= 9 and byte <= 13)


def _words(line: String) -> List[String]:
    """The words of `line`, split at ASCII white space (`split_whitespace`)."""
    var out = List[String]()
    var bytes = line.as_bytes()
    var start = -1
    for i in range(len(bytes)):
        if _is_blank(bytes[i]):
            if start >= 0:
                out.append(String(line[byte=start:i]))
                start = -1
        elif start < 0:
            start = i
    if start >= 0:
        out.append(String(line[byte=start : len(bytes)]))
    return out^


def _lines(text: String) -> List[String]:
    """The lines of `text`, as Rust's `str::lines`: cut at each `\\n`, a `\\r` before it dropped, no empty last line after a
    final `\\n`."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        if bytes[i] == UInt8(ord("\n")):
            var end = i
            if end > start and bytes[end - 1] == UInt8(ord("\r")):
                end -= 1
            out.append(String(text[byte=start:end]))
            start = i + 1
    if start < len(bytes):
        out.append(String(text[byte=start : len(bytes)]))
    return out^


def shutdown_job(jobs: String) -> Optional[String]:
    """The shutdown target (by its name less `TARGET_SUFFIX`) whose start job `jobs` lists, if any: a line whose second word is
    one of `shutdown_targets()` with the suffix, and whose third is `start`. The first such line decides."""
    var targets = shutdown_targets()
    var lines = _lines(jobs)
    for i in range(len(lines)):
        var words = _words(lines[i])
        if len(words) < 2:
            continue
        var unit = words[1].copy()
        var suffix = String(TARGET_SUFFIX)
        if not unit.endswith(suffix):
            continue
        var name = String(unit[byte=0 : unit.byte_length() - suffix.byte_length()])
        var known = False
        for t in range(len(targets)):
            if targets[t] == name:
                known = True
        if not known:
            continue
        if len(words) >= 3 and words[2] == "start":
            return Optional[String](name^)
    return Optional[String]()


struct Systemd[R: CommandRunner](ShutdownProbe, Copyable, Movable):
    """The probe of a systemd host."""

    var systemctl: Self.R
    """What runs `systemctl`."""
    var program: String
    """The program the runner is asked to run: `SYSTEMCTL` unless a test names a script of its own (`on_program`)."""

    def __init__(out self, var systemctl: Self.R):
        """The probe over `systemctl`: the runner `is_system_running()` and `list_jobs()` are given to."""
        self.systemctl = systemctl^
        self.program = String(SYSTEMCTL)

    def on_program(var self, program: String) -> Self:
        """This probe asking `program` where it asks `SYSTEMCTL`: how a test runs the probe over a script, not the host's systemd."""
        self.program = program.copy()
        return self^

    def printed(self, args: List[String]) raises ProbeText -> String:
        """What `systemctl` printed to standard output for `args` (lossy UTF-8), its exit status unread."""
        var argv = List[String]()
        argv.append(self.program.copy())
        argv.extend(args.copy())
        var joined = String()
        for i in range(len(args)):
            if i > 0:
                joined += " "
            joined += args[i]
        try:
            var output = self.systemctl.run(argv, PROBE_DEADLINE_MS)
            return utf8_lossy(Span(output.stdout))
        except e:
            raise ProbeText("systemctl " + joined + " did not run: " + String(e))

    def going_down(self) -> GoingDown:
        """Whether the system is stopping: `is-system-running` says `stopping`, or a start job of a shutdown target is queued."""
        var state = String()
        try:
            state = trim(self.printed(is_system_running()))
        except why:
            return GoingDown.unknown(why.text)
        if state == "stopping":
            return GoingDown.yes("the system is stopping")
        try:
            var jobs = self.printed(list_jobs())
            var target = shutdown_job(jobs)
            if target:
                return GoingDown.yes("a start job of the " + target.value() + " target is queued")
            return GoingDown.no("the system is " + state + ", with no shutdown job queued")
        except why:
            return GoingDown.unknown(why.text)


struct Openrc(ShutdownProbe, Copyable, Movable):
    """The probe of an OpenRC host."""

    var softlevel: String
    """OpenRC's file of the runlevel."""

    def __init__(out self, run_dir: String):
        """The probe over OpenRC's run directory `run_dir`."""
        self.softlevel = join(run_dir, OPENRC_SOFTLEVEL)

    def going_down(self) -> GoingDown:
        """The runlevel OpenRC is in or changing to: `shutdown` and `reboot` mean the system is going down."""
        try:
            var level = trim(read_text(self.softlevel))
            var down = openrc_down()
            for i in range(len(down)):
                if down[i] == level:
                    return GoingDown.yes("OpenRC is changing to the runlevel " + level)
            return GoingDown.no("OpenRC's runlevel is " + level)
        except e:
            return GoingDown.unknown(self.softlevel + " cannot be read: " + String(e))


struct Advisory(ShutdownProbe, Copyable, Movable):
    """The probe of a Mac: every SIGTERM counts."""

    def __init__(out self):
        pass

    def going_down(self) -> GoingDown:
        return GoingDown.yes("launchd sent SIGTERM (advisory on a Mac)")


struct PlatformProbe(ShutdownProbe, Copyable, Movable):
    """The probe of a host of one platform: what the Rust `Box<dyn ShutdownProbe>` of `for_platform` is, a closed
    three-case tag, not a port."""

    comptime SYSTEMD: Int = 0
    """The systemd probe."""
    comptime OPENRC: Int = 1
    """The OpenRC probe."""
    comptime ADVISORY: Int = 2
    """The Mac's advisory probe."""

    var kind: Int
    """Which probe this is."""
    var systemd: Optional[Systemd[ProcessRunner]]
    """The probe of `SYSTEMD`."""
    var openrc: Optional[Openrc]
    """The probe of `OPENRC`."""

    def __init__(out self, kind: Int, var systemd: Optional[Systemd[ProcessRunner]], var openrc: Optional[Openrc]):
        self.kind = kind
        self.systemd = systemd^
        self.openrc = openrc^

    def going_down(self) -> GoingDown:
        if self.kind == Self.SYSTEMD:
            return self.systemd.value().going_down()
        if self.kind == Self.OPENRC:
            return self.openrc.value().going_down()
        return Advisory().going_down()


def for_platform(kind: PlatformKind, openrc_run_dir: String) -> PlatformProbe:
    """The probe of a host of `kind`, OpenRC's run directory being `openrc_run_dir`."""
    if kind == PlatformKind.LINUX:
        return PlatformProbe(
            PlatformProbe.SYSTEMD,
            Optional[Systemd[ProcessRunner]](Systemd(ProcessRunner(MAX_STDOUT))),
            Optional[Openrc](),
        )
    if kind == PlatformKind.OPENRC:
        return PlatformProbe(PlatformProbe.OPENRC, Optional[Systemd[ProcessRunner]](), Optional[Openrc](Openrc(openrc_run_dir)))
    return PlatformProbe(PlatformProbe.ADVISORY, Optional[Systemd[ProcessRunner]](), Optional[Openrc]())
