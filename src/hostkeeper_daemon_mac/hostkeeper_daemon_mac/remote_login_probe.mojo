# =============================================================================
# remote_login_probe.mojo -- the Remote Login probe: what a Mac's daemon can do of Remote Login, as its first heartbeat after it
# reports.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/remote_login_probe.rs. Once at its start, a Mac's daemon runs, as itself (root under
# launchd, with whatever privacy grants it has, none on a stock Mac), the commands that tell whether it can turn on Remote Login,
# and reports what each said in every heartbeat after (`HeartbeatRequest.remote_login_probe`), where `hk hosts get` shows it. It
# decides nothing: it answered, from the Macs themselves, whether the daemon needs Full Disk Access to turn on sshd
# (docs/design/ssh-through-coordinator.md, section 3, has the results), and it keeps reporting the same steps at each start.
#
# The steps run in this order (`run`); each records the exact exit code, standard output and standard error of its command, or why
# it could not be done:
#
#  1. `systemsetup -getremotelogin`, `launchctl print system/com.openssh.sshd` and a connect to `127.0.0.1:22` that reads the SSH
#     banner: the state before the probe changes anything;
#  2. `systemsetup -setremotelogin on`, then `systemsetup -getremotelogin`: the switch that the build Macs refuse without Full Disk
#     Access;
#  3. `launchctl enable system/com.openssh.sshd`, `launchctl bootstrap system /System/Library/LaunchDaemons/ssh.plist`, `launchctl
#     print system/com.openssh.sshd`, `systemsetup -getremotelogin` and the banner again: the way that turns Remote Login on
#     without it, and whether `systemsetup -getremotelogin` agrees after it;
#  4. the `Include` lines of `/etc/ssh/sshd_config`, `dscl . -read /Groups/com.apple.access_ssh`, whether the privacy database
#     (`/Library/Application Support/com.apple.TCC/TCC.db`) can be opened, its Full Disk Access rows (`sqlite3 -readonly`), and the
#     code signature of the running binary (`codesign -dvv`) and the designated requirement of the installed one (`codesign -dr -`);
#  5. why a Mac may sleep: `pmset -g custom`, `pmset -g`, `pmset -g assertions`, the newest `Sleep` and `Wake` lines of `pmset -g
#     log` that start or end a system sleep (read line by line, never kept whole; the lines of a sleeping Mac's maintenance wakes
#     are left out), and the newest `keep_awake:` lines of the daemon's own standard error log (`DAEMON_ERR_LOG`, what
#     `keep_awake` said at its starts).
#
# Steps 2 and 3 change the host: they may turn Remote Login on, and nothing turns it off again. The steps before them say what the
# host had, so the report shows whether the probe turned it on. A command's output and every other text is cut to `STEP_TEXT` bytes
# from its start; the two log steps keep their newest lines, to `LOG_TEXT` bytes. When the whole probe is still more than
# `PROBE_BUDGET` bytes as JSON, the steps of `SHRINK_FIRST` are cut further, in that order, so it stays within a heartbeat's bound
# (and is the first fact dropped when it does not, `hostkeeper_link.beat.fit`). The probe runs on a thread of its own (`start`), so
# the daemon's start and its heartbeats do not wait for it; a heartbeat carries it once it is done.
#
# Deviations from the Rust:
#   * The programs are one `Launchctl` type `T` for the six of them (as `xcode_clt`'s are) and one `LineTool` `G`; the connect to sshd
#     is a `Connect` of `hostkeeper_observe` (the real `TcpConnect` connects to the IPv4 loopback address alone), so `Places.ssh_port`
#     is a port where the Rust holds a socket address, and the banner step's argv is `connect 127.0.0.1:<port>`.
#   * The real `pmset -g log` (`HostLines`) is run by komira's supervisor and read after it ends, its standard output bounded to
#     `LOG_OUTPUT_MAX` bytes (a log that reaches the bound is the step's error), where the Rust reads line by line without a bound;
#     only the lines of the two kinds the step keeps are held. Its environment is the one variable `PATH` (the Rust gives none).
#   * `is_sleep_wake` and the words of a line are cut at ASCII white space, and the line's own bytes are compared, where the Rust
#     splits at any Unicode white space and slices the text at the 26th byte (which panics inside a character).
#   * A step that reads a file reads it with the host library (`hostkeeper_steps._sys`): the text of its error is its `IoError`'s
#     (`<strerror> (os error <n>)`, as the Rust's), the privacy database is opened without following a link, and a configuration that
#     is not UTF-8 is the step's error `stream did not contain valid UTF-8`.
#   * The kind of host is not an argument of `start`: the caller says whether it is a Mac, as `ProbeSlot` and the thread it starts
#     are `hostkeeper_daemon`'s to start, which holds the platform.
#   * The Rust's `Places.running` is this process's own binary, found by the caller (`Places.host(running)`).
#
# Not ported: nothing.
# =============================================================================

