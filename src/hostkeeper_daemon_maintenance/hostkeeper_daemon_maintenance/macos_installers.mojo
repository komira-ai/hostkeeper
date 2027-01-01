# =============================================================================
# macos_installers.mojo -- where the install programs of the `macos` kind run: a program with bytes on its standard input.
# =============================================================================
#
# The port of the `Installers` trait and `HostInstallers` of crates/hostkeeper-daemon/src/maintenance_hook/macos/apply.rs (lines 94-117).
# The Mac's install programs each run with their standard input the bytes they are given and nothing else, killed at their deadline
# (`hostkeeper_launchd.stdin_process.StdinProcess`); the update account's `run` and the authenticated restart go through them.
#
# Deviations from the Rust:
#   * the Rust `Installers::runner(program, deadline)` made a boxed runner; here `Installers.run(...)` takes the program and the deadline
#     with each call, and `BoundInstaller` is the `StdinRun` of one program and one deadline that `UpdateAccount.run(...)` takes;
#   * the deadline is seconds, `UInt64`; `HostInstallers` runs `StdinProcess` with its own environment of `PATH` alone (the package
#     README names this);
#   * `FakeInstallers` is new: it answers by argument list, as `FakeStdinRun` does, and keeps the program and the deadline of every
#     call.
#
# Not ported: nothing of the file.
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from hostkeeper_launchd.launchctl import LaunchctlOutput
from hostkeeper_launchd.stdin_process import FakeStdinRun, StdinCall, StdinError, StdinProcess, StdinRun


trait Installers(Copyable, Deinitable, Movable):
    """The runner of the install programs: a program with its standard input a pipe, bounded by a deadline."""

    def run(
        self, program: String, deadline_secs: UInt64, step: String, args: List[String], input: List[UInt8]
    ) raises StdinError -> LaunchctlOutput:
        """Runs `program` with `args`, writes `input` to its standard input and closes it; `step` names the run in an error."""
        ...


struct HostInstallers(Installers, Copyable, Movable):
    """The Mac's install programs: each with its own environment, its standard input the bytes it is given and nothing else,
    killed at its deadline."""

    def __init__(out self):
        pass

    def run(
        self, program: String, deadline_secs: UInt64, step: String, args: List[String], input: List[UInt8]
    ) raises StdinError -> LaunchctlOutput:
        return StdinProcess(program, deadline_secs * 1000).run(step, args, input)


struct BoundInstaller[I: Installers](StdinRun, Copyable, Movable):
    """One program of an `Installers` with its deadline: the `StdinRun` the update account's `run` takes."""

    var _installers: Self.I
    var _program: String
    var _deadline_secs: UInt64

    def __init__(out self, var installers: Self.I, program: String, deadline_secs: UInt64):
        self._installers = installers^
        self._program = program.copy()
        self._deadline_secs = deadline_secs

    def run(self, step: String, args: List[String], input: List[UInt8]) raises StdinError -> LaunchctlOutput:
        return self._installers.run(self._program, self._deadline_secs, step, args, input)


struct _Seen(Movable):
    var lock: SpinMutex
    var runs: List[Tuple[String, UInt64]]

    def __init__(out self):
        self.lock = SpinMutex()
        self.runs = List[Tuple[String, UInt64]]()


struct FakeInstallers(Installers, Copyable, Movable):
    """Install programs that answer what they are told (`FakeStdinRun`'s script) and keep the program and the deadline of each
    call. A handle: copies share one script and one record."""

    var runner: FakeStdinRun
    var _seen: ArcPointer[_Seen]

    def __init__(out self):
        self.runner = FakeStdinRun()
        self._seen = ArcPointer[_Seen](_Seen())

    def then(self, args: List[String], var answer: LaunchctlOutput):
        """The next call with exactly `args` answers `answer`, once."""
        self.runner.then(args, answer^)

    def then_error(self, args: List[String], var error: StdinError):
        """The next call with exactly `args` fails with `error`, once."""
        self.runner.then_error(args, error^)

    def calls(self) -> List[StdinCall]:
        """Every call, in order."""
        return self.runner.calls()

    def programs(self) -> List[Tuple[String, UInt64]]:
        """The program and the deadline in seconds of every call, in order."""
        self._seen[].lock.lock()
        var out = self._seen[].runs.copy()
        self._seen[].lock.unlock()
        return out^

    def run(
        self, program: String, deadline_secs: UInt64, step: String, args: List[String], input: List[UInt8]
    ) raises StdinError -> LaunchctlOutput:
        self._seen[].lock.lock()
        self._seen[].runs.append((program.copy(), deadline_secs))
        self._seen[].lock.unlock()
        return self.runner.run(step, args, input)
