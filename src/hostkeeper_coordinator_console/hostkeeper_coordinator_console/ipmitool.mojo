# =============================================================================
# ipmitool.mojo -- the real BMC tool, `ipmitool`, as a child process (`Ipmitool`), behind the `Tool` port.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/console/ipmitool.rs (decisions D6 and D7 of the console broker's design). The
# program is run as the invocation says, in a process group of its own (so that stopping it stops what it started), with a closed
# environment that holds `IPMI_PASSWORD` and nothing else (the password is in no argument and in no other variable), a pipe for
# its standard input, and its standard output and standard error read by this process. An activating invocation carries the
# escape byte: the arguments start `-e` and the one raw byte (0xff, which no UTF-8 text holds), then the invocation's own.
#
# - `IpmitoolShell` (`open` of `Ipmitool`): a shell session. The first prompt (`PROMPT`) is the session with the BMC open; what was
#   printed before it is dropped. `ask` writes the command and a line feed and answers what is printed up to the next prompt. An
#   output that ends first is `ShellError.ended` with the program's standard error (at most `MAX_ERROR_BYTES` of it, as text
#   with replacement); one that does not reach its prompt by the deadline kills the program and is `ShellError.deadline`.
#   An `ask` of a session that has ended, hit its deadline or been closed is `ShellError.ended` with the standard error kept; nothing
#   is written to the closed program. `close` types `exit`, reads what the program prints until it ends or the deadline, and kills it.
# - `IpmitoolActivation` (`Ipmitool.activate`): Serial over LAN, handed over as raw streams. What is written reaches the host's
#   serial port; `end` kills the program, never typing `exit` (on an activated run it would be a line typed at the host), and
#   answers its standard error.
#
# Differences from the Rust: no thread. The program's pipes are not blocking (komira's `supervisor` sets that), so the wait for a
# prompt is a loop of `wait_readable` and `read_available` against a deadline of the monotonic clock, and the reads of an
# activation answer at once (`NOTHING_YET` for no byte). The bytes a client types are written to the program in pieces of at most
# 4096 bytes (`write_stdin` waits while the pipe is full). The deadline is in nanoseconds of the monotonic clock; a deadline of 0
# is judged at the first look, for the tests. `IpmitoolShell.set_deadline` is the Rust test hook of the same name.
# =============================================================================

from clock import now_ns
from supervisor import ChildSpec, Supervisor

from hostkeeper_steps._text import utf8_lossy

from hostkeeper_console.ipmi import (
    Activation,
    DeviceError,
    Invocation,
    NOTHING_YET,
    PASSWORD_VARIABLE,
    PROMPT,
    Settings,
    Shell,
    ShellError,
    Tool,
    ToolText,
)

comptime MAX_ERROR_BYTES: Int = 64 * 1024
"""The most bytes of the program's standard error kept."""

comptime _WRITE_PIECE: Int = 4096
"""The most bytes handed to one write of an activation's standard input."""

comptime _TICK_MS: Int = 50
"""The longest one wait for output takes: the deadline is looked at again after it."""


def deadline_ns(settings: Settings) -> Int:
    """How long the program may take to reach a prompt: the tool's own retries, each with its timeout, and a margin, in
    nanoseconds (34 seconds with the default settings)."""
    var tries = Int(settings.retries) + 1
    return (Int(settings.timeout_secs) * tries * 8 + 10) * 1_000_000_000


def _spec(program: String, invocation: Invocation) -> ChildSpec:
    """The program as the invocation says: the escape first, when it has one; a closed environment; its own process group."""
    var spec = ChildSpec(program)
    var escape = invocation.escape()
    if escape:
        spec.with_arg(String("-e"))
        var raw = List[UInt8]()
        raw.append(escape.value())
        spec.with_arg(String(unsafe_from_utf8=Span(raw)))
    var args = invocation.args()
    for i in range(len(args)):
        spec.with_arg(args[i])
    var env = List[String]()
    env.append(String(PASSWORD_VARIABLE, "=", invocation.password()))
    spec.set_env(env^)
    spec.set_stdin_pipe()
    spec.set_own_process_group()
    spec.set_default_signals()
    return spec^


