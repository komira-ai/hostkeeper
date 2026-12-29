# =============================================================================
# launcher_parts.mojo -- the parts of the OpenRC launcher that are decisions on values: what a running group is owed as time
# passes, what a call is checked for, the text of a process's stat and of a step's file, and the capture of a child's output.
# =============================================================================
#
# The port of `Watch`, `unit_file`, `executable`, `Program`, `Proc`, `parse_stat`, `parse_record` and `alive` of
# crates/hostkeeper-openrc/src/launcher.rs, and of its readers (`Readers`, `Shared`), which are a capture here.
#
# Deviations from the Rust: the output of the child is read by the launcher's own loop on non-blocking descriptors (komira's
# `Supervisor`) into two rings, not by a thread for each stream, so the `Capture` holds the two rings and whether each pipe is
# still open; `fs::metadata` (which follows links) is an open of the path for its name alone and an `fstat` of that
# descriptor; a signal is a number (0 for none) where Rust has an enum; a pid of a step's file is read as an unsigned number,
# as Rust reads it, and refused when it does not fit a signed 32-bit number.
# =============================================================================

from libc.at_calls import OpenFlags, at_cwd, openat
from libc.file_calls import fstat
from libc.path_calls import FileKind
from supervisor import Supervisor, SIGKILL, SIGTERM

from hostkeeper_config import debug_str
from hostkeeper_config._text import parse_u64, rfind_byte, slice, tail
from hostkeeper_steps._sys import IoError, sleep_micros
from hostkeeper_steps.capture import Ring
from hostkeeper_steps.launcher import AdditiveCall, Bound, LaunchError, StepCall

comptime STOP_TIMEOUT_SECS: UInt64 = 90
"""How long after a SIGTERM the launcher waits for the process to end, on its clock, before it sends SIGKILL: systemd's
`DefaultTimeoutStopSec=`."""
comptime POLL_MS: UInt64 = 50
"""How often the launcher looks at a running step, and at a process it stops, in real time."""
comptime HOOK = "the hook executable"
"""What the executable of a step or an additive step is, as a refusal names it."""


def _saturating_add(a: UInt64, b: UInt64) -> UInt64:
    """`a` and `b` added; the largest number when the sum does not fit."""
    if a > UInt64.max - b:
        return UInt64.max
    return a + b


struct Watch(Copyable, Movable):
    """What a running process group is owed, as time passes on the clock: not signalled yet (at a second its bound is over, or
    never), sent SIGTERM (at a second SIGKILL follows), or sent SIGKILL (nothing more)."""

    comptime RUNNING: Int = 0
    """Not signalled: at `at` the bound is over (`has_at` false: no bound)."""
    comptime TERM: Int = 1
    """Sent SIGTERM: at `at` SIGKILL follows."""
    comptime KILLED: Int = 2
    """Sent SIGKILL: nothing more to send."""
    var kind: Int
    """Which of the three."""
    var has_at: Bool
    """Whether `at` means anything: false for a `RUNNING` watch with no bound."""
    var at: UInt64
    """The second on the clock the next signal is due."""

    def __init__(out self, kind: Int, has_at: Bool, at: UInt64):
        self.kind = kind
        self.has_at = has_at
        self.at = at

    @staticmethod
    def new(started: UInt64, bound: Bound) -> Watch:
        """The watch of a step that started at second `started`."""
        if bound.is_unbounded:
            return Watch(Watch.RUNNING, False, 0)
        return Watch(Watch.RUNNING, True, _saturating_add(started, bound.secs))

    @staticmethod
    def stopping(now: UInt64) -> Watch:
        """The watch of a process that was sent SIGTERM at second `now`."""
        return Watch(Watch.TERM, True, _saturating_add(now, STOP_TIMEOUT_SECS))

    def due(mut self, now: UInt64) -> Int32:
        """The signal owed at second `now`, 0 for none; it counts as sent."""
        if self.kind == Watch.RUNNING and self.has_at and now >= self.at:
            self.kind = Watch.TERM
            self.has_at = True
            self.at = _saturating_add(now, STOP_TIMEOUT_SECS)
            return SIGTERM
        if self.kind == Watch.TERM and now >= self.at:
            self.kind = Watch.KILLED
            self.has_at = False
            return SIGKILL
        return Int32(0)

    def bounded(self) -> Bool:
        """Whether the bound was reached: the step was sent SIGTERM, and maybe SIGKILL after."""
        return self.kind != Watch.RUNNING


