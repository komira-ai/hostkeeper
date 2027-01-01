# =============================================================================
# launchctl.mojo -- `launchctl` as a port: the command that runs it, its real runner, the reader of `launchctl print` and
# `print-disabled`, and the argument lists of the commands the daemon issues.
# =============================================================================
#
# The port of crates/hostkeeper-launchd/src/launchctl.rs. `Launchctl` runs `launchctl` with arguments and gives what it printed
# and how it ended (`LaunchctlOutput`), or says it could not run it or that it passed its deadline (`LaunchctlError`);
# `LaunchctlProcess` is the real runner, a child process with both streams kept to `OUTPUT_MAX` bytes and a deadline of its own.
# `parse_print` reads the text of `launchctl print system/<label>` into a `JobInfo`: the first line must end ` = {`, lines are read
# to the brace that closes it, only the keys at the job's own level count (a nested block is skipped), and a key the daemon reads
# that is given twice, or a value that is not a number, is refused, never guessed. `print_job` and `bootout_job` are the two
# commands that read or change one job; the others are argument lists (`print_args`, ...), which the unit control and the
# launcher run themselves.
#
# Deviations from the Rust:
# - The runner's child has one variable, `PATH=/usr/bin:/bin:/usr/sbin:/sbin`, where the Rust gives it none: komira reads an empty
#   environment as the parent's own. The streams keep their first `OUTPUT_MAX` bytes, as the Rust's `take`; a child that prints
#   more runs on to its end, its output counted and dropped, where the Rust's reader stops at the cap. The deadline is in
#   milliseconds and kills the child's whole process group.
# - `JobState` is an integer: the word of a state the daemon does not know is `JobInfo.word()`, and `JobInfo.state` is `OTHER`.
# - An error is a struct with a `kind` and the fields of every case (H16's shape); `PrintError` and `StopError` hold the text of
#   what they wrap. `print` is `print_job` and `bootout` is `bootout_job`, which are not names of the language. The listing of
#   `print-disabled` is a `Dict`.
# - Not ported: `LaunchctlProcess.new(...)`'s environment-less spawn (see the first point).
# =============================================================================

from supervisor import ChildSpec, run_with_timeout

from hostkeeper_config.debug_text import debug_str
from hostkeeper_config._text import find_byte, rfind_byte, slice
from hostkeeper_launchd.label import Label
from hostkeeper_observe.command import _why
from hostkeeper_steps._text import is_utf8, trim, utf8_lossy

comptime LAUNCHCTL = "/bin/launchctl"
"""Where the Mac keeps `launchctl`."""
comptime OUTPUT_MAX: Int = 64 * 1024
"""How many bytes of each stream of a `launchctl` run are kept."""
comptime EXIT_NOT_LOADED: Int = 113
"""The exit of `launchctl print` and `kickstart` for a label launchd does not hold."""
comptime NOT_LOADED_TEXT = "Could not find service"
"""What `launchctl` says, in either stream, of a label launchd does not hold."""
comptime _MAX_DEADLINE_MS: UInt64 = 1152921504606846976
comptime _CHILD_PATH = "PATH=/usr/bin:/bin:/usr/sbin:/sbin"


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _debug_code(code: Optional[Int]) -> String:
    """An optional exit code as Rust's `Debug` writes it."""
    if code:
        return "Some(" + String(code.value()) + ")"
    return "None"


struct LaunchctlOutput(Copyable, Movable):
    """What a `launchctl` run printed and how it ended."""

    var code: Optional[Int]
    """The exit code; none when a signal ended it."""
    var stdout: List[UInt8]
    var stderr: List[UInt8]

    def __init__(out self, code: Optional[Int], var stdout: List[UInt8], var stderr: List[UInt8]):
        self.code = code
        self.stdout = stdout^
        self.stderr = stderr^

    @staticmethod
    def success(stdout: String) -> Self:
        """Exit 0 with `stdout`."""
        return Self(Optional[Int](0), _bytes(stdout), List[UInt8]())

    @staticmethod
    def exit(code: Int, stderr: String) -> Self:
        """Exit `code` with `stderr`."""
        return Self(Optional[Int](code), List[UInt8](), _bytes(stderr))

    @staticmethod
    def not_loaded() -> Self:
        """What `launchctl` answers for a label launchd does not hold."""
        return Self.exit(EXIT_NOT_LOADED, String(NOT_LOADED_TEXT) + ": system/x")

    def stdout_text(self) -> String:
        """The standard output as text, ill-formed bytes replaced."""
        return utf8_lossy(Span(self.stdout))

    def stderr_text(self) -> String:
        """The standard error as text, ill-formed bytes replaced."""
        return utf8_lossy(Span(self.stderr))