def _spawn(program: String, invocation: Invocation, mut sup: Supervisor) -> Bool:
    """Starts the program under `sup` with its pipes not blocking; False when it could not be started."""
    var pid = sup.spawn(_spec(program, invocation))
    if pid <= 0:
        return False
    _ = sup.set_nonblocking(sup.stdout_fd())
    _ = sup.set_nonblocking(sup.stderr_fd())
    return True


def _keep_errors(mut sup: Supervisor, mut kept: List[UInt8]) -> Bool:
    """Reads what the standard error holds now, keeping at most `MAX_ERROR_BYTES`; False at its end."""
    while True:
        var chunk = sup.read_available(sup.stderr_fd())
        if len(chunk.text.as_bytes()) > 0:
            var bytes = chunk.text.as_bytes()
            for i in range(len(bytes)):
                if len(kept) < MAX_ERROR_BYTES:
                    kept.append(bytes[i])
            continue
        return not (chunk.eof or chunk.error)


def _find(haystack: List[UInt8], needle: String) -> Int:
    """The place of `needle` in `haystack`; -1 when it is not there."""
    var n = needle.as_bytes()
    if len(haystack) < len(n):
        return -1
    for i in range(len(haystack) - len(n) + 1):
        var same = True
        for k in range(len(n)):
            if haystack[i + k] != n[k]:
                same = False
                break
        if same:
            return i
    return -1


