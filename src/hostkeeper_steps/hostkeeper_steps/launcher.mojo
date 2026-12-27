# =============================================================================
# launcher.mojo -- what the runner needs from whatever runs one step of a hook.
# =============================================================================
#
# The port of crates/hostkeeper-steps/src/launcher.rs. The runner decides which
# step runs next, with which executable, from which release and by when; the
# launcher runs it and reports how it ended. A tool run (`ToolCall`) is a unit
# that is offline unless it is a fetch (`ToolNetwork`), and that may be
# confined to the paths it lists. The systemd launcher itself (`SystemdLauncher`
# of src/systemd.rs) is not part of this port: it comes with the daemon's
# launchers (steps H19 and H20).
#
# What a launcher must do that the runner cannot check (a launcher of transient
# units is held to it):
#
#   * A unit name is used again. The runner starts a step again under the same
#     `StepCall.unit` when the hook asks for another try (`Next::Again`: a
#     deferred `rollback` or `cleanup`, a deferred `verify`, the post-success
#     watcher) and after a resume. It does not stop or reset the unit in between
#     (it does stop a unit found `running` on resume). systemd refuses to start
#     a unit under a name that is still loaded, and keeps a unit that failed
#     loaded, so the launcher starts every unit with `--collect`, and makes no
#     `systemctl reset-failed` call.
#   * The unit is bounded by itself. The runner arms the dead-man with the
#     step's bound, but the dead-man is a thread of the daemon: if the daemon is
#     killed (`SIGKILL`, the OOM killer, a crash), the unit it started runs
#     without a bound until the updater is back and resumes. The launcher sets
#     `RuntimeMaxSec=` from `StepCall.bound` on the unit (the seconds, or
#     `infinity` for an unbounded step), so that systemd ends the step at its
#     bound whatever becomes of the updater.
#   * `run` waits for the step to end; a step killed by its bound is a
#     `StepExit` of a failed step: no code, or a code that is not one of the
#     contract's. A run that a `stop` of its unit ended has no code, even when
#     the process exited 0: the dead-man's stop at the bound is a failed step.
#   * `stop` stops the unit of that name and waits until it has ended; a unit
#     that is not running is not an error. The dead-man calls it from its own
#     thread and waits in it, enforcing nothing else meanwhile, so it must end
#     within a bound of its own and escalate. An error is kept by the dead-man,
#     the stop is tried again at its next tick, and a step that ends before any
#     stop worked stops the runner with `RunError::Unstopped`. A step whose `run`
#     returns while this is under way is not read until this has returned.
#
# Deviations from the Rust: one launcher is shared by the runner and the
# dead-man, which stops a step from its own thread, so `StepLauncher` is a
# trait of handles (`Copyable`; the copies share what the launcher holds) where
# Rust shares an `Arc<dyn StepLauncher>`; the calls own their strings where
# Rust borrows them; `Invocation`, which the Rust crate takes from
# `hostkeeper_hook`, is here, because komira's `hostkeeper_hook` has none (its
# `parse` and `to_args` come with the launchers that need them); a Mojo trait
# has no default method bodies, so the Rust defaults of `run_additive` and
# `run_tool` are the functions `no_additive` and `no_tool`, which every launcher
# that runs neither calls, so that their texts are written once; the
# `BUILTIN_EXIT` constant is the function `builtin_exit`; `Bound` is a struct,
# its seconds at least 1 (Rust's `NonZeroU64`); an `io::Error` is an `IoError`.
# =============================================================================

from hostkeeper_hook import Step

from hostkeeper_steps._sys import IoError

def _same(a: Optional[String], b: Optional[String]) -> Bool:
    """Whether two optional texts are both none or both the same text."""
    if a and b:
        return a.value() == b.value()
    return not a and not b

def _same_list(a: List[String], b: List[String]) -> Bool:
    """Whether two lists hold the same texts in the same order."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True

def _debug(text: Optional[String]) -> String:
    """An optional text as Rust's `Debug` writes it, `None` or `Some("text")`."""
    if text:
        return 'Some("' + text.value() + '")'
    return "None"

def _same_code(a: Optional[Int], b: Optional[Int]) -> Bool:
    """Whether two optional exit codes are both none or both the same code."""
    if a and b:
        return a.value() == b.value()
    return not a and not b

def _same_bytes(a: List[UInt8], b: List[UInt8]) -> Bool:
    """Whether two byte lists hold the same bytes."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True

def _debug_code(code: Optional[Int]) -> String:
    """An optional exit code as Rust's `Debug` writes it, `None` or `Some(1)`."""
    if code:
        return "Some(" + String(code.value()) + ")"
    return "None"