def is_absolute(path: String) -> Bool:
    """Whether `path` starts at the root."""
    return path.byte_length() > 0 and path.as_bytes()[0] == UInt8(ord("/"))


def unit_file(unit: String) raises LaunchError:
    """Nothing when `unit` can be a file name in the steps directory: not empty, no `/`, not starting with `.`."""
    var bytes = unit.as_bytes()
    var bad = len(bytes) == 0 or bytes[0] == UInt8(ord("."))
    for i in range(len(bytes)):
        if bytes[i] == UInt8(ord("/")):
            bad = True
    if bad:
        raise LaunchError.launcher(
            debug_str(unit) + " is not a unit name: it is empty, holds a `/` or starts with `.`"
        )


def executable(path: String) raises LaunchError:
    """Nothing when `path` is a file that can be executed: what is missing, or is not an executable file, is a hook that cannot
    start."""
    var regular = False
    var mode = 0
    try:
        var fd = openat(at_cwd(), path, OpenFlags.PATH)
        var found = fstat(fd.raw())
        regular = found.kind == FileKind.REGULAR
        mode = found.mode
        # The descriptor is used again here: it must stay open until the facts are read.
        _ = fd.raw()
    except e:
        raise LaunchError.no_start(path + ": " + String(IoError.os(Int(e.code))))
    if regular and (mode & 0o111) != 0:
        return
    raise LaunchError.no_start(path + " is not an executable file")


struct Program(Copyable, Movable):
    """One run of a program: what a `StepCall` and an `AdditiveCall` have in common."""

    var unit: String
    """The unit the run is named after."""
    var executable: String
    """The program."""
    var args: List[String]
    """The arguments after it."""
    var params: Optional[String]
    """The params file the arguments name, if any."""
    var bound: Bound
    """How long the run may take."""

    def __init__(
        out self, unit: String, executable: String, var args: List[String], var params: Optional[String], bound: Bound
    ):
        self.unit = unit.copy()
        self.executable = executable.copy()
        self.args = args^
        self.params = params^
        self.bound = bound

    @staticmethod
    def step(call: StepCall) -> Program:
        """`<hook_args...> <step> [<artifact>] [--params <params>]`."""
        var args = call.hook_args.copy()
        args.append(String(call.invocation.step.name()))
        if call.invocation.artifact:
            args.append(call.invocation.artifact.value().copy())
        if call.invocation.params:
            args.append("--params")
            args.append(call.invocation.params.value().copy())
        return Program(call.unit, call.executable, args^, call.invocation.params.copy(), call.bound)

    @staticmethod
    def additive(call: AdditiveCall) -> Program:
        """`<hook_args...> <step> --params <params>`, bounded by the call's bound (unbounded: never ended by the launcher, as a
        drain with no deadline)."""
        var args = call.hook_args.copy()
        args.append(call.step.copy())
        args.append("--params")
        args.append(call.params.copy())
        return Program(call.unit, call.executable, args^, Optional[String](call.params.copy()), call.bound)

    def check(self) raises LaunchError:
        """Nothing when the run can be started: the executable and params file are absolute paths (the process does not run in
        the daemon's directory), the unit can be a file name, and the executable is an executable file."""
        if not is_absolute(self.executable):
            raise LaunchError.launcher(String(HOOK) + " " + debug_str(self.executable) + " is not an absolute path")
        if self.params and not is_absolute(self.params.value()):
            raise LaunchError.launcher(
                "the params file " + debug_str(self.params.value()) + " is not an absolute path"
            )
        unit_file(self.unit)
        executable(self.executable)


