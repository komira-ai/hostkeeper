# =============================================================================
# stdin_process.mojo -- the runner of a program whose standard input is a pipe: the `StdinRun` port, its real runner, `run_ok` and
# the scripted fake.
# =============================================================================
#
# The port of crates/hostkeeper-launchd/src/stdin_process.rs (and `FakeStdinRun`, `StdinCall` of fake.rs). `LaunchctlProcess` gives
# its child no input. A program that reads a password there (`softwareupdate --stdinpass`) is run by `StdinProcess` instead: the
# bytes it is given are written to the child's standard input, which is then closed. They are never in the child's arguments or its
# environment, and no error of this module holds them, the arguments or what the child wrote: an error names the step its caller
# gave and, for a run that ended, the exit code alone. A call a `StdinCall` records writes the length of its input, not the input.
#
# Deviations from the Rust:
#   * The child's environment is the one variable `PATH=/usr/bin:/bin:/usr/sbin:/sbin`, where the Rust gives none (komira reads an
#     empty environment as the parent's). The child leads a process group of its own, which a deadline kills whole.
#   * The input is written by the caller's own thread, before the output is read, where the Rust writes it on a thread of its own: a
#     child that does not read its input and does not end holds the write once the input is past what a pipe holds (64 KiB; the
#     inputs of the daemon are a password). A child that ends without reading it ends the write.
#   * The streams keep their first `OUTPUT_MAX` bytes; a child that prints more runs on to its end, its output counted and dropped.
#   * `StdinError` is a struct with a `kind` and the fields of every case. The deadline is in milliseconds.
#   * `FakeStdinRun` and `StdinCall` are here, not in `testing`; `FakeStdinRun.then_error` queues an error answer.
# =============================================================================

from clock import now_ns
from std.memory import ArcPointer
from supervisor import ChildSpec, Supervisor
from supervisor.proc_ffi import SIGKILL, proc_kill_group, proc_read_avail, proc_set_nonblocking, proc_wait_readable
from sync import SpinMutex

from hostkeeper_launchd.launchctl import OUTPUT_MAX, LaunchctlOutput
from hostkeeper_observe.command import _why

comptime _CHILD_PATH = "PATH=/usr/bin:/bin:/usr/sbin:/sbin"
comptime _CHUNK: Int = 65536
comptime _TICK_MS: Int = 5
comptime _LAST_READS: Int = 64
comptime _MAX_DEADLINE_MS: UInt64 = 1152921504606846976


struct StdinError(Copyable, Equatable, Movable, Writable):
    """Why a run gave no output, or, from `run_ok`, did not succeed. Each value names the step and nothing the step was given or
    wrote."""

    comptime SPAWN: Int = 0
    """The program could not be started."""
    comptime TIMED_OUT: Int = 1
    """The program had not ended by its deadline; it was killed."""
    comptime EXIT: Int = 2
    """The program exited with a code other than 0."""
    comptime NO_EXIT_CODE: Int = 3
    """A signal ended the program, or its end could not be read."""
    var kind: Int
    var step: String
    var why: String
    """`SPAWN`: the system's reason."""
    var code: Int
    """`EXIT`: the code."""

    def __init__(out self, kind: Int, step: String, why: String, code: Int):
        self.kind = kind
        self.step = step.copy()
        self.why = why.copy()
        self.code = code

    @staticmethod
    def spawn(step: String, why: String) -> Self:
        return Self(Self.SPAWN, step, why, 0)

    @staticmethod
    def timed_out(step: String) -> Self:
        return Self(Self.TIMED_OUT, step, String(), 0)

    @staticmethod
    def exit(step: String, code: Int) -> Self:
        return Self(Self.EXIT, step, String(), code)

    @staticmethod
    def no_exit_code(step: String) -> Self:
        return Self(Self.NO_EXIT_CODE, step, String(), 0)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind and self.step == other.step and self.why == other.why and self.code == other.code
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.SPAWN:
            writer.write(self.step, ": the program could not be started: ", self.why)
        elif self.kind == Self.TIMED_OUT:
            writer.write(self.step, ": the program did not finish within its deadline and was killed")
        elif self.kind == Self.EXIT:
            writer.write(self.step, ": the program exited with code ", self.code)
        else:
            writer.write(self.step, ": the program ended without an exit code")