struct LaunchctlError(Copyable, Equatable, Movable, Writable):
    """Why `launchctl` could not be run to its end."""

    comptime SPAWN: Int = 0
    comptime TIMED_OUT: Int = 1
    var kind: Int
    var args: String
    """The arguments, joined by a space."""
    var why: String

    def __init__(out self, kind: Int, args: String, why: String):
        self.kind = kind
        self.args = args.copy()
        self.why = why.copy()

    @staticmethod
    def spawn(args: String, why: String) -> Self:
        """The program could not be run."""
        return Self(Self.SPAWN, args, why)

    @staticmethod
    def timed_out(args: String) -> Self:
        """The program did not finish within its deadline and was killed."""
        return Self(Self.TIMED_OUT, args, String())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.args == other.args and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.SPAWN:
            writer.write("cannot run launchctl ", self.args, ": ", self.why)
        else:
            writer.write("launchctl ", self.args, " did not finish within its deadline and was killed")


trait Launchctl(Copyable, Deinitable, Movable):
    """Runs `launchctl`. A runner is a handle: its copies are the one runner."""

    def run(self, args: List[String]) raises LaunchctlError -> LaunchctlOutput:
        """Runs `launchctl` with `args` to its end: an `Ok` for any run that ended, whatever its exit."""
        ...


struct LaunchctlProcess(Launchctl, Copyable, Movable):
    """The real runner: a child process with both streams kept to `OUTPUT_MAX` bytes, ended at its deadline."""

    var _program: String
    var _deadline_ms: UInt64

    def __init__(out self, program: String, deadline_ms: UInt64):
        """Runs `program` (an absolute path) as `launchctl`, each run for at most `deadline_ms`."""
        self._program = program.copy()
        self._deadline_ms = deadline_ms

    @staticmethod
    def system(deadline_ms: UInt64) -> Self:
        """The host's `/bin/launchctl`."""
        return Self(LAUNCHCTL, deadline_ms)

    def program(self) -> String:
        """The program this runs."""
        return self._program.copy()

    def run(self, args: List[String]) raises LaunchctlError -> LaunchctlOutput:
        var joined = " ".join(args)
        var spec = ChildSpec(self._program)
        for i in range(len(args)):
            spec.with_arg(args[i])
        var env = List[String]()
        env.append(String(_CHILD_PATH))
        spec.set_env(env^)
        var limit = Int(min(self._deadline_ms, _MAX_DEADLINE_MS))
        var done_code = Optional[Int]()
        var timed_out = False
        var failed = False
        var failure = String()
        var out = List[UInt8]()
        var err = List[UInt8]()
        try:
            var done = run_with_timeout(spec^, limit, OUTPUT_MAX)
            timed_out = done.timed_out
            if done.exit.exit_code >= Int32(0):
                done_code = Optional[Int](Int(done.exit.exit_code))
            out = _bytes(done.stdout)
            err = _bytes(done.stderr)
        except e:
            failed = True
            failure = String(e)
        if failed:
            raise LaunchctlError.spawn(joined, _why(failure))
        if timed_out:
            raise LaunchctlError.timed_out(joined)
        return LaunchctlOutput(done_code, out^, err^)


# ----------------------------------------------------------------------------------------------------------------------
# What `launchctl print` says of a job.
# ----------------------------------------------------------------------------------------------------------------------