struct Proc(Copyable, Movable):
    """What a `/proc/<pid>/stat` says of a process."""

    var state: String
    """Field 3: `R`, `S`, `Z` for a zombie, and so on."""
    var start: UInt64
    """Field 22: when the process started, in clock ticks after the boot."""

    def __init__(out self, state: String, start: UInt64):
        self.state = state.copy()
        self.start = start


def words_of(text: String) -> List[String]:
    """The parts of `text` between white space."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var begin = -1
    for i in range(len(bytes)):
        var b = Int(bytes[i])
        if b == 32 or (b >= 9 and b <= 13):
            if begin >= 0:
                out.append(slice(text, begin, i))
                begin = -1
        elif begin < 0:
            begin = i
    if begin >= 0:
        out.append(tail(text, begin))
    return out^


def parse_stat(text: String) -> Optional[Proc]:
    """The state and start time in the text of a `/proc/<pid>/stat`. The second field, the name of the program, is in
    parentheses and may hold anything, so the fields are counted from the last `)`."""
    var close = rfind_byte(text, ord(")"))
    if close < 0:
        return Optional[Proc]()
    var fields = words_of(tail(text, close + 1))
    # Fields 4 to 21 lie between the state and the start time.
    if len(fields) < 20:
        return Optional[Proc]()
    var start = parse_u64(fields[19])
    if not start:
        return Optional[Proc]()
    return Optional[Proc](Proc(slice(fields[0], 0, 1), start.value()))


struct Record(Copyable, Movable):
    """The process id and start time a step's file holds."""

    var pid: Int32
    """The process id: at least 1."""
    var start: UInt64
    """The start time."""

    def __init__(out self, pid: Int32, start: UInt64):
        self.pid = pid
        self.start = start


def parse_record(text: String) -> Optional[Record]:
    """The process id and start time a step's file holds: `<pid> <start time>` and nothing else."""
    var words = words_of(text)
    if len(words) != 2:
        return Optional[Record]()
    var pid = parse_u64(words[0])
    var start = parse_u64(words[1])
    if not pid or not start or pid.value() == 0 or pid.value() > UInt64(Int32.max):
        return Optional[Record]()
    return Optional[Record](Record(Int32(Int(pid.value())), start.value()))


def alive(found: Optional[Proc], start: UInt64) -> Bool:
    """Whether `found` is the process that started at `start` and has not ended: it exists, was not given the id of another
    process, and is not a zombie."""
    return Bool(found) and found.value().start == start and found.value().state != "Z"


struct Capture(Movable):
    """The two streams of a child, read into two rings by the launcher's loop, and whether each pipe is still open."""

    var out: Ring
    """What the child wrote to its standard output."""
    var err: Ring
    """What the child wrote to its standard error."""
    var out_open: Bool
    """Whether the standard output pipe has not reached its end."""
    var err_open: Bool
    """Whether the standard error pipe has not reached its end."""

    def __init__(out self):
        self.out = Ring()
        self.err = Ring()
        self.out_open = True
        self.err_open = True

    def pump(mut self, mut sup: Supervisor) -> Bool:
        """Reads what both pipes hold now, without waiting. Whether any byte came."""
        var got = False
        while self.out_open:
            var chunk = sup.read_available(sup.stdout_fd())
            if chunk.text.byte_length() > 0:
                self.out.push(chunk.text.as_bytes())
                got = True
                continue
            if chunk.eof or chunk.error:
                self.out_open = False
            break
        while self.err_open:
            var chunk = sup.read_available(sup.stderr_fd())
            if chunk.text.byte_length() > 0:
                self.err.push(chunk.text.as_bytes())
                got = True
                continue
            if chunk.eof or chunk.error:
                self.err_open = False
            break
        return got

    def finished(self) -> Bool:
        """Whether both pipes have reached their end."""
        return not self.out_open and not self.err_open

    def wait(self, sup: Supervisor, ms: Int):
        """Waits at most `ms` milliseconds for a pipe that is open to have something to read; with both at their end, sleeps
        that long."""
        if self.out_open:
            _ = sup.wait_readable(sup.stdout_fd(), ms)
        elif self.err_open:
            _ = sup.wait_readable(sup.stderr_fd(), ms)
        else:
            sleep_micros(UInt32(ms * 1000))