from async_rt.runtime.named_thread import NamedThread, ThreadBody
from std.memory import ArcPointer
from supervisor import ChildSpec, run_with_timeout
from sync import SpinMutex

from hostkeeper_install._text import is_utf8, lines as split_lines, utf8_lossy
from hostkeeper_launchd.launchctl import LAUNCHCTL, Launchctl, LaunchctlProcess
from hostkeeper_link.port_traits import SystemUnixClock, UnixClock
from hostkeeper_link.probe import ProbeStep, RemoteLoginProbe, RemoteLoginProbeSource
from hostkeeper_observe.command import _why
from hostkeeper_observe.health import Connect, Duplex, TcpConnect
from hostkeeper_observe.ports import Deadline
from hostkeeper_observe.url import HealthAddr
from hostkeeper_steps._sys import IoError, open_nofollow, read_file

from hostkeeper_daemon_mac.keep_awake import PMSET
from hostkeeper_daemon_mac.mac import CODESIGN

comptime SYSTEMSETUP = "/usr/sbin/systemsetup"
"""The tool that reads and sets Remote Login."""
comptime DSCL = "/usr/bin/dscl"
"""The tool that reads a directory service record."""
comptime SQLITE3 = "/usr/bin/sqlite3"
"""The tool that reads the privacy database."""
comptime SSHD_SERVICE = "system/com.openssh.sshd"
"""The launchd service of sshd."""
comptime SSHD_PLIST = "/System/Library/LaunchDaemons/ssh.plist"
"""The launchd plist of sshd."""
comptime SSHD_CONFIG = "/etc/ssh/sshd_config"
"""sshd's configuration file."""
comptime ACCESS_SSH_GROUP = "/Groups/com.apple.access_ssh"
"""The directory service record of the group that, when it exists, lists who may log in by SSH."""
comptime TCC_DB = "/Library/Application Support/com.apple.TCC/TCC.db"
"""The system's privacy database."""
comptime FULL_DISK_ACCESS_QUERY = (
    "SELECT client, client_type, auth_value, auth_reason FROM access WHERE service = 'kTCCServiceSystemPolicyAllFiles'"
)
"""The query of the privacy database's Full Disk Access rows."""
comptime INSTALLED_BINARY = "/usr/local/bin/hostkeeper"
"""The installed binary, the one path launchd runs that no update replaces."""
comptime STEP_DEADLINE_MS: UInt64 = 20_000
"""How long one command of the probe may run before it is killed."""
comptime BANNER_DEADLINE_MS: UInt64 = 5_000
"""How long the connect to sshd, and then the read of its banner, may each take."""
comptime BANNER_MAX: Int = 255
"""The most bytes of the banner read."""
comptime STEP_TEXT: Int = 1024
"""The most bytes of a command's output, of an argument and of an error text, cut from the start."""
comptime LOG_TEXT: Int = 3072
"""The most bytes of a log step: its newest lines."""
comptime LOG_DEADLINE_MS: UInt64 = 60_000
"""How long `pmset -g log` may run before it is killed."""
comptime LOG_OUTPUT_MAX: Int = 64 * 1024 * 1024
"""The most bytes of standard output `pmset -g log` is read to; a log that reaches it is the step's error."""
comptime DAEMON_ERR_LOG = "/var/log/hostkeeper/daemon.err.log"
"""The daemon's standard error log, the `StandardErrorPath` of its launchd plist."""
comptime PROBE_BUDGET: Int = 10 * 1024
"""The most bytes of the whole probe as JSON before `SHRINK_FIRST` is cut further."""
comptime SSH_PORT: UInt16 = 22
"""Where sshd listens."""
comptime _LOG_ENV_PATH = "PATH=/usr/bin:/bin:/usr/sbin:/sbin"
comptime _KEEP_AWAKE_MARK = "keep_awake:"
comptime _TIME_LEN = 26