@fieldwise_init
struct JobState(Equatable, ImplicitlyCopyable, Movable):
    """The `state` line of a job."""

    var kind: Int

    comptime RUNNING = JobState(0)
    comptime WAITING = JobState(1)
    comptime SPAWN_SCHEDULED = JobState(2)
    comptime SPAWNING = JobState(3)
    """`xpcproxy`: launchd is starting the job's process."""
    comptime NOT_RUNNING = JobState(4)
    """`not running`, or `exited`."""
    comptime OTHER = JobState(5)
    """A word the daemon does not know; `JobInfo.word()` has it."""

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind


def _state_of(word: String) -> JobState:
    if word == "running":
        return JobState.RUNNING
    if word == "waiting":
        return JobState.WAITING
    if word == "spawn scheduled":
        return JobState.SPAWN_SCHEDULED
    if word == "xpcproxy":
        return JobState.SPAWNING
    if word == "not running" or word == "exited":
        return JobState.NOT_RUNNING
    return JobState.OTHER


struct JobInfo(Copyable, Equatable, Movable, Writable):
    """What `launchctl print` says of a loaded job that this daemon reads."""

    var state: JobState
    var pid: Optional[UInt32]
    var last_exit_status: Optional[Int32]
    """The last exit code; none when it never exited or a signal ended it."""
    var last_terminating_signal: Optional[Int32]
    var runs: Optional[UInt32]
    """How many times launchd has started the job."""
    var other_word: String
    """The word of a state that is `JobState.OTHER`."""

    def __init__(
        out self,
        state: JobState,
        pid: Optional[UInt32],
        last_exit_status: Optional[Int32],
        last_terminating_signal: Optional[Int32],
        runs: Optional[UInt32],
        other_word: String = String(),
    ):
        self.state = state
        self.pid = pid.copy()
        self.last_exit_status = last_exit_status.copy()
        self.last_terminating_signal = last_terminating_signal.copy()
        self.runs = runs.copy()
        self.other_word = other_word.copy()

    def word(self) -> String:
        """The state in launchd's words: `running`, `waiting`, `spawn scheduled`, `xpcproxy`, `not running`, or the unknown word."""
        if self.state == JobState.RUNNING:
            return "running"
        if self.state == JobState.WAITING:
            return "waiting"
        if self.state == JobState.SPAWN_SCHEDULED:
            return "spawn scheduled"
        if self.state == JobState.SPAWNING:
            return "xpcproxy"
        if self.state == JobState.NOT_RUNNING:
            return "not running"
        return self.other_word.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.state == other.state
            and Bool(self.pid) == Bool(other.pid)
            and (not self.pid or self.pid.value() == other.pid.value())
            and Bool(self.last_exit_status) == Bool(other.last_exit_status)
            and (not self.last_exit_status or self.last_exit_status.value() == other.last_exit_status.value())
            and Bool(self.last_terminating_signal) == Bool(other.last_terminating_signal)
            and (
                not self.last_terminating_signal
                or self.last_terminating_signal.value() == other.last_terminating_signal.value()
            )
            and Bool(self.runs) == Bool(other.runs)
            and (not self.runs or self.runs.value() == other.runs.value())
            and self.other_word == other.other_word
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("JobInfo { state: ", self.word(), " }")


struct ParseError(Copyable, Equatable, Movable, Writable):
    """Why the text of `launchctl print` could not be read."""

    comptime EMPTY: Int = 0
    comptime NO_HEADER: Int = 1
    comptime TRUNCATED: Int = 2
    comptime NO_STATE: Int = 3
    comptime BAD_VALUE: Int = 4
    comptime DUPLICATE: Int = 5
    var kind: Int
    var key: String
    var value: String

    def __init__(out self, kind: Int, key: String, value: String):
        self.kind = kind
        self.key = key.copy()
        self.value = value.copy()

    @staticmethod
    def empty() -> Self:
        return Self(Self.EMPTY, String(), String())

    @staticmethod
    def no_header() -> Self:
        return Self(Self.NO_HEADER, String(), String())

    @staticmethod
    def truncated() -> Self:
        return Self(Self.TRUNCATED, String(), String())

    @staticmethod
    def no_state() -> Self:
        return Self(Self.NO_STATE, String(), String())

    @staticmethod
    def bad_value(key: String, value: String) -> Self:
        return Self(Self.BAD_VALUE, key, value)

    @staticmethod
    def duplicate(key: String) -> Self:
        return Self(Self.DUPLICATE, key, String())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.key == other.key and self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.EMPTY:
            writer.write("launchctl print wrote nothing")
        elif self.kind == Self.NO_HEADER:
            writer.write("launchctl print did not start with a job header")
        elif self.kind == Self.TRUNCATED:
            writer.write("launchctl print ended before the job's closing brace")
        elif self.kind == Self.NO_STATE:
            writer.write("launchctl print has no state line")
        elif self.kind == Self.BAD_VALUE:
            writer.write(
                "launchctl print has ", debug_str(self.value), " for ", debug_str(self.key), ", which is not a number"
            )
        else:
            writer.write("launchctl print has ", debug_str(self.key), " more than once")


