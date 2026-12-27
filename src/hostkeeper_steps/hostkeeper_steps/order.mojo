# =============================================================================
# order.mojo -- the order the runner runs, what it ends with, and why it stops.
# =============================================================================
#
# The port of the types of crates/hostkeeper-steps/src/runner.rs (`Bounds`, `UpdateOrder`, `RunError`, `CheckFault`, the
# constants) and of `PreviousHook` of src/order_util.rs; `Finished` is `record`'s (see its header). `REASON_UPDATER_OLD` is
# `record`'s too, and `REASON_VERIFY_DEADLINE` of src/runner/window.rs is here, so that the window and the runner share
# the module and neither imports the other.
#
# Deviations from the Rust:
#
#   * `RunError` is one struct: a `kind` and the fields of every kind (the fields of the kinds an error is not hold their
#     defaults), a static constructor per variant, `write_to` writing the Rust Display word for word. The `#[from]`
#     conversions are `from_record` and `from_launch`; `Unstopped` holds a `LaunchError` where Rust holds an `Arc` of it.
#   * `CheckFault` is data, not a closure: the step it fires at, and what it does there (`IO`: fail the check once with an
#     errno; `MARK_FORCED`: flag the record of a state directory as a `force` does; `REMOVE_FILE`: remove a file, as the
#     tests do to a record). It can only make a check fail, or change the world, never make a check pass.
#   * `AbortHandle` is the asking half of `StepRunner.abort` and the generation it asked to end (the Rust `aborted`
#     atomic): a handle, so that a hook of a test that sits inside the launcher can ask without holding the runner (which
#     holds the launcher which holds the hook). It is a generation under a spin lock where Rust has an `AtomicU64`.
#   * A `PathBuf` is a `String`; `Bounds.bound` never gives `Bound.unbounded()`.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_config import MAX_UNIT_NAME, debug_str
from hostkeeper_hook import Params, Step

from hostkeeper_steps._sys import IoError, unlink_if_there
from hostkeeper_steps.artifact import ArtifactError, Staged
from hostkeeper_steps.ceiling import prepare_ceiling
from hostkeeper_steps.launcher import Bound, LaunchError
from hostkeeper_steps.record import Loaded, Record
from hostkeeper_steps.record_store import RecordError, RecordStore

comptime UPDATER_PROTOCOL: UInt32 = 1
"""The protocol version of this updater: an order's `min_updater_protocol` above it is `Deferred` with the reason `updater_old`
until the updater has updated itself."""

comptime DEFAULT_RETRY_SECS: UInt64 = 60
"""The wait before a deferred step is run again when the hook gave no `retry_after_secs`."""

comptime WATCH_POLL_SECS: UInt64 = 30
"""The wait between two runs of `verify` by the post-success watcher when the hook gave none."""

comptime REASON_ARTIFACT_CHANGED = "artifact_changed"
"""The reason of a `halt` for a staged release that no longer has its digest."""

comptime MAX_RETRY_SECS: UInt64 = 3600
"""The longest wait a hook can ask for between two runs of a step."""

comptime REASON_HALT_CLEARED = "halt_cleared"
"""The reason a cleared halt is recorded with."""

comptime REASON_ABORTED = "aborted_by_operator"
"""The reason of the `Halt` that ends an update an operator aborted (`StepRunner.abort`)."""

comptime REASON_UNSTOPPABLE = "unstoppable"
"""The reason of the `Halt` that ends an aborted update whose unit could not be stopped (`RecordStore.close_halted`)."""

comptime REASON_NO_PREVIOUS_RELEASE = "no_previous_release"
"""The reason of a `rollback` that declines a first install: there is no previous release to go back to."""

comptime REASON_VERIFY_DEADLINE = "verify_deadline"
"""The reason of the `Failed` of a verify window that ended with the hook deferring, when its last deferral gave no reason of
its own."""