def shrink_first() -> List[String]:
    """The steps cut further, in this order, when the probe is over `PROBE_BUDGET`."""
    var out = List[String]()
    out.append("power_log_sleep_wake")
    out.append("power_assertions")
    out.append("keep_awake_log")
    out.append("sshd_print_after")
    out.append("sshd_print_before")
    out.append("codesign_running")
    return out^


def sleep_wake_events() -> List[String]:
    """The `pmset -g log` events: the word after the line's time. A line of one is kept unless it is a maintenance wake's (a
    `DarkWake`, `Wake Requests` or a sleep due to `'Maintenance Sleep'`)."""
    var out = List[String]()
    out.append("Sleep")
    out.append("Wake")
    out.append("DarkWake")
    return out^


# ----------------------------------------------------------------------------------------------------------------------
# Text: the cuts, the words of a line, the newest lines.
# ----------------------------------------------------------------------------------------------------------------------


def _bytes_text(bytes: Span[UInt8, _]) -> String:
    """The text of `bytes`, which are valid UTF-8 by the caller's cuts."""
    return String(unsafe_from_utf8=bytes)


def cut_to(text: String, max: Int) -> Tuple[String, Bool]:
    """`text` cut to its first `max` bytes at a character boundary, and whether it was cut."""
    var bytes = text.as_bytes()
    if len(bytes) <= max:
        return (text.copy(), False)
    var end = max
    while end > 0 and (Int(bytes[end]) & 0xC0) == 0x80:
        end -= 1
    return (_bytes_text(bytes[:end]), True)


def cut_tail(text: String, max: Int) -> Tuple[String, Bool]:
    """`text` cut to its last `max` bytes at a character boundary, and whether it was cut."""
    var bytes = text.as_bytes()
    if len(bytes) <= max:
        return (text.copy(), False)
    var start = len(bytes) - max
    while start < len(bytes) and (Int(bytes[start]) & 0xC0) == 0x80:
        start += 1
    return (_bytes_text(bytes[start:]), True)


def cut(text: String) -> Tuple[String, Bool]:
    """`text` cut to `STEP_TEXT` bytes at a character boundary, and whether it was cut."""
    return cut_to(text, STEP_TEXT)


def _is_blank(b: UInt8) -> Bool:
    return b == 32 or (b >= 9 and b <= 13)


def _words(bytes: Span[UInt8, _]) -> List[String]:
    """The words of `bytes`, split at ASCII white space."""
    var out = List[String]()
    var at = 0
    while at < len(bytes):
        while at < len(bytes) and _is_blank(bytes[at]):
            at += 1
        var start = at
        while at < len(bytes) and not _is_blank(bytes[at]):
            at += 1
        if at > start:
            out.append(_bytes_text(bytes[start:at]))
    return out^


def is_sleep_wake(line: String) -> Bool:
    """Whether `line` of `pmset -g log` is a sleep or wake event: after its time (`2026-11-16 04:57:12 -0800`), the word is one of
    `sleep_wake_events()`."""
    var bytes = line.as_bytes()
    if len(bytes) <= _TIME_LEN or bytes[4] != 45 or bytes[10] != 32 or bytes[19] != 32:
        return False
    var words = _words(bytes[_TIME_LEN:])
    if len(words) == 0:
        return False
    var events = sleep_wake_events()
    for i in range(len(events)):
        if words[0] == events[i]:
            return True
    return False


def _is_maintenance(event: String) -> Bool:
    """Whether `event`, the text after the time of a sleep or wake line, belongs to a maintenance wake of a Mac that is asleep, and
    not to the start or the end of its sleep: a `DarkWake`, a `Wake Requests` line (the wakes the system has scheduled) and a sleep
    `due to 'Maintenance Sleep'` (the return to sleep after a dark wake). A sleeping Mac writes these every few minutes, so over a
    night they would push the line that says why it went to sleep out of `LOG_TEXT`."""
    var words = _words(event.as_bytes())
    if len(words) == 0:
        return False
    if words[0] == "DarkWake":
        return True
    if words[0] == "Wake":
        return len(words) > 1 and words[1] == "Requests"
    if words[0] == "Sleep":
        return "due to 'Maintenance Sleep'" in event
    return False