struct Bound(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """How long a step may run. The caller decides it and the launcher renders it as it is: the launcher never chooses a
    bound by the step's name."""

    var is_unbounded: Bool
    """No bound: a `drain` whose run names no deadline (docs/design/maintenance-updates.md, 5.3). The step runner never gives
    it: a `prepare` whose manifest timeout is 0 runs under the updater's ceiling (`PREPARE_CEILING_SECS`). Nothing but the
    hook's own end ends it: the dead-man is not armed, the systemd unit has `RuntimeMaxSec=infinity`, and the launchd and
    OpenRC launchers never end it."""
    var secs: UInt64
    """At most this many seconds (at least 1); 0 for an unbounded step."""

    def __init__(out self, is_unbounded: Bool, secs: UInt64):
        self.is_unbounded = is_unbounded
        self.secs = secs

    @staticmethod
    def seconds(secs: UInt64) raises -> Bound:
        """A bound of `secs` seconds; refused when it is 0 (the Rust `NonZeroU64`)."""
        if secs == 0:
            raise Error("a bound of at least one second")
        return Bound(False, secs)

    @staticmethod
    def unbounded() -> Bound:
        """No bound."""
        return Bound(True, 0)

    def __eq__(self, other: Self) -> Bool:
        return self.is_unbounded == other.is_unbounded and self.secs == other.secs

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: `Secs(5)` or `Unbounded`."""
        if self.is_unbounded:
            writer.write("Unbounded")
        else:
            writer.write("Secs(", self.secs, ")")


struct Invocation(Copyable, Equatable, Movable, Writable):
    """The step a hook is asked to run, with its arguments (`hostkeeper_hook::Invocation`)."""

    var step: Step
    """The step."""
    var artifact: Optional[String]
    """The staged release directory: given to `prepare` and to no other step."""
    var params: Optional[String]
    """The file of the manifest's `[params]` table."""

    def __init__(out self, step: Step, var artifact: Optional[String], var params: Optional[String]):
        self.step = step
        self.artifact = artifact^
        self.params = params^

    def __eq__(self, other: Self) -> Bool:
        return self.step == other.step and _same(self.artifact, other.artifact) and _same(self.params, other.params)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Invocation { step: ", self.step, ", artifact: ", _debug(self.artifact), ", params: ", _debug(self.params), " }")


struct StepCall(Copyable, Movable):
    """One run of one step."""

    var service: String
    """The service the step belongs to."""
    var invocation: Invocation
    """The step and its arguments: `prepare` carries the staged release as its artifact, every step carries the params file."""
    var hook_args: List[String]
    """The arguments of the manifest's hook command after its program, given before the step (`update-hook` in
    `["/usr/bin/tierstore", "update-hook"]`); empty for a hook that takes the step first. The order's own for every step,
    except the `rollback` fallback to the previous release when the order names that release's hook: its arguments then."""
    var executable: String
    """The hook executable: a file of the verified release the runner checked just before, the previous release's only for
    the `rollback` fallback. The launcher executes this path as it is."""
    var unit: String
    """The deterministic name of the transient unit: `updater-<service>-<step>-<generation>`. A launcher that runs the step
    as a unit uses it; it is stopped by name on resume."""
    var bound: Bound
    """The bound of this step: the manifest's bound of the step, or the time left of the verify window when that is
    shorter, or the updater's ceiling for a `prepare` whose manifest timeout is 0; never unbounded."""

    def __init__(
        out self,
        service: String,
        var invocation: Invocation,
        hook_args: List[String],
        executable: String,
        unit: String,
        bound: Bound,
    ):
        self.service = service.copy()
        self.invocation = invocation^
        self.hook_args = hook_args.copy()
        self.executable = executable.copy()
        self.unit = unit.copy()
        self.bound = bound


struct AdditiveCall(Copyable, Movable):
    """One run of an additive step: a step of the hook that is not one of the five of an update (the hook's `uninstall`, the
    `[hook] boot` step the package's manifest names, which the daemon runs from `current` at its start, the `[hook] drain`
    and `[hook] resume` steps of a maintenance run, and the steps of the daemon's own maintenance hook). The hook is run as
    `<executable> <hook_args...> <step> --params <params>`."""

    var service: String
    """The service the step belongs to."""
    var step: String
    """The step's name, as the manifest gives it: a token that is none of the five steps."""
    var hook_args: List[String]
    """The arguments of the manifest's hook command after its program, given before the step."""
    var params: String
    """The params file of the run."""
    var executable: String
    """The hook executable, a file of a verified release."""
    var unit: String
    """The deterministic name of the transient unit: `updater-<service>-<step>-<generation>`."""
    var bound: Bound
    """The bound of the run: the seconds, or no bound."""

    def __init__(
        out self,
        service: String,
        step: String,
        hook_args: List[String],
        params: String,
        executable: String,
        unit: String,
        bound: Bound,
    ):
        self.service = service.copy()
        self.step = step.copy()
        self.hook_args = hook_args.copy()
        self.params = params.copy()
        self.executable = executable.copy()
        self.unit = unit.copy()
        self.bound = bound


@fieldwise_init
struct ToolNetwork(Equatable, ImplicitlyCopyable, Movable, Writable):
    """Whether a tool's unit has the network."""

    var _value: Int

    comptime OFFLINE = ToolNetwork(0)
    """No network: the unit has `PrivateNetwork=yes`."""
    comptime FETCH = ToolNetwork(1)
    """The host's network: the unit has no `PrivateNetwork`. Only for a repository installer's two fetch commands, and only
    with `ToolCall.writable` set: a fetch is always confined."""

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: `Offline` or `Fetch`."""
        writer.write("Offline" if self._value == 0 else "Fetch")


struct ToolEnv(Copyable, Equatable, Movable):
    """One variable of a tool's environment: a `--setenv=NAME=VALUE`."""

    var name: String
    """`[A-Z_][A-Z0-9_]*`."""
    var value: String
    """Holds no NUL and no newline."""

    def __init__(out self, name: String, value: String):
        self.name = name.copy()
        self.value = value.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct ToolCall(Copyable, Movable):
    """One run of a format's tool (an installer unpacking a package or driving the host's package manager,
    docs/design/packages.md, 5.3): a program run by absolute path in a unit of its own, bounded."""

    var service: String
    """The service the run is for."""
    var unit: String
    """The deterministic name of the transient unit. A launcher that runs the tool as a unit uses it; it is stopped by name."""
    var program: String
    """The tool, an absolute path."""
    var args: List[String]
    """The tool's arguments, after its program."""
    var timeout_secs: UInt64
    """The bound of the run, in seconds; 0 is no bound."""
    var network: ToolNetwork
    """Whether the unit has the network."""
    var writable: Optional[List[String]]
    """The file-system confinement: `Some(paths)` makes the unit `ProtectSystem=strict` with `ProtectHome=read-only`, each path
    (absolute, without white space) in `ReadWritePaths=`, and a `/tmp` of its own, so `Some([])` leaves nothing of the host
    writable; `None` leaves the unit unconfined, for a run that writes the host's system (an install, a purge). Refused with
    `ToolNetwork.FETCH`."""
    var working_dir: Optional[String]
    """The tool's working directory (absolute); `None` leaves the unit's default."""
    var env: List[ToolEnv]
    """The environment the tool is given, in order."""

    def __init__(
        out self,
        service: String,
        unit: String,
        program: String,
        args: List[String],
        timeout_secs: UInt64,
        network: ToolNetwork,
        var writable: Optional[List[String]],
        var working_dir: Optional[String],
        env: List[ToolEnv],
    ):
        self.service = service.copy()
        self.unit = unit.copy()
        self.program = program.copy()
        self.args = args.copy()
        self.timeout_secs = timeout_secs
        self.network = network
        self.writable = writable^
        self.working_dir = working_dir^
        self.env = env.copy()


struct ToolExit(Copyable, Equatable, Movable, Writable):
    """How a tool ended, with what it wrote."""

    var code: Optional[Int]
    """The exit code; `None` when the tool was killed by a signal, by its bound where the launcher reports that as no code,
    or ended by a `StepLauncher.stop` of its unit."""
    var stdout: List[UInt8]
    """The kept bytes of standard output: the last `RING_BYTES`."""
    var stderr: List[UInt8]
    """The kept bytes of standard error: the last `RING_BYTES`."""
    var cut: Bool
    """Whether either stream wrote more than was kept, so that its beginning was dropped."""

    def __init__(out self, var code: Optional[Int], var stdout: List[UInt8], var stderr: List[UInt8], cut: Bool):
        self.code = code^
        self.stdout = stdout^
        self.stderr = stderr^
        self.cut = cut

    def __eq__(self, other: Self) -> Bool:
        if not _same_code(self.code, other.code) or self.cut != other.cut:
            return False
        return _same_bytes(self.stdout, other.stdout) and _same_bytes(self.stderr, other.stderr)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it, the streams by their lengths."""
        writer.write(
            "ToolExit { code: ", _debug_code(self.code), ", stdout: ", len(self.stdout), " bytes, stderr: ", len(self.stderr), " bytes, cut: ", self.cut, " }"
        )


struct StepExit(Copyable, Equatable, Movable, Writable):
    """How a step ended, as the launcher saw it."""

    var code: Optional[Int]
    """The exit code; `None` when the step was killed by a signal, by its bound where the launcher reports that as no code, or
    ended by a `StepLauncher.stop` of its unit whatever it exited with. Either way a code that is not 0, 75 or 76, and no
    code, are a failed step."""
    var last_line: Optional[String]
    """The last line the hook wrote to standard output that is not blank, `None` when it wrote none. A launcher also gives
    `None` for a last line longer than `LAST_LINE_MAX` or one whose beginning fell out of the kept `RING_BYTES`: the report is
    then `{}` and the exit code decides."""
    var stderr_tail: List[String]
    """The end of what the hook wrote to standard error (`Ring.tail_lines`), which says why a step that did not succeed ended
    as it did; empty when it wrote nothing there, and from a launcher that keeps no standard error (a built-in step, a test's)."""

    def __init__(out self, var code: Optional[Int], var last_line: Optional[String], var stderr_tail: List[String]):
        self.code = code^
        self.last_line = last_line^
        self.stderr_tail = stderr_tail^

    def __eq__(self, other: Self) -> Bool:
        return (
            _same_code(self.code, other.code)
            and _same(self.last_line, other.last_line)
            and _same_list(self.stderr_tail, other.stderr_tail)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        writer.write("StepExit { code: ", _debug_code(self.code), ", last_line: ", _debug(self.last_line), ", stderr_tail: [")
        for i in range(len(self.stderr_tail)):
            if i > 0:
                writer.write(", ")
            writer.write('"', self.stderr_tail[i], '"')
        writer.write("] }")


def builtin_exit() -> StepExit:
    """How a built-in step ends (`UpdateOrder::builtin_steps`): as a hook that exits 0 and prints nothing, with no command
    launched (`BUILTIN_EXIT`)."""
    return StepExit(Optional[Int](0), None, List[String]())


struct LaunchError(Copyable, Equatable, Movable, Writable):
    """Why a step could not be run to an end."""

    comptime NO_START: Int = 0
    """The hook could not be started (the executable is missing or cannot be executed). The runner reads it as a failed step,
    and as the one reason to try the previous release's hook for `rollback`."""
    comptime LAUNCHER: Int = 1
    """The launcher itself failed (no unit could be made, the unit could not be read): the step is left `running` in the
    record and the runner stops with this error. Resume stops the unit by name and runs the step again."""
    comptime IO: Int = 2
    """An `io::Error` (`#[error(transparent)]`): it writes as the error does."""
    var kind: Int
    """Which failure this is: `NO_START`, `LAUNCHER` or `IO`."""
    var message: String
    """The text of `NO_START` and `LAUNCHER`."""
    var io: IoError
    """The error of `IO`."""

    def __init__(out self, kind: Int, message: String, io: IoError):
        self.kind = kind
        self.message = message.copy()
        self.io = io.copy()

    @staticmethod
    def no_start(message: String) -> Self:
        """The hook did not start, for the reason `message`."""
        return Self(Self.NO_START, message, IoError.other(String()))

    @staticmethod
    def launcher(message: String) -> Self:
        """The launcher failed, for the reason `message`."""
        return Self(Self.LAUNCHER, message, IoError.other(String()))

    @staticmethod
    def from_io(io: IoError) -> Self:
        """An `io::Error`, converted as `#[from]` does."""
        return Self(Self.IO, String(), io)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NO_START:
            writer.write("the hook did not start: ", self.message)
        elif self.kind == Self.LAUNCHER:
            writer.write("the launcher failed: ", self.message)
        else:
            writer.write(self.io)


def no_additive(call: AdditiveCall) -> LaunchError:
    """The answer of a launcher that does not run additive steps (the Rust default of `run_additive`): it starts nothing and
    names the step, and the caller reports that step as failed."""
    return LaunchError.no_start(
        "this launcher runs no additive step, so `" + call.step + "` of " + call.service + " did not start"
    )


def no_tool(call: ToolCall) -> LaunchError:
    """The answer of a launcher that runs no tool (the Rust default of `run_tool`): it starts nothing and names the program."""
    return LaunchError.no_start("this launcher runs no tool, so " + call.program + " for " + call.service + " did not start")


trait StepLauncher(Copyable, Deinitable, Movable):
    """Runs steps. One launcher is shared by the runner and the dead-man, which stops a step from its own thread: a launcher
    is a handle, and its copies share what it holds. The module header says what a launcher must do that the runner cannot
    check."""

    def run(self, call: StepCall) raises LaunchError -> StepExit:
        """Runs the step and waits for it to end."""
        ...

    def stop(self, unit: String) raises LaunchError:
        """Stops the unit of that name and waits until it has ended; a unit that is not running is not an error."""
        ...

    def run_additive(self, call: AdditiveCall) raises LaunchError -> StepExit:
        """Runs an additive step and waits for it to end, under the same rules as `run`. A launcher that does not run
        additive steps raises `no_additive(call)`."""
        ...

    def run_tool(self, call: ToolCall) raises LaunchError -> ToolExit:
        """Runs a format's tool and waits for it to end, in a unit as `ToolCall` says (offline unless a fetch, confined if it
        lists writable paths), bounded by the call's timeout, and answers its exit and output. A launcher that runs no tool
        raises `no_tool(call)`."""
        ...
