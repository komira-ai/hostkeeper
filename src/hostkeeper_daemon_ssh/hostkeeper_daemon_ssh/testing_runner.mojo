# =============================================================================
# testing_runner.mojo -- the process port of the ssh host's tests: a runner that answers by the exact argv it is asked.
# =============================================================================
#
# The port of the `Runner`, `out` and `ok` of crates/hostkeeper-daemon/src/ssh_host_tests.rs (and of the same helpers of
# ssh_host_mac_tests.rs). The Rust `Runner` answers by a closure over the argv; here the answer of each argv is scripted by
# `on` and `on_error`, and an argv nobody scripted gets the answer of `otherwise` (exit 0 with nothing printed unless the
# test says another). `lines` renders every run as the Rust `Runner::lines` does.
#
# Deviations from the Rust:
# - There is no closure: a test that needs an answer computed from the argv or from files (the `ssh-keygen -k` player of the
#   revocation tests) writes its own `CommandRunner`.
# - An argv with several answers gives them in order, one per run, and the last one stays for every later run. The Rust runner
#   has no such queue; a test that wants a changing answer asks for it by queueing.
# - The runner is a handle: its copies share one state behind an `ArcPointer` and a spin lock of komira's `sync`, so a test keeps
#   one copy and gives the other to the code under test. The deadline of a run is not kept (the Rust runner ignores it too).
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_observe.error import RunError
from hostkeeper_observe.ports import CommandOutput, CommandRunner


def out(code: Optional[Int32], text: String) -> CommandOutput:
    """A finished run that ended with `code` (none for a signal) and printed `text`."""
    var bytes = List[UInt8]()
    for byte in text.as_bytes():
        bytes.append(byte)
    return CommandOutput(code, bytes^, False)


def ok(text: String) -> CommandOutput:
    """A run that exited 0 and printed `text`."""
    return out(Optional[Int32](Int32(0)), text)


struct _Answer(Copyable, Movable):
    """What a run answers: an output or an error."""

    var output: Optional[CommandOutput]
    """The output, when the run is to give one."""
    var error: Optional[RunError]
    """The error, when the run is to fail."""

    def __init__(out self, var output: Optional[CommandOutput], var error: Optional[RunError]):
        self.output = output^
        self.error = error^


struct _Script(Copyable, Movable):
    """The answers of one exact argv, and how many runs of it have been made."""

    var argv: List[String]
    """The argv these answers are for, program included."""
    var answers: List[_Answer]
    """The answers in the order given; the last one stays once the others are used."""
    var taken: Int
    """How many runs of this argv were made."""

    def __init__(out self, var argv: List[String]):
        self.argv = argv^
        self.answers = List[_Answer]()
        self.taken = 0


struct _State(Movable):
    """The scripts, the default answer and the record of an `ArgvRunner`."""

    var lock: SpinMutex
    """Held while the state is read or written."""
    var scripts: List[_Script]
    """One script per argv that was given an answer."""
    var fallback: _Answer
    """The answer of an argv with no script."""
    var calls: List[List[String]]
    """Every run, in order."""

    def __init__(out self):
        self.lock = SpinMutex()
        self.scripts = List[_Script]()
        self.fallback = _Answer(Optional[CommandOutput](ok("")), Optional[RunError]())
        self.calls = List[List[String]]()


struct ArgvRunner(CommandRunner, Copyable, Movable):
    """A command runner that answers by the exact argv (program included) and records every argv. A handle: its copies are one
    runner."""

    var _state: ArcPointer[_State]

    def __init__(out self):
        """A runner that answers exit 0 with nothing printed to every argv, until told otherwise."""
        self._state = ArcPointer[_State](_State())

    def _queue(self, argv: List[String], var answer: _Answer):
        self._state[].lock.lock()
        var at = -1
        for i in range(len(self._state[].scripts)):
            if self._state[].scripts[i].argv == argv:
                at = i
                break
        if at < 0:
            self._state[].scripts.append(_Script(argv.copy()))
            at = len(self._state[].scripts) - 1
        self._state[].scripts[at].answers.append(answer^)
        self._state[].lock.unlock()

    def on(self, argv: List[String], var output: CommandOutput):
        """Appends `output` to the answers of `argv`: each run of it takes the next answer, and the last one stays."""
        self._queue(argv, _Answer(Optional[CommandOutput](output^), Optional[RunError]()))

    def on_error(self, argv: List[String], var error: RunError):
        """Appends the failure `error` to the answers of `argv`."""
        self._queue(argv, _Answer(Optional[CommandOutput](), Optional[RunError](error^)))

    def otherwise(self, var output: CommandOutput):
        """Every argv with no answer of its own answers `output`."""
        self._state[].lock.lock()
        self._state[].fallback = _Answer(Optional[CommandOutput](output^), Optional[RunError]())
        self._state[].lock.unlock()

    def otherwise_error(self, var error: RunError):
        """Every argv with no answer of its own fails with `error`."""
        self._state[].lock.lock()
        self._state[].fallback = _Answer(Optional[CommandOutput](), Optional[RunError](error^))
        self._state[].lock.unlock()

    def calls(self) -> List[List[String]]:
        """Every run, in order, each as its argv."""
        self._state[].lock.lock()
        var all = List[List[String]]()
        for call in self._state[].calls:
            all.append(call.copy())
        self._state[].lock.unlock()
        return all^

    def lines(self) -> List[String]:
        """Every run, each argv as one line: the program's file name only, then the arguments, joined by one space."""
        var text = List[String]()
        for call in self.calls():
            var program = call[0]
            var slash = program.rfind("/").or_else(-1)
            if slash >= 0:
                var rest = String(program[byte = slash + 1 :])
                program = rest^
            var line = program
            for i in range(1, len(call)):
                line += " " + call[i]
            text.append(line^)
        return text^

    def run(self, argv: List[String], deadline_ms: UInt64) raises RunError -> CommandOutput:
        self._state[].lock.lock()
        self._state[].calls.append(argv.copy())
        var answer = self._state[].fallback.copy()
        for i in range(len(self._state[].scripts)):
            if self._state[].scripts[i].argv == argv:
                var n = len(self._state[].scripts[i].answers)
                var at = self._state[].scripts[i].taken
                if at >= n:
                    at = n - 1
                self._state[].scripts[i].taken += 1
                answer = self._state[].scripts[i].answers[at].copy()
                break
        self._state[].lock.unlock()
        if answer.error:
            raise answer.error.take()
        return answer.output.take()