def wants_log_line(line: String) -> Bool:
    """Whether the step of the power log keeps `line`: a sleep or wake event that is not a maintenance wake's."""
    if not is_sleep_wake(line):
        return False
    return not _is_maintenance(_bytes_text(line.as_bytes()[_TIME_LEN:]))


def newest(lines: List[String], max: Int) -> Tuple[String, Bool]:
    """The newest of `lines` whose bytes, each with its line end, are at most `max` in all, oldest first, each with its runs of
    blanks made one space; and whether any was left out."""
    var kept = List[String]()
    var total = 0
    var at = len(lines)
    while at > 0:
        at -= 1
        var line = String(" ").join(_words(lines[at].as_bytes()))
        if total + line.byte_length() + 1 > max:
            break
        total += line.byte_length() + 1
        kept.append(line^)
    var left_out = len(kept) < len(lines)
    var out = String()
    var k = len(kept)
    while k > 0:
        k -= 1
        out += kept[k]
        if k > 0:
            out += "\n"
    return (out^, left_out)


def within_budget(var probe: RemoteLoginProbe) -> RemoteLoginProbe:
    """`probe`, with the standard output of the steps of `shrink_first()` cut further, in that order, while it is more than
    `PROBE_BUDGET` bytes as JSON: a log step keeps its end (its newest lines), any other its start."""
    var order = shrink_first()
    for n in range(len(order)):
        var size = probe.to_json().byte_length()
        var over = 0
        if size > PROBE_BUDGET:
            over = size - PROBE_BUDGET
        if over == 0:
            break
        var name = order[n]
        for i in range(len(probe.steps)):
            if probe.steps[i].name != name:
                continue
            var keep = 0
            if probe.steps[i].stdout.byte_length() > over:
                keep = probe.steps[i].stdout.byte_length() - over
            var cut_now: Tuple[String, Bool]
            if name.endswith("_log") or "_log_" in name:
                cut_now = cut_tail(probe.steps[i].stdout, keep)
            else:
                cut_now = cut_to(probe.steps[i].stdout, keep)
            probe.steps[i].stdout = cut_now[0].copy()
            probe.steps[i].truncated = probe.steps[i].truncated or cut_now[1]
    return probe^


# ----------------------------------------------------------------------------------------------------------------------
# The programs and the places.
# ----------------------------------------------------------------------------------------------------------------------


trait LineTool(Copyable, Deinitable, Movable):
    """A program whose standard output is read line by line, never kept whole: for a long log (`pmset -g log`) of which only some
    lines matter."""

    def run_lines(self, args: List[String], mut lines: List[String]) raises String -> Optional[Int]:
        """Runs the program with `args`, appends each line of its standard output that `wants_log_line` keeps to `lines`
        (the line end dropped, bytes that are not UTF-8 replaced), and gives its exit code: none when it was ended by a signal.
        The error is why it could not be started, or was killed at its deadline."""
        ...