trait StdinRun(Copyable, Deinitable, Movable):
    """One run of a program with bytes on its standard input. A runner is a handle: its copies are the one runner."""

    def run(self, step: String, args: List[String], input: List[UInt8]) raises StdinError -> LaunchctlOutput:
        """Runs the program with `args`, writes `input` to its standard input and closes it, and returns how the program ended.
        `step` names the run in an error. A run that ended is an answer, whatever its exit code; `spawn` and `timed_out` are the
        errors."""
        ...


def run_ok[
    R: StdinRun
](runner: R, step: String, args: List[String], input: List[UInt8]) raises StdinError -> LaunchctlOutput:
    """`StdinRun.run(...)`, with an exit code other than 0 an error: `StdinError.exit` with the code, or `no_exit_code`. The standard
    error of a failed run is not in the error."""
    var output = runner.run(step, args, input)
    if not output.code:
        raise StdinError.no_exit_code(step)
    if output.code.value() != 0:
        raise StdinError.exit(step, output.code.value())
    return output^


struct _Capped(Movable):
    """One capture pipe: the first `OUTPUT_MAX` bytes kept, and whether the pipe has reached its end."""

    var fd: Int32
    var kept: List[UInt8]
    var done: Bool

    def __init__(out self, fd: Int32):
        self.fd = fd
        self.kept = List[UInt8]()
        self.done = False

    def read_once(mut self, mut buf: List[UInt8]) -> Bool:
        """One non-blocking read: whether it read bytes or reached the end."""
        if self.done:
            return False
        var got = proc_read_avail(self.fd, buf, _CHUNK)
        if got.bytes > 0:
            var room = OUTPUT_MAX - len(self.kept)
            if room > 0:
                self.kept.extend(Span[UInt8](buf)[0 : min(room, got.bytes)])
            return True
        if got.would_block:
            return False
        self.done = True
        return True