def _is_digit(b: UInt8) -> Bool:
    return b >= UInt8(48) and b <= UInt8(57)


def _parse_magnitude(text: String, mut ok: Bool) -> UInt64:
    """The digits of `text` as a number (no sign); `ok` is False for none, a byte that is no digit, or more than 64 bits."""
    var bytes = text.as_bytes()
    ok = len(bytes) > 0
    var value = UInt64(0)
    for i in range(len(bytes)):
        if not _is_digit(bytes[i]):
            ok = False
            return 0
        var digit = UInt64(Int(bytes[i]) - 48)
        if value > (UInt64.max - digit) // 10:
            ok = False
            return 0
        value = value * 10 + digit
    return value


def _parse_u32(text: String) -> Optional[UInt32]:
    """`text` as Rust's `u32::from_str` reads it: digits, one `+` before them allowed."""
    var digits = text.copy()
    if digits.startswith("+"):
        digits = slice(digits, 1, digits.byte_length())
    var ok = False
    var value = _parse_magnitude(digits, ok)
    if not ok or value > UInt64(UInt32.max):
        return Optional[UInt32]()
    return Optional[UInt32](UInt32(value))


def _parse_i32(text: String) -> Optional[Int32]:
    """`text` as Rust's `i32::from_str` reads it: digits, one `+` or `-` before them allowed."""
    var digits = text.copy()
    var negative = False
    if digits.startswith("+"):
        digits = slice(digits, 1, digits.byte_length())
    elif digits.startswith("-"):
        negative = True
        digits = slice(digits, 1, digits.byte_length())
    var ok = False
    var value = _parse_magnitude(digits, ok)
    if not ok:
        return Optional[Int32]()
    if negative:
        if value > UInt64(2147483648):
            return Optional[Int32]()
        return Optional[Int32](Int32(-Int64(value)))
    if value > UInt64(Int32.max):
        return Optional[Int32]()
    return Optional[Int32](Int32(value))