struct HostLines(LineTool, Copyable, Movable):
    """The real `LineTool`: `program`, killed when it runs past its deadline, its standard output read to `LOG_OUTPUT_MAX` bytes."""

    var _program: String
    var _deadline_ms: UInt64
    var _output_max: Int

    def __init__(out self, program: String, deadline_ms: UInt64):
        self._program = program.copy()
        self._deadline_ms = deadline_ms
        self._output_max = LOG_OUTPUT_MAX

    @staticmethod
    def bounded(program: String, deadline_ms: UInt64, output_max: Int) -> Self:
        """`program`, its standard output read to `output_max` bytes instead of `LOG_OUTPUT_MAX`."""
        var made = Self(program, deadline_ms)
        made._output_max = output_max
        return made^

    def program(self) -> String:
        """The program this runs."""
        return self._program.copy()

    def run_lines(self, args: List[String], mut lines: List[String]) raises String -> Optional[Int]:
        var spec = ChildSpec(self._program)
        for i in range(len(args)):
            spec.with_arg(args[i])
        var env = List[String]()
        env.append(String(_LOG_ENV_PATH))
        spec.set_env(env^)
        var failed = False
        var failure = String()
        var timed_out = False
        var code = Optional[Int]()
        var text = String()
        var full = False
        try:
            var done = run_with_timeout(spec^, Int(self._deadline_ms), self._output_max)
            timed_out = done.timed_out
            if done.exit.exit_code >= Int32(0):
                code = Optional[Int](Int(done.exit.exit_code))
            full = done.stdout_cut()
            text = utf8_lossy(done.stdout.as_bytes())
        except e:
            failed = True
            failure = String(e)
        if failed:
            raise _why(failure)
        if timed_out:
            raise "killed after " + String(self._deadline_ms // 1000) + " seconds"
        if full:
            raise "the output was longer than " + String(self._output_max) + " bytes"
        var all = split_lines(text)
        for i in range(len(all)):
            if wants_log_line(all[i]):
                lines.append(all[i].copy())
        return code


struct Tools[T: Launchctl, G: LineTool](Copyable, Movable):
    """The programs the probe runs, one port each: the six whose output is kept to its first 64 KiB, and `pmset -g log`, read by
    line."""

    var systemsetup: Self.T
    var launchctl: Self.T
    var dscl: Self.T
    var sqlite3: Self.T
    var codesign: Self.T
    var pmset: Self.T
    var pmset_log: Self.G

    def __init__(
        out self,
        var systemsetup: Self.T,
        var launchctl: Self.T,
        var dscl: Self.T,
        var sqlite3: Self.T,
        var codesign: Self.T,
        var pmset: Self.T,
        var pmset_log: Self.G,
    ):
        self.systemsetup = systemsetup^
        self.launchctl = launchctl^
        self.dscl = dscl^
        self.sqlite3 = sqlite3^
        self.codesign = codesign^
        self.pmset = pmset^
        self.pmset_log = pmset_log^


comptime HostTools = Tools[LaunchctlProcess, HostLines]


def host_tools() -> HostTools:
    """The host's own programs, each bounded by `STEP_DEADLINE_MS` (`pmset -g log` by `LOG_DEADLINE_MS`)."""
    return HostTools(
        LaunchctlProcess(SYSTEMSETUP, STEP_DEADLINE_MS),
        LaunchctlProcess(LAUNCHCTL, STEP_DEADLINE_MS),
        LaunchctlProcess(DSCL, STEP_DEADLINE_MS),
        LaunchctlProcess(SQLITE3, STEP_DEADLINE_MS),
        LaunchctlProcess(CODESIGN, STEP_DEADLINE_MS),
        LaunchctlProcess(PMSET, STEP_DEADLINE_MS),
        HostLines(PMSET, LOG_DEADLINE_MS),
    )


struct Places(Copyable, Equatable, Movable):
    """What the probe reads besides the programs it runs."""

    var ssh_port: UInt16
    """Where sshd listens, on the IPv4 loopback address."""
    var banner_deadline_ms: UInt64
    """How long the connect, and then the read of the banner, may each take."""
    var sshd_config: String
    """sshd's configuration file."""
    var tcc_db: String
    """The privacy database."""
    var running: String
    """The binary that runs the daemon."""
    var installed: String
    """The installed binary."""
    var daemon_log: String
    """The daemon's standard error log."""

    def __init__(
        out self,
        ssh_port: UInt16,
        banner_deadline_ms: UInt64,
        sshd_config: String,
        tcc_db: String,
        running: String,
        installed: String,
        daemon_log: String,
    ):
        self.ssh_port = ssh_port
        self.banner_deadline_ms = banner_deadline_ms
        self.sshd_config = sshd_config.copy()
        self.tcc_db = tcc_db.copy()
        self.running = running.copy()
        self.installed = installed.copy()
        self.daemon_log = daemon_log.copy()

    @staticmethod
    def host(running: String) -> Self:
        """The host's: `127.0.0.1:22`, `SSHD_CONFIG`, `TCC_DB`, `running` (this process's own binary: an empty path, which
        `codesign` then refuses, when it cannot be known), `INSTALLED_BINARY` and `DAEMON_ERR_LOG`."""
        return Self(
            SSH_PORT,
            BANNER_DEADLINE_MS,
            String(SSHD_CONFIG),
            String(TCC_DB),
            running,
            String(INSTALLED_BINARY),
            String(DAEMON_ERR_LOG),
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.ssh_port == other.ssh_port
            and self.banner_deadline_ms == other.banner_deadline_ms
            and self.sshd_config == other.sshd_config
            and self.tcc_db == other.tcc_db
            and self.running == other.running
            and self.installed == other.installed
            and self.daemon_log == other.daemon_log
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


# ----------------------------------------------------------------------------------------------------------------------
# The steps.
# ----------------------------------------------------------------------------------------------------------------------


def _step(name: String, argv: List[String]) -> ProbeStep:
    """A step of nothing but `argv`, each argument cut to `STEP_TEXT`."""
    var cut_argv = List[String]()
    for i in range(len(argv)):
        cut_argv.append(cut(argv[i])[0].copy())
    return ProbeStep(name, cut_argv^)


def _command[T: Launchctl](name: String, tool: T, program: String, args: List[String]) -> ProbeStep:
    """The step `name` that runs `program` with `args` through `tool`."""
    var argv = List[String]()
    argv.append(program.copy())
    for i in range(len(args)):
        argv.append(args[i].copy())
    var step = _step(name, argv^)
    try:
        var output = tool.run(args)
        var out = cut(utf8_lossy(Span(output.stdout)))
        var err = cut(utf8_lossy(Span(output.stderr)))
        step.exit_code = output.code
        step.stdout = out[0].copy()
        step.stderr = err[0].copy()
        step.truncated = out[1] or err[1]
    except e:
        step.error = cut(String(e))[0].copy()
    return step^


def _args(*words: String) -> List[String]:
    var out = List[String]()
    for word in words:
        out.append(word)
    return out^


def _pmset[T: Launchctl](name: String, tool: T, args: List[String]) -> ProbeStep:
    """The step `name` that runs `pmset` with `args`."""
    return _command(name, tool, String(PMSET), args)


def _sleep_wake_log[G: LineTool](name: String, tool: G) -> ProbeStep:
    """The step `name` that runs `pmset -g log` and keeps its newest sleep and wake lines that are not a maintenance wake's
    (`wants_log_line`, `newest`) to `LOG_TEXT` bytes."""
    var args = _args("-g", "log")
    var step = _step(name, _args(PMSET, "-g", "log"))
    var kept = List[String]()
    try:
        var code = tool.run_lines(args, kept)
        var chosen = List[String]()
        for i in range(len(kept)):
            if wants_log_line(kept[i]):
                chosen.append(kept[i].copy())
        var newest_lines = newest(chosen, LOG_TEXT)
        step.exit_code = code
        step.stdout = newest_lines[0].copy()
        step.truncated = newest_lines[1]
    except e:
        step.error = cut(String(e))[0].copy()
    return step^


def _read_text(path: String) raises IoError -> String:
    """The text of the file `path`; a file that is not UTF-8 is an error."""
    var bytes = read_file(path)
    if not is_utf8(Span(bytes)):
        raise IoError.own(IoError.INVALID_DATA, "stream did not contain valid UTF-8")
    return utf8_lossy(Span(bytes))


def _keep_awake_log(name: String, path: String) -> ProbeStep:
    """The step `name` that reads the daemon's log at `path` and keeps its newest `keep_awake:` lines (`newest`) to `STEP_TEXT`
    bytes."""
    var step = _step(name, _args("read", path))
    try:
        var text = utf8_lossy(Span(read_file(path)))
        var kept = List[String]()
        var all = split_lines(text)
        for i in range(len(all)):
            if _KEEP_AWAKE_MARK in all[i]:
                kept.append(all[i].copy())
        var newest_lines = newest(kept, STEP_TEXT)
        step.stdout = newest_lines[0].copy()
        step.truncated = newest_lines[1]
    except e:
        step.error = cut(String(e))[0].copy()
    return step^


def _is_include(line: String) -> Bool:
    """Whether `line`, its leading blanks dropped, starts with `include` in any case."""
    var bytes = line.as_bytes()
    var at = 0
    while at < len(bytes) and _is_blank(bytes[at]):
        at += 1
    if len(bytes) - at < 7:
        return False
    var word = String("include")
    var expected = word.as_bytes()
    for i in range(7):
        var b = bytes[at + i]
        if b >= 65 and b <= 90:
            b += 32
        if b != expected[i]:
            return False
    return True


def _include_lines(name: String, path: String) -> ProbeStep:
    """The step `name` that reads `path` and keeps its `Include` lines (any case, leading space dropped), one per line; none when
    it has none."""
    var step = _step(name, _args("read", path))
    try:
        var text = _read_text(path)
        var kept = List[String]()
        var all = split_lines(text)
        for i in range(len(all)):
            if _is_include(all[i]):
                var bytes = all[i].as_bytes()
                var at = 0
                while at < len(bytes) and _is_blank(bytes[at]):
                    at += 1
                kept.append(_bytes_text(bytes[at:]))
        var cut_text = cut(String("\n").join(kept))
        step.stdout = cut_text[0].copy()
        step.truncated = cut_text[1]
    except e:
        step.error = cut(String(e))[0].copy()
    return step^


def _opens(name: String, path: String) -> ProbeStep:
    """The step `name` that opens `path` for reading: `readable`, or why it cannot be opened."""
    var step = _step(name, _args("open", path))
    try:
        _ = open_nofollow(path, True)
        step.stdout = String("readable")
    except e:
        step.error = cut(String(e))[0].copy()
    return step^


def _banner[C: Connect](name: String, port: UInt16, deadline_ms: UInt64, connect: C) -> ProbeStep:
    """The step `name` that connects to sshd at `port` and reads what sshd writes first, its banner, at most `BANNER_MAX` bytes
    in one read; the connect and the read are each bounded by `deadline_ms`."""
    var addr = HealthAddr(False, port)
    var step = _step(name, _args("connect", String(addr)))
    try:
        var stream = connect.connect(addr, Deadline(deadline_ms, deadline_ms))
        var buf = List[UInt8]()
        _ = stream.read(buf, BANNER_MAX)
        step.stdout = utf8_lossy(Span(buf))
    except e:
        step.error = cut(String(e))[0].copy()
    return step^


def run[
    T: Launchctl, G: LineTool, C: Connect, K: UnixClock
](tools: Tools[T, G], places: Places, connect: C, clock: K) -> RemoteLoginProbe:
    """Runs every step of the probe, in order, and returns what each said; the probe starts at `clock`'s time."""
    var started_unix = clock.unix_secs()
    var get = _args("-getremotelogin")
    var print = _args("print", SSHD_SERVICE)
    var steps = List[ProbeStep]()
    steps.append(_command("remote_login_get_before", tools.systemsetup.copy(), String(SYSTEMSETUP), get))
    steps.append(_command("sshd_print_before", tools.launchctl.copy(), String(LAUNCHCTL), print))
    steps.append(_banner("ssh_banner_before", places.ssh_port, places.banner_deadline_ms, connect.copy()))
    steps.append(
        _command("remote_login_set_on", tools.systemsetup.copy(), String(SYSTEMSETUP), _args("-setremotelogin", "on"))
    )
    steps.append(_command("remote_login_get_after_set", tools.systemsetup.copy(), String(SYSTEMSETUP), get))
    steps.append(_command("sshd_enable", tools.launchctl.copy(), String(LAUNCHCTL), _args("enable", SSHD_SERVICE)))
    steps.append(
        _command(
            "sshd_bootstrap", tools.launchctl.copy(), String(LAUNCHCTL), _args("bootstrap", "system", SSHD_PLIST)
        )
    )
    steps.append(_command("sshd_print_after", tools.launchctl.copy(), String(LAUNCHCTL), print))
    steps.append(_command("remote_login_get_after", tools.systemsetup.copy(), String(SYSTEMSETUP), get))
    steps.append(_banner("ssh_banner_after", places.ssh_port, places.banner_deadline_ms, connect.copy()))
    steps.append(_include_lines("sshd_config_include", places.sshd_config))
    steps.append(_command("access_ssh_group", tools.dscl.copy(), String(DSCL), _args(".", "-read", ACCESS_SSH_GROUP)))
    steps.append(_opens("tcc_db_open", places.tcc_db))
    steps.append(
        _command(
            "tcc_full_disk_access",
            tools.sqlite3.copy(),
            String(SQLITE3),
            _args("-readonly", places.tcc_db, FULL_DISK_ACCESS_QUERY),
        )
    )
    steps.append(_command("codesign_running", tools.codesign.copy(), String(CODESIGN), _args("-dvv", places.running)))
    steps.append(
        _command(
            "codesign_installed_requirement",
            tools.codesign.copy(),
            String(CODESIGN),
            _args("-dr", "-", places.installed),
        )
    )
    steps.append(_pmset("power_custom", tools.pmset.copy(), _args("-g", "custom")))
    steps.append(_pmset("power_settings", tools.pmset.copy(), _args("-g")))
    steps.append(_pmset("power_assertions", tools.pmset.copy(), _args("-g", "assertions")))
    steps.append(_sleep_wake_log("power_log_sleep_wake", tools.pmset_log.copy()))
    steps.append(_keep_awake_log("keep_awake_log", places.daemon_log))
    return within_budget(RemoteLoginProbe(started_unix, steps^))


# ----------------------------------------------------------------------------------------------------------------------
# The slot and the thread.
# ----------------------------------------------------------------------------------------------------------------------


struct _SlotState(Movable):
    var lock: SpinMutex
    var probe: Optional[RemoteLoginProbe]

    def __init__(out self):
        self.lock = SpinMutex()
        self.probe = None


struct ProbeSlot(RemoteLoginProbeSource, Copyable, Movable):
    """Where the probe's result is kept for the heartbeats: empty until the probe is done. A handle: its copies are one slot."""

    var _state: ArcPointer[_SlotState]

    def __init__(out self):
        self._state = ArcPointer[_SlotState](_SlotState())

    def put(self, var probe: RemoteLoginProbe):
        """Keeps `probe`; a slot that holds one keeps the first."""
        self._state[].lock.lock()
        if not self._state[].probe:
            self._state[].probe = Optional[RemoteLoginProbe](probe^)
        self._state[].lock.unlock()

    def remote_login_probe(self) -> Optional[RemoteLoginProbe]:
        self._state[].lock.lock()
        var probe = self._state[].probe.copy()
        self._state[].lock.unlock()
        return probe^


struct _ProbeBody[T: Launchctl, G: LineTool, C: Connect, K: UnixClock](ThreadBody, Movable):
    """The thread that runs the probe and puts its result in the slot."""

    var tools: Tools[Self.T, Self.G]
    var places: Places
    var connect: Self.C
    var clock: Self.K
    var slot: ProbeSlot

    def __init__(
        out self, var tools: Tools[Self.T, Self.G], var places: Places, var connect: Self.C, var clock: Self.K, slot: ProbeSlot
    ):
        self.tools = tools^
        self.places = places^
        self.connect = connect^
        self.clock = clock^
        self.slot = slot.copy()

    def run(mut self) raises:
        self.slot.put(run(self.tools, self.places, self.connect.copy(), self.clock.copy()))


comptime _PROBE_THREAD = "hk-rlprobe"
"""The name of the thread that runs the probe (at most 15 bytes)."""


struct Started[T: Launchctl, G: LineTool, C: Connect, K: UnixClock](Movable):
    """A probe started on a thread of its own, and the slot its result is put in."""

    var slot: ProbeSlot
    """The slot: empty until the probe is done."""
    var _thread: NamedThread[_ProbeBody[Self.T, Self.G, Self.C, Self.K]]

    def __init__(out self, slot: ProbeSlot, var thread: NamedThread[_ProbeBody[Self.T, Self.G, Self.C, Self.K]]):
        self.slot = slot.copy()
        self._thread = thread^

    def join(deinit self) raises:
        """Waits for the probe to end."""
        _ = self._thread.join()


def start[
    T: Launchctl, G: LineTool, C: Connect, K: UnixClock
](
    mac: Bool, var tools: Tools[T, G], var places: Places, var connect: C, var clock: K
) raises -> Optional[Started[T, G, C, K]]:
    """On a Mac (`mac`), starts the probe on a thread of its own and returns the slot its result is put in, with the thread; on
    any other host, runs nothing and returns none. A `Started` dropped without `join` leaves the thread to run on."""
    if not mac:
        return Optional[Started[T, G, C, K]]()
    var slot = ProbeSlot()
    var body = _ProbeBody[T, G, C, K](tools^, places^, connect^, clock^, slot)
    var thread = NamedThread[_ProbeBody[T, G, C, K]](String(_PROBE_THREAD), body^)
    return Optional[Started[T, G, C, K]](Started[T, G, C, K](slot, thread^))


def at_host_start(mac: Bool, running: String) raises -> Optional[ProbeSlot]:
    """`start` on the host's own programs and places (`host_tools`, `Places.host(...)`): the source the heartbeat loop reads, none on any
    host but a Mac. The probe's thread is left to run on."""
    var started = start(mac, host_tools(), Places.host(running), TcpConnect(), SystemUnixClock())
    if not started:
        return Optional[ProbeSlot]()
    return Optional[ProbeSlot](started.take().slot.copy())