struct StdinProcess(StdinRun, Copyable, Movable):
    """The real runner: a child process with an environment of its own, its standard input a pipe that is given the run's input
    and then closed, and its standard output and standard error each kept to `OUTPUT_MAX` bytes. The deadline bounds the run: a
    child that has not ended with both streams by then is killed whole (its process group) and reaped."""

    var _program: String
    var _deadline_ms: UInt64

    def __init__(out self, program: String, deadline_ms: UInt64):
        """Runs `program` (an absolute path), each run for at most `deadline_ms`."""
        self._program = program.copy()
        self._deadline_ms = deadline_ms

    def program(self) -> String:
        """The program that is run."""
        return self._program.copy()

    def run(self, step: String, args: List[String], input: List[UInt8]) raises StdinError -> LaunchctlOutput:
        var spec = ChildSpec(self._program)
        for i in range(len(args)):
            spec.with_arg(args[i])
        var env = List[String]()
        env.append(String(_CHILD_PATH))
        spec.set_env(env^)
        spec.set_own_process_group()
        spec.set_stdin_pipe()
        var sup = Supervisor()
        var pid = sup.spawn(spec)
        if pid < Int32(0):
            raise StdinError.spawn(step, _why("errno " + String(-pid)))
        var limit = Int(min(self._deadline_ms, _MAX_DEADLINE_MS))
        var deadline = Int(now_ns() // 1_000_000) + limit
        if len(input) > 0:
            # The write ends when the child has taken the input or has ended; its failure says only that the child did not take
            # it all, which how the child ended says better.
            _ = sup.write_stdin(String(unsafe_from_utf8=Span(input)))
        sup.close_stdin()
        var group = sup.process_group()
        var out = _Capped(sup.stdout_fd())
        var err = _Capped(sup.stderr_fd())
        _ = proc_set_nonblocking(out.fd)
        _ = proc_set_nonblocking(err.fd)
        var buf = List[UInt8](length=_CHUNK, fill=UInt8(0))
        var exited = False
        var timed_out = False
        while True:
            var progressed = out.read_once(buf)
            progressed = err.read_once(buf) or progressed
            if not exited:
                if sup.try_wait().collected:
                    exited = True
                    progressed = True
                    # What it left running holds the pipes open: it goes now.
                    _ = proc_kill_group(group, SIGKILL)
            if exited and out.done and err.done:
                break
            var left = deadline - Int(now_ns() // 1_000_000)
            if left <= 0:
                timed_out = True
                break
            if not progressed:
                var fd = out.fd if not out.done else (err.fd if not err.done else Int32(-1))
                if fd >= Int32(0):
                    _ = proc_wait_readable(fd, min(left, _TICK_MS))
        if timed_out and not exited:
            _ = proc_kill_group(group, SIGKILL)
            _ = sup.signal(SIGKILL)
        var info = sup.wait_exit()
        if timed_out:
            for _ in range(_LAST_READS):
                if not (out.read_once(buf) or err.read_once(buf)):
                    break
        sup.close()
        if timed_out:
            raise StdinError.timed_out(step)
        var code = Optional[Int]()
        if info.exit_code >= Int32(0):
            code = Optional[Int](Int(info.exit_code))
        return LaunchctlOutput(code, out.kept.copy(), err.kept.copy())


# ----------------------------------------------------------------------------------------------------------------------
# The scripted runner.
# ----------------------------------------------------------------------------------------------------------------------


struct StdinCall(Copyable, Movable, Writable):
    """One call of a `FakeStdinRun`: the step, the arguments and the input it was given. It is written as the input's length
    alone, since the input is a password."""

    var step: String
    var args: List[String]
    var input: List[UInt8]

    def __init__(out self, step: String, var args: List[String], var input: List[UInt8]):
        self.step = step.copy()
        self.args = args^
        self.input = input^

    def write_to(self, mut writer: Some[Writer]):
        writer.write('StdinCall { step: "', self.step, '", args: [')
        for i in range(len(self.args)):
            if i > 0:
                writer.write(", ")
            writer.write('"', self.args[i], '"')
        writer.write("], input: <", len(self.input), " bytes withheld> }")


struct _Answer(Copyable, Movable):
    var key: String
    var output: Optional[LaunchctlOutput]
    var error: Optional[StdinError]

    def __init__(out self, key: String, var output: Optional[LaunchctlOutput], var error: Optional[StdinError]):
        self.key = key.copy()
        self.output = output^
        self.error = error^


struct _Script(Movable):
    var lock: SpinMutex
    var queued: List[_Answer]
    var calls: List[StdinCall]

    def __init__(out self):
        self.lock = SpinMutex()
        self.queued = List[_Answer]()
        self.calls = List[StdinCall]()


struct FakeStdinRun(StdinRun, Copyable, Movable):
    """A runner of a program with input that answers what it is told, per exact argument list, once per answer and in the order
    the answers were queued. Asked something with no answer left, it fails as a program that cannot start does. A handle: copies
    share one script."""

    var _state: ArcPointer[_Script]

    def __init__(out self):
        self._state = ArcPointer[_Script](_Script())

    def then(self, args: List[String], var answer: LaunchctlOutput):
        """The next call with exactly `args` answers `answer`, once."""
        self._state[].lock.lock()
        self._state[].queued.append(_Answer(" ".join(args), Optional[LaunchctlOutput](answer^), Optional[StdinError]()))
        self._state[].lock.unlock()

    def then_error(self, args: List[String], var error: StdinError):
        """The next call with exactly `args` fails with `error`, once."""
        self._state[].lock.lock()
        self._state[].queued.append(_Answer(" ".join(args), Optional[LaunchctlOutput](), Optional[StdinError](error^)))
        self._state[].lock.unlock()

    def calls(self) -> List[StdinCall]:
        """Every call, in order."""
        self._state[].lock.lock()
        var out = self._state[].calls.copy()
        self._state[].lock.unlock()
        return out^

    def run(self, step: String, args: List[String], input: List[UInt8]) raises StdinError -> LaunchctlOutput:
        var key = " ".join(args)
        self._state[].lock.lock()
        self._state[].calls.append(StdinCall(step, args.copy(), input.copy()))
        var found = Optional[_Answer]()
        for i in range(len(self._state[].queued)):
            if self._state[].queued[i].key == key:
                found = Optional[_Answer](self._state[].queued[i].copy())
                _ = self._state[].queued.pop(i)
                break
        self._state[].lock.unlock()
        if not found:
            raise StdinError.spawn(step, "the fake has no answer")
        var answer = found.take()
        if answer.error:
            raise answer.error.take()
        return answer.output.take()