def _lines(text: String) -> List[String]:
    """The lines of `text` trimmed of white space, blank ones dropped."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var start = 0
    for i in range(len(bytes) + 1):
        if i == len(bytes) or bytes[i] == UInt8(10):
            var line = trim(slice(text, start, i))
            if line.byte_length() > 0:
                out.append(line^)
            start = i + 1
    return out^


def _find(text: String, needle: String) -> Int:
    """The byte index of the first `needle` in `text`, or -1."""
    var at = text.find(needle).or_else(-1)
    return at


def parse_print(text: String) raises ParseError -> JobInfo:
    """Reads the text of `launchctl print system/<label>`."""
    var lines = _lines(text)
    if len(lines) == 0:
        raise ParseError.empty()
    if not lines[0].endswith(" = {"):
        raise ParseError.no_header()
    var depth = 1
    var keys = List[String]()
    var values = List[String]()
    var closed = False
    for i in range(1, len(lines)):
        var line = lines[i].copy()
        if line == "}":
            depth -= 1
            if depth == 0:
                closed = True
                break
        elif line.endswith("{"):
            depth += 1
        elif depth == 1:
            var at = _find(line, " = ")
            if at >= 0:
                keys.append(slice(line, 0, at))
                values.append(slice(line, at + 3, line.byte_length()))
    if not closed:
        raise ParseError.truncated()
    var state = Optional[String]()
    var pid = Optional[UInt32]()
    var exit = Optional[Int32]()
    var signal = Optional[Int32]()
    var runs = Optional[UInt32]()
    var seen_pid = False
    var seen_exit = False
    var seen_signal = False
    var seen_runs = False
    for i in range(len(keys)):
        var key = keys[i].copy()
        var value = values[i].copy()
        if key == "state":
            if state:
                raise ParseError.duplicate(key)
            state = Optional[String](value.copy())
        elif key == "pid":
            if seen_pid:
                raise ParseError.duplicate(key)
            seen_pid = True
            pid = _parse_u32(value)
            if not pid:
                raise ParseError.bad_value(key, value)
        elif key == "last exit code" or key == "last exit status":
            if seen_exit:
                raise ParseError.duplicate(key)
            seen_exit = True
            if value != "(never exited)":
                var colon = find_byte(value, ord(":"))
                var number = value.copy() if colon < 0 else slice(value, 0, colon)
                exit = _parse_i32(number)
                if not exit:
                    raise ParseError.bad_value(key, value)
        elif key == "last terminating signal":
            if seen_signal:
                raise ParseError.duplicate(key)
            seen_signal = True
            var colon = rfind_byte(value, ord(":"))
            var number = value.copy() if colon < 0 else trim(slice(value, colon + 1, value.byte_length()))
            signal = _parse_i32(number)
            if not signal:
                raise ParseError.bad_value(key, value)
        elif key == "runs":
            if seen_runs:
                raise ParseError.duplicate(key)
            seen_runs = True
            runs = _parse_u32(value)
            if not runs:
                raise ParseError.bad_value(key, value)
    if not state:
        raise ParseError.no_state()
    var kind = _state_of(state.value())
    var other = state.value().copy() if kind == JobState.OTHER else String()
    return JobInfo(kind, pid, exit, signal, runs, other)


struct JobStatus(Copyable, Equatable, Movable, Writable):
    """What `launchctl print` says of a label: not loaded, or loaded as `info`."""

    var is_loaded: Bool
    var info: JobInfo

    def __init__(out self, is_loaded: Bool, info: JobInfo):
        self.is_loaded = is_loaded
        self.info = info.copy()

    @staticmethod
    def not_loaded() -> Self:
        return Self(False, JobInfo(JobState.NOT_RUNNING, None, None, None, None))

    @staticmethod
    def loaded(info: JobInfo) -> Self:
        return Self(True, info)

    def __eq__(self, other: Self) -> Bool:
        if self.is_loaded != other.is_loaded:
            return False
        return not self.is_loaded or self.info == other.info

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.is_loaded:
            writer.write("Loaded(", self.info, ")")
        else:
            writer.write("NotLoaded")


struct PrintError(Copyable, Equatable, Movable, Writable):
    """Why `launchctl print` of a label could not be read."""

    comptime LAUNCHCTL: Int = 0
    comptime EXIT: Int = 1
    comptime NOT_UTF8: Int = 2
    comptime PARSE: Int = 3
    var kind: Int
    var message: String

    def __init__(out self, kind: Int, message: String):
        self.kind = kind
        self.message = message.copy()

    @staticmethod
    def exit(code: Optional[Int], stderr: String) -> Self:
        return Self(Self.EXIT, "launchctl print exited with " + _debug_code(code) + ": " + stderr)

    @staticmethod
    def not_utf8() -> Self:
        return Self(Self.NOT_UTF8, "launchctl print wrote output that is not UTF-8")

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


struct StopError(Copyable, Equatable, Movable, Writable):
    """Why a job could not be booted out."""

    comptime PRINT: Int = 0
    comptime BOOTOUT: Int = 1
    comptime LAUNCHCTL: Int = 2
    var kind: Int
    var message: String

    def __init__(out self, kind: Int, message: String):
        self.kind = kind
        self.message = message.copy()

    @staticmethod
    def bootout(code: Optional[Int], stderr: String) -> Self:
        return Self(Self.BOOTOUT, "launchctl bootout exited with " + _debug_code(code) + ": " + stderr)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


# ----------------------------------------------------------------------------------------------------------------------
# The argument lists, and the commands.
# ----------------------------------------------------------------------------------------------------------------------


def _list(a: String, b: String) -> List[String]:
    var out = List[String]()
    out.append(a.copy())
    out.append(b.copy())
    return out^


def print_args(label: Label) -> List[String]:
    """`print system/<label>`."""
    return _list("print", "system/" + label.as_str())


def enable_args(label: Label) -> List[String]:
    """`enable system/<label>`."""
    return _list("enable", "system/" + label.as_str())


def print_disabled_args() -> List[String]:
    """`print-disabled system`."""
    return _list("print-disabled", "system")


def bootstrap_args(plist: String) -> List[String]:
    """`bootstrap system <plist>`."""
    var out = _list("bootstrap", "system")
    out.append(plist.copy())
    return out^


def bootout_args(label: Label) -> List[String]:
    """`bootout system/<label>`."""
    return _list("bootout", "system/" + label.as_str())


def kickstart_args(label: Label) -> List[String]:
    """`kickstart system/<label>`."""
    return _list("kickstart", "system/" + label.as_str())


def parse_disabled(text: String) -> Dict[String, Bool]:
    """Reads the text of `launchctl print-disabled system`: the label of each line `"<label>" => <word>`, disabled when the word is
    `disabled` or `true`, enabled for `enabled` or `false`. Any other line is ignored, and the last line for a label wins."""
    var out = Dict[String, Bool]()
    for raw in text.splitlines():
        var line = trim(String(raw))
        if not line.startswith('"'):
            continue
        var rest = slice(line, 1, line.byte_length())
        var close = find_byte(rest, ord('"'))
        if close < 0:
            continue
        var label = slice(rest, 0, close)
        var word = trim(slice(rest, close + 1, rest.byte_length()))
        if not word.startswith("=>"):
            continue
        word = trim(slice(word, 2, word.byte_length()))
        if word == "disabled" or word == "true":
            out[label] = True
        elif word == "enabled" or word == "false":
            out[label] = False
    return out^


def _not_loaded(output: LaunchctlOutput) -> Bool:
    """Whether the run says launchd does not hold the label: by the exit, or by the words in either stream."""
    if output.code and output.code.value() == EXIT_NOT_LOADED:
        return True
    return NOT_LOADED_TEXT in output.stdout_text() or NOT_LOADED_TEXT in output.stderr_text()


def print_job[L: Launchctl](launchctl: L, label: Label) raises PrintError -> JobStatus:
    """`launchctl print system/<label>`: not loaded, or the job's state."""
    var output = LaunchctlOutput(Optional[Int](), List[UInt8](), List[UInt8]())
    try:
        output = launchctl.run(print_args(label))
    except e:
        raise PrintError(PrintError.LAUNCHCTL, String(e))
    if _not_loaded(output):
        return JobStatus.not_loaded()
    if not output.code or output.code.value() != 0:
        raise PrintError.exit(output.code, output.stderr_text())
    if not is_utf8(Span(output.stdout)):
        raise PrintError.not_utf8()
    try:
        return JobStatus.loaded(parse_print(output.stdout_text()))
    except e:
        raise PrintError(PrintError.PARSE, String(e))


def bootout_job[L: Launchctl](launchctl: L, label: Label) raises StopError:
    """Boots `label` out of the system domain; a label that is not loaded is done. A bootout that fails is judged by a second
    print: the job gone is done, the job still there is the error."""
    var status = JobStatus.not_loaded()
    try:
        status = print_job(launchctl, label)
    except e:
        raise StopError(StopError.PRINT, String(e))
    if not status.is_loaded:
        return
    var output = LaunchctlOutput(Optional[Int](), List[UInt8](), List[UInt8]())
    try:
        output = launchctl.run(bootout_args(label))
    except e:
        raise StopError(StopError.LAUNCHCTL, String(e))
    if output.code and output.code.value() == 0:
        return
    try:
        status = print_job(launchctl, label)
    except e:
        raise StopError(StopError.PRINT, String(e))
    if status.is_loaded:
        raise StopError.bootout(output.code, output.stderr_text())