struct IpmitoolShell(Movable, Shell):
    """A session of `ipmitool`'s shell."""

    var _sup: Supervisor
    var _pending: List[UInt8]
    var _errors: List[UInt8]
    var _deadline_ns: Int
    var _closed: Bool

    def __init__(out self, var sup: Supervisor, deadline_ns: Int):
        self._sup = sup^
        self._pending = List[UInt8]()
        self._errors = List[UInt8]()
        self._deadline_ns = deadline_ns
        self._closed = False

    @staticmethod
    def start(program: String, invocation: Invocation, deadline_ns: Int) raises ShellError -> Self:
        """Starts the program and waits for its first prompt. Raises `ShellError`: it could not be started, gave no prompt in
        time, or ended first."""
        var sup = Supervisor()
        if not _spawn(program, invocation, sup):
            raise ShellError.start()
        var shell = Self(sup^, deadline_ns)
        _ = shell._until_prompt()
        return shell^

    def set_deadline(mut self, deadline_ns: Int):
        """Gives the session's next waits `deadline_ns` (a test's hook)."""
        self._deadline_ns = deadline_ns

    def ask(mut self, command: String) raises ShellError -> String:
        if self._closed:
            raise ShellError.ended(ToolText(utf8_lossy(Span(self._errors))))
        _ = self._sup.write_stdin(String(command, "\n"))
        return self._until_prompt()

    def _until_prompt(mut self) raises ShellError -> String:
        """What the program printed up to its next prompt, which is consumed."""
        var until = Int(now_ns()) + self._deadline_ns
        while True:
            var at = _find(self._pending, String(PROMPT))
            if at >= 0:
                var answer = List[UInt8]()
                for i in range(at):
                    answer.append(self._pending[i])
                var rest = List[UInt8]()
                for i in range(at + len(String(PROMPT).as_bytes()), len(self._pending)):
                    rest.append(self._pending[i])
                self._pending = rest^
                return utf8_lossy(Span(answer))
            _ = _keep_errors(self._sup, self._errors)
            var now = Int(now_ns())
            if now >= until:
                _ = self._sup.terminate(0)
                self._sup.close()
                self._closed = True
                raise ShellError.deadline()
            var wait_ms = min(_TICK_MS, (until - now) // 1_000_000 + 1)
            if self._sup.wait_readable(self._sup.stdout_fd(), wait_ms) <= 0:
                continue
            var chunk = self._sup.read_available(self._sup.stdout_fd())
            var bytes = chunk.text.as_bytes()
            if len(bytes) > 0:
                for i in range(len(bytes)):
                    self._pending.append(bytes[i])
                continue
            if chunk.eof or chunk.error:
                _ = self._sup.wait_exit()
                _ = _keep_errors(self._sup, self._errors)
                self._sup.close()
                self._closed = True
                raise ShellError.ended(ToolText(utf8_lossy(Span(self._errors))))

    def close(mut self):
        """Types `exit`, reads what the program prints until it ends or the deadline, and kills it."""
        if self._closed:
            return
        self._closed = True
        _ = self._sup.write_stdin(String("exit\n"))
        var until = Int(now_ns()) + self._deadline_ns
        while Int(now_ns()) < until:
            _ = _keep_errors(self._sup, self._errors)
            if self._sup.wait_readable(self._sup.stdout_fd(), _TICK_MS) <= 0:
                continue
            var chunk = self._sup.read_available(self._sup.stdout_fd())
            if chunk.eof or chunk.error:
                break
        _ = self._sup.terminate(0)
        self._sup.close()

    def __deinit__(deinit self):
        self.close()


struct IpmitoolActivation(Activation, Movable):
    """An activating run of `ipmitool` handed over as its streams."""

    var _sup: Supervisor
    var _rest: List[UInt8]
    """What the program printed and the caller has not read."""
    var _errors: List[UInt8]
    var _ended: Bool
    var _text: String
    """The program's standard error, once `end` was called."""

    def __init__(out self, var sup: Supervisor):
        self._sup = sup^
        self._rest = List[UInt8]()
        self._errors = List[UInt8]()
        self._ended = False
        self._text = String()

    @staticmethod
    def start(program: String, invocation: Invocation) raises ShellError -> Self:
        """Starts the program, whose streams are read and written at once. Raises `ShellError.START` when it cannot be started."""
        var sup = Supervisor()
        if not _spawn(program, invocation, sup):
            raise ShellError.start()
        return Self(sup^)

    def write_some(mut self, data: Span[UInt8, _]) raises DeviceError -> Int:
        if self._ended:
            raise DeviceError(String("broken pipe"))
        var count = min(len(data), _WRITE_PIECE)
        if count == 0:
            return 0
        var written = self._sup.write_stdin(String(unsafe_from_utf8=data[0:count]))
        if written < 0:
            raise DeviceError(String("broken pipe"))
        return count

    def read_some(mut self, mut dst: List[UInt8], max: Int) raises DeviceError -> Int:
        if max < 1:
            raise DeviceError(String("a read must ask for at least one byte"))
        _ = _keep_errors(self._sup, self._errors)
        if len(self._rest) == 0:
            if self._ended:
                return 0
            var chunk = self._sup.read_available(self._sup.stdout_fd())
            var bytes = chunk.text.as_bytes()
            if len(bytes) == 0:
                if chunk.eof or chunk.error:
                    return 0
                return NOTHING_YET
            for i in range(len(bytes)):
                self._rest.append(bytes[i])
        var taken = min(len(self._rest), max)
        for i in range(taken):
            dst.append(self._rest[i])
        var left = List[UInt8]()
        for i in range(taken, len(self._rest)):
            left.append(self._rest[i])
        self._rest = left^
        return taken

    def end(mut self) -> ToolText:
        if not self._ended:
            self._ended = True
            self._rest = List[UInt8]()
            _ = self._sup.terminate(0)
            _ = _keep_errors(self._sup, self._errors)
            self._sup.close()
            self._text = utf8_lossy(Span(self._errors))
        return ToolText(self._text)

    def __deinit__(deinit self):
        if not self._ended:
            _ = self._sup.terminate(0)
            self._sup.close()


struct Ipmitool(Copyable, Movable, Tool):
    """The tool as the program `ipmitool` at `program`, given `deadline_ns` to reach each prompt."""

    comptime ShellT = IpmitoolShell
    comptime ActivationT = IpmitoolActivation

    var program: String
    var deadline_ns: Int

    def __init__(out self, program: String, deadline_ns: Int):
        self.program = program.copy()
        self.deadline_ns = deadline_ns

    @staticmethod
    def new(program: String, settings: Settings) -> Self:
        """The tool at `program`, its deadline the one the settings' retries and timeout give."""
        return Self(program, deadline_ns(settings))

    def open(self, invocation: Invocation) raises ShellError -> IpmitoolShell:
        return IpmitoolShell.start(self.program, invocation, self.deadline_ns)

    def activate(self, invocation: Invocation) raises ShellError -> IpmitoolActivation:
        return IpmitoolActivation.start(self.program, invocation)