struct Bounds(Copyable, Equatable, Movable):
    """The bounds of the manifest's `hook.timeout_secs` and the other hook keys the runner reads (and no other key of it)."""

    var prepare_secs: UInt64
    """`0` is the updater's ceiling (`PREPARE_CEILING_SECS`); for any other step, not run."""
    var cutover_secs: UInt64
    var verify_secs: UInt64
    var rollback_secs: UInt64
    var cleanup_secs: UInt64
    var verify_deadline_secs: UInt64
    """After `cutover` succeeded, `verify` must succeed by then or the update rolls back."""
    var promotion_ceiling_secs: UInt64
    """The ceiling on a pending promotion; also written to the params file."""
    var cleanup_retries: UInt32
    """How often a failed `cleanup` is run again."""
    var rollback_defer_secs: UInt64
    """How long a deferred `rollback` is run again from its first deferral before a deferral is a failure."""

    def __init__(
        out self,
        prepare_secs: UInt64,
        cutover_secs: UInt64,
        verify_secs: UInt64,
        rollback_secs: UInt64,
        cleanup_secs: UInt64,
        verify_deadline_secs: UInt64,
        promotion_ceiling_secs: UInt64,
        cleanup_retries: UInt32,
        rollback_defer_secs: UInt64,
    ):
        self.prepare_secs = prepare_secs
        self.cutover_secs = cutover_secs
        self.verify_secs = verify_secs
        self.rollback_secs = rollback_secs
        self.cleanup_secs = cleanup_secs
        self.verify_deadline_secs = verify_deadline_secs
        self.promotion_ceiling_secs = promotion_ceiling_secs
        self.cleanup_retries = cleanup_retries
        self.rollback_defer_secs = rollback_defer_secs

    def timeout(self, step: Step) -> UInt64:
        """The bound of one step; 0 for a step that is none of an update's five."""
        if step == Step.PREPARE:
            return self.prepare_secs
        if step == Step.CUTOVER:
            return self.cutover_secs
        if step == Step.VERIFY:
            return self.verify_secs
        if step == Step.ROLLBACK:
            return self.rollback_secs
        if step == Step.CLEANUP:
            return self.cleanup_secs
        return 0

    def bound(self, step: Step) -> Optional[Bound]:
        """The bound of one step as it runs: the ceiling for a `prepare` of 0, the seconds otherwise, and none for 0 of any other
        step (a step with nothing left of its bound is not started). Never unbounded."""
        var secs = self.timeout(step)
        if secs != 0:
            return Optional[Bound](Bound(False, secs))
        if step == Step.PREPARE:
            return Optional[Bound](prepare_ceiling())
        return None

    def __eq__(self, other: Self) -> Bool:
        return (
            self.prepare_secs == other.prepare_secs
            and self.cutover_secs == other.cutover_secs
            and self.verify_secs == other.verify_secs
            and self.rollback_secs == other.rollback_secs
            and self.cleanup_secs == other.cleanup_secs
            and self.verify_deadline_secs == other.verify_deadline_secs
            and self.promotion_ceiling_secs == other.promotion_ceiling_secs
            and self.cleanup_retries == other.cleanup_retries
            and self.rollback_defer_secs == other.rollback_defer_secs
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct PreviousHook(Copyable, Equatable, Movable):
    """The hook of the release being replaced, as its own manifest names it: what the `rollback` fallback to that release runs
    (`UpdateOrder.previous_hook`)."""

    var binary: String
    """The program, a path in the previous release's tree."""
    var args: List[String]
    """The arguments given before the step."""

    def __init__(out self, binary: String, args: List[String]):
        self.binary = binary.copy()
        self.args = args.copy()

    def __eq__(self, other: Self) -> Bool:
        if self.binary != other.binary or len(self.args) != len(other.args):
            return False
        for i in range(len(self.args)):
            if self.args[i] != other.args[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct UpdateOrder(Copyable, Movable):
    """One update of one service."""

    var service: String
    """The service, a name that keeps `hostkeeper_config.is_service_name`."""
    var target_version: String
    var previous_version: Optional[String]
    var artifact_digest: String
    """The sha256 of the package the updater staged (the digest the order names): 64 lower-case hex digits. It is written to
    every step's params file as `updater.artifact_digest` = `sha256:<hex>`, and an order with another artifact digest is
    another update even for the same tree. This package does not bind the digest to the staged bytes: the step that stages the
    package must see that the digest is of what it staged, then seal the tree with `Staged.seal`."""
    var staged: Staged
    """The verified staged release (the tree staged from that package)."""
    var previous: Optional[Staged]
    """The release being replaced, kept staged until `cleanup` has succeeded; none on the first install."""
    var hook_binary: String
    """The hook executable within a release: the program of the manifest's `[hook] command`."""
    var hook_args: List[String]
    """The arguments of the manifest's hook command after its program, given before the step; empty for the built-in steps."""
    var previous_hook: Optional[PreviousHook]
    """The previous release's own hook, for the `rollback` fallback to it; none: the fallback runs `hook_binary` and
    `hook_args` from the previous release."""
    var bounds: Bounds
    var declared_params: Params
    """The manifest's `[params]` table."""
    var min_updater_protocol: Optional[UInt32]
    """The lowest updater protocol the release asks for; none asks for none."""
    var order_try: Optional[UInt64]
    """The coordinator's try of the order (`Order.try`), kept in the record as `order_try`; none for an update that came without
    one."""
    var builtin_steps: Bool
    """Every step is built in: no command is launched, and the release is checked as a tree (`Staged.check_tree`), with no hook.
    Each step runs the `BuiltinPort` of the runner, which gives the exit a hook would."""

    def __init__(
        out self,
        service: String,
        target_version: String,
        var previous_version: Optional[String],
        artifact_digest: String,
        var staged: Staged,
        var previous: Optional[Staged],
        hook_binary: String,
        hook_args: List[String],
        var previous_hook: Optional[PreviousHook],
        var bounds: Bounds,
        var declared_params: Params,
        min_updater_protocol: Optional[UInt32],
        order_try: Optional[UInt64],
        builtin_steps: Bool,
    ):
        self.service = service.copy()
        self.target_version = target_version.copy()
        self.previous_version = previous_version^
        self.artifact_digest = artifact_digest.copy()
        self.staged = staged^
        self.previous = previous^
        self.hook_binary = hook_binary.copy()
        self.hook_args = hook_args.copy()
        self.previous_hook = previous_hook^
        self.bounds = bounds^
        self.declared_params = declared_params^
        self.min_updater_protocol = min_updater_protocol
        self.order_try = order_try
        self.builtin_steps = builtin_steps


struct RunError(Copyable, Equatable, Movable, Writable):
    """Why the runner stopped without a verdict. The record says where it was; calling `StepRunner.run()` again resumes."""

    comptime RECORD: Int = 0
    """The record cannot be read or written (`#[error(transparent)]`)."""
    comptime LAUNCH: Int = 1
    """The launcher failed (`#[error(transparent)]`): the step is left `running`."""
    comptime BAD_ORDER: Int = 2
    """The order is not valid (`text` says what is wrong): nothing ran."""
    comptime UNIT_NAME_TOO_LONG: Int = 3
    """The service name keeps its rule, but a unit a step of it runs in would be longer than `MAX_UNIT_NAME` bytes for some step
    and generation (`text` is the service). Nothing ran."""
    comptime BUSY: Int = 4
    """An update of another order is not finished (`text` is its service, `target` its target)."""
    comptime RECORD_NEWER: Int = 5
    """The record has a schema newer than this updater writes (`schema`)."""
    comptime UNREADABLE: Int = 6
    """The staged release could not be read: nothing ran and the step is still `pending`. Calling `run` again checks again."""
    comptime SWITCH: Int = 7
    """The switch before `cutover` or `rollback` (or after `cleanup`) failed (`text` says why): nothing of the step ran and it
    is still `pending`."""
    comptime UNSTOPPED: Int = 8
    """The dead-man could not stop the step (`text` is its unit, `launch` the launcher's error) at its bound, and the step
    ended later: it is left `running`."""
    var kind: Int
    """Which error this is."""
    var text: String
    """The text of `BAD_ORDER`, `UNIT_NAME_TOO_LONG`, `BUSY`, `SWITCH` and `UNSTOPPED`."""
    var target: String
    """`BUSY`: the target of the update that is not finished."""
    var schema: UInt64
    """`RECORD_NEWER`: the schema."""
    var record: RecordError
    """`RECORD`: the error."""
    var launch: LaunchError
    """`LAUNCH` and `UNSTOPPED`: the launcher's error."""
    var artifact: ArtifactError
    """`UNREADABLE`: why the release cannot be read."""

    def __init__(out self, kind: Int):
        self.kind = kind
        self.text = String()
        self.target = String()
        self.schema = 0
        self.record = RecordError.corrupt(String())
        self.launch = LaunchError.launcher(String())
        self.artifact = ArtifactError.unsupported(String())

    @staticmethod
    def from_record(error: RecordError) -> Self:
        """A record error, converted as `#[from]` does."""
        var out = Self(Self.RECORD)
        out.record = error.copy()
        return out^

    @staticmethod
    def from_launch(error: LaunchError) -> Self:
        """A launch error, converted as `#[from]` does."""
        var out = Self(Self.LAUNCH)
        out.launch = error.copy()
        return out^

    @staticmethod
    def bad_order(why: String) -> Self:
        """The order is not valid, for the reason `why`."""
        var out = Self(Self.BAD_ORDER)
        out.text = why.copy()
        return out^

    @staticmethod
    def unit_name_too_long(service: String) -> Self:
        """A unit of `service` would pass `MAX_UNIT_NAME` bytes."""
        var out = Self(Self.UNIT_NAME_TOO_LONG)
        out.text = service.copy()
        return out^

    @staticmethod
    def busy(service: String, target: String) -> Self:
        """The update of `service` to `target` is not finished."""
        var out = Self(Self.BUSY)
        out.text = service.copy()
        out.target = target.copy()
        return out^

    @staticmethod
    def record_newer(schema: UInt64) -> Self:
        """The record has the schema `schema`, newer than this updater writes."""
        var out = Self(Self.RECORD_NEWER)
        out.schema = schema
        return out^

    @staticmethod
    def unreadable(why: ArtifactError) -> Self:
        """The staged release cannot be read now, for the reason `why`."""
        var out = Self(Self.UNREADABLE)
        out.artifact = why.copy()
        return out^

    @staticmethod
    def switch(why: String) -> Self:
        """The switch failed, for the reason `why`."""
        var out = Self(Self.SWITCH)
        out.text = why.copy()
        return out^

    @staticmethod
    def unstopped(unit: String, error: LaunchError) -> Self:
        """The dead-man could not stop `unit` at its bound: `error` is the launcher's."""
        var out = Self(Self.UNSTOPPED)
        out.text = unit.copy()
        out.launch = error.copy()
        return out^

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.RECORD:
            writer.write(self.record)
        elif self.kind == Self.LAUNCH:
            writer.write(self.launch)
        elif self.kind == Self.BAD_ORDER:
            writer.write("the order is not valid: ", self.text)
        elif self.kind == Self.UNIT_NAME_TOO_LONG:
            writer.write(
                "the service name ",
                debug_str(self.text),
                " is too long for the units its steps run in: `updater-<service>-<step>-<generation>.service` would pass ",
                MAX_UNIT_NAME,
                " bytes",
            )
        elif self.kind == Self.BUSY:
            writer.write("an update of ", self.text, " to ", self.target, " is not finished")
        elif self.kind == Self.RECORD_NEWER:
            writer.write("the step record has schema ", self.schema, ", newer than this updater writes")
        elif self.kind == Self.UNREADABLE:
            writer.write(
                "the staged release cannot be read now; nothing ran and the step is still pending: ", self.artifact
            )
        elif self.kind == Self.SWITCH:
            writer.write("the switch before the step failed; nothing ran and the step is still pending: ", self.text)
        else:
            writer.write(
                "the dead-man could not stop ", self.text, " at its bound (", self.launch, "); the step is left running"
            )


struct _FaultCell(Movable):
    var fired: Bool

    def __init__(out self):
        self.fired = False


struct CheckFault(Copyable, Movable):
    """A test's way to make the check of the staged release fail with an I/O error before a step, or to change the world at that
    moment: it fires at one step. It can only make a check fail, never pass."""

    comptime IO: Int = 0
    """Fails the check with the OS error `errno`, the first time the step is checked only."""
    comptime MARK_FORCED: Int = 1
    """Flags the update the record in the state directory `path` holds, as a `force` does (`RecordStore.mark_forced`), and lets
    the check go on."""
    comptime REMOVE_FILE: Int = 2
    """Removes the file `path` (the record), and lets the check go on."""
    var kind: Int
    """What the fault does."""
    var step: Step
    """The step whose check it fires at."""
    var errno: Int
    """`IO`: the OS error."""
    var path: String
    """`MARK_FORCED`: the state directory; `REMOVE_FILE`: the file."""
    var _cell: ArcPointer[_FaultCell]

    def __init__(out self, kind: Int, step: Step, errno: Int, path: String):
        self.kind = kind
        self.step = step
        self.errno = errno
        self.path = path.copy()
        self._cell = ArcPointer[_FaultCell](_FaultCell())

    @staticmethod
    def io_once(step: Step, errno: Int) -> Self:
        """The check of `step` fails once with the OS error `errno`."""
        return Self(Self.IO, step, errno, String())

    @staticmethod
    def mark_forced(step: Step, state_dir: String) -> Self:
        """The record in `state_dir` is flagged `forced` when `step` is checked."""
        return Self(Self.MARK_FORCED, step, 0, state_dir)

    @staticmethod
    def remove_file(step: Step, path: String) -> Self:
        """The file `path` is removed when `step` is checked."""
        return Self(Self.REMOVE_FILE, step, 0, path)

    def check(self, step: Step) -> Optional[IoError]:
        """The error the check of `step` fails with, none when it is not made to fail."""
        if step != self.step:
            return None
        if self.kind == Self.IO:
            if self._cell[].fired:
                return None
            self._cell[].fired = True
            return Optional[IoError](IoError.os(self.errno))
        if self.kind == Self.MARK_FORCED:
            try:
                _ = RecordStore(self.path).mark_forced()
            except:
                pass
            return None
        try:
            _ = unlink_if_there(self.path)
        except:
            pass
        return None


struct _AbortCell(Movable):
    var lock: SpinMutex
    var generation: UInt64

    def __init__(out self):
        self.lock = SpinMutex()
        self.generation = 0


struct AbortHandle(Copyable, Movable):
    """The generation of the update an abort asked to end (`StepRunner.abort`), 0 for none. A handle: its copies are one."""

    var _cell: ArcPointer[_AbortCell]

    def __init__(out self):
        self._cell = ArcPointer[_AbortCell](_AbortCell())

    def ask(self, store: RecordStore) raises RunError -> Optional[Record]:
        """Asks the runner to end the unfinished hooked update `store` holds, at its next look: before it launches any step, and
        in the write that records how a step ended. The ask is made under the record lock, as a `force`'s flag is, so a write
        of the record either sees it or came before it, and it names the update's generation, so it never ends another
        update. The record as it stood; none, and nothing asked, when it is absent, finished, the journal of a force, or
        written by a newer daemon."""
        var held = store.hold()
        var loaded: Loaded
        try:
            loaded = store.load()
        except e:
            raise RunError.from_record(e)
        if loaded.kind != Loaded.CURRENT:
            _ = held^
            return None
        var rec = loaded.record.take()
        if rec.state.is_finished() or Bool(rec.force):
            _ = held^
            return None
        self._cell[].lock.lock()
        self._cell[].generation = rec.generation
        self._cell[].lock.unlock()
        _ = held^
        return Optional[Record](rec^)

    def aborting(self, generation: UInt64) -> Bool:
        """Whether an abort asked to end the update of `generation`."""
        self._cell[].lock.lock()
        var asked = self._cell[].generation == generation
        self._cell[].lock.unlock()
        return asked

    def take(self, generation: UInt64) -> Bool:
        """Takes the ask for the update of `generation` back, once: true when it was there (the caller closes the update), false
        when no abort asked for it. A generation is never 0, so an unasked handle gives false for every update."""
        self._cell[].lock.lock()
        var asked = self._cell[].generation == generation
        if asked:
            self._cell[].generation = 0
        self._cell[].lock.unlock()
        return asked
