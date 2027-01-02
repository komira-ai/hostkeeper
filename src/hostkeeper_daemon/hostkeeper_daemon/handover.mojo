# =============================================================================
# handover.mojo -- the hand-over at the start of `hostkeeper daemon`.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/handover.rs (docs/design/two-programs.md, section 4.3): the first thing the daemon
# does, before it reads its configuration, is read the record of the service `hostkeeper` for a hand-over and act on it
# (`hostkeeper_steps.handover`).
#
# When the record waits for a hand-over into another version than this binary's, the state directory's lock is taken
# (`lock_state_dir`) and steps 1 to 3 run under it: this binary raises the start count and execs the program of `versions/<N>` (the file, or `versions/<N>/hostkeeper` of a runnable directory) with its own
# arguments, the process id kept (`Exec`); or, when it cannot, settles the update `Failed`, marks `N` bad, removes `next` and goes
# on to start as the daemon. The lock is a file opened close-on-exec, so the exec releases it, and the new binary takes it again.
# A daemon that holds the lock is left alone (`Handed.BUSY`): this start then stops at the lock, as it always did. When the record
# waits for this binary, or for no hand-over, nothing is written and no lock is taken here: the settlement of the start
# (`selfupdate_start.settle_self_update`) confirms a hand-over into this binary.
#
# What cannot be read or written is said on standard error, and the start goes on: the settlement then reads the same record
# under the daemon's lock.
#
# Deviations from the Rust:
#   * `dyn Exec` is the generic `E: Exec`; `ProcessExec` is `exec.exec_program` with the arguments after the program name.
#   * `Handed` and `HandOverError` are structs with a `kind` and the data of each kind; the member of the kind not in use holds a
#     placeholder (`SelfUpdateError.no_update("")`, `StartError.no_notify_socket()`). Paths are Strings.
#   * `at_daemon_start` says what went wrong through an `AlertSink` argument (`AlertSink.stderr()` in production) in place of
#     `eprintln!`, so that a test can assert the two lines.
#   * The lock `held` is released explicitly after the exec's failure is settled (`lock^.release()`): Mojo ends a value at its
#     last use, and the lock must last until the exec. The exec itself releases it (the lock file is close-on-exec).
# =============================================================================

from hostkeeper_config.debug_text import debug_str
from hostkeeper_steps._sys import IoError, join
from hostkeeper_steps.handover import AtStart, at_start, exec_failed, pending
from hostkeeper_steps.layout import Layout, SelfUpdateError
from hostkeeper_steps.record import AwaitingRestart
from hostkeeper_steps.record_store import RecordStore

from hostkeeper_daemon.alerts import AlertSink
from hostkeeper_daemon.exec import exec_program
from hostkeeper_daemon.order_types import SELF_SERVICE
from hostkeeper_daemon.selfupdate_consts import binary_dir
from hostkeeper_daemon.start_error import StartError
from hostkeeper_daemon.state_lock import StateLock, lock_state_dir


trait Exec(Movable, Deinitable):
    """Replaces this process by another binary, as `execve` does: the process id stays."""

    def exec(self, binary: String) -> IoError:
        """Runs `binary` in place of this process. It returns only when that could not be done."""
        ...


struct ProcessExec(Exec, Copyable, Movable):
    """The exec of the host: `binary` with the arguments this process was started with, after the program name, and its
    environment."""

    var args: List[String]
    """The arguments after the program name."""

    def __init__(out self, var args: List[String]):
        """The exec that gives the new binary `args`, the arguments after the program name."""
        self.args = args^

    def exec(self, binary: String) -> IoError:
        return exec_program(binary, self.args)


struct Handed(Copyable, Equatable, Movable, Writable):
    """What the start did about a hand-over (`hand_over`)."""

    comptime NOT_PENDING: Int = 0
    """No hand-over waits: nothing was written."""
    comptime SETTLES: Int = 1
    """The hand-over waits for this binary: its settlement confirms it. Nothing was written."""
    comptime BUSY: Int = 2
    """A daemon holds the state directory: nothing was written."""
    comptime FELL_BACK: Int = 3
    """The new binary could not be started (step 3): the update is settled `Failed`."""
    comptime EXEC_FAILED: Int = 4
    """The exec of `binary` returned `error`, and the update is settled `Failed`."""

    var kind: Int
    var binary: String
    """`EXEC_FAILED`: the binary that was run."""
    var error: String
    """`EXEC_FAILED`: why the exec returned."""

    def __init__(out self, kind: Int, binary: String, error: String):
        self.kind = kind
        self.binary = binary.copy()
        self.error = error.copy()

    @staticmethod
    def not_pending() -> Self:
        """`Handed::NotPending`."""
        return Self(Self.NOT_PENDING, String(), String())

    @staticmethod
    def settles() -> Self:
        """`Handed::Settles`."""
        return Self(Self.SETTLES, String(), String())

    @staticmethod
    def busy() -> Self:
        """`Handed::Busy`."""
        return Self(Self.BUSY, String(), String())

    @staticmethod
    def fell_back() -> Self:
        """`Handed::FellBack`."""
        return Self(Self.FELL_BACK, String(), String())

    @staticmethod
    def exec_failed(binary: String, error: String) -> Self:
        """`Handed::ExecFailed { binary, error }`."""
        return Self(Self.EXEC_FAILED, binary, error)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.binary == other.binary and self.error == other.error

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        if self.kind == Self.NOT_PENDING:
            writer.write("NotPending")
        elif self.kind == Self.SETTLES:
            writer.write("Settles")
        elif self.kind == Self.BUSY:
            writer.write("Busy")
        elif self.kind == Self.FELL_BACK:
            writer.write("FellBack")
        else:
            writer.write("ExecFailed { binary: ", debug_str(self.binary), ", error: ", debug_str(self.error), " }")


struct HandOverError(Copyable, Movable, Writable):
    """Why the hand-over could not be read or acted on."""

    comptime SELF_UPDATE: Int = 0
    """The record, the list of bad versions or a link could not be read or written."""
    comptime LOCK: Int = 1
    """The state directory's lock could not be taken for another reason than a daemon holding it."""

    var kind: Int
    var self_update: SelfUpdateError
    """`SELF_UPDATE`: the cause."""
    var lock: StartError
    """`LOCK`: the cause."""

    def __init__(out self, kind: Int, var self_update: SelfUpdateError, var lock: StartError):
        self.kind = kind
        self.self_update = self_update^
        self.lock = lock^

    @staticmethod
    def of_self_update(e: SelfUpdateError) -> Self:
        """`HandOverError::SelfUpdate(e)`."""
        return Self(Self.SELF_UPDATE, e.copy(), StartError.no_notify_socket())

    @staticmethod
    def of_lock(e: StartError) -> Self:
        """`HandOverError::Lock(e)`."""
        return Self(Self.LOCK, SelfUpdateError.no_update(String()), e.copy())

    def write_to(self, mut writer: Some[Writer]):
        """Transparent: the text of the error inside."""
        if self.kind == Self.SELF_UPDATE:
            writer.write(self.self_update)
        else:
            writer.write(self.lock)


def hand_over[E: Exec](state_dir: String, running: String, exec: E) raises HandOverError -> Handed:
    """The hand-over at the start of a binary of version `running` whose state directory is `state_dir` (the module's rule), the
    exec made by `exec`."""
    var store = RecordStore(join(state_dir, String(SELF_SERVICE)))
    var layout = Layout.new(binary_dir(state_dir))
    # Held until the exec, which closes it, or until the exec's failure is settled.
    var held = Optional[StateLock]()
    var awaiting: Optional[AwaitingRestart]
    try:
        awaiting = pending(store)
    except e:
        raise HandOverError.of_self_update(e)
    var decided = AtStart.not_pending()
    if awaiting:
        if awaiting.value().version == running:
            decided = AtStart.settles()
        else:
            try:
                held = Optional[StateLock](lock_state_dir(state_dir))
            except locked:
                if locked.kind == StartError.LOCKED:
                    return Handed.busy()
                raise HandOverError.of_lock(locked)
            try:
                decided = at_start(layout, store, running)
            except e:
                raise HandOverError.of_self_update(e)
    if decided.kind == AtStart.FELL_BACK:
        return Handed.fell_back()
    if decided.kind == AtStart.NOT_PENDING:
        return Handed.not_pending()
    if decided.kind == AtStart.SETTLES:
        return Handed.settles()
    var binary = decided.binary.copy()
    var error = exec.exec(binary)
    try:
        _ = exec_failed(layout, store)
    except e:
        raise HandOverError.of_self_update(e)
    if held:
        var lock = held.take()
        lock^.release()
    return Handed.exec_failed(binary, String(error))


def at_daemon_start[E: Exec](state_dir: String, running: String, exec: E, log: AlertSink) -> Handed:
    """`hand_over` for `hostkeeper daemon`: what went wrong is said through `log` (standard error in production), and the start
    goes on. A hand-over into another version that was left for an error, not for a daemon holding the lock, is then settled
    `Failed` by the start's settlement (step 3: this binary could not hand over), so no wait is left standing."""
    try:
        var handed = hand_over(state_dir, running, exec)
        if handed.kind == Handed.EXEC_FAILED:
            log.emit(
                "hostkeeper daemon: "
                + handed.binary
                + " could not be started, and the update is recorded failed: "
                + handed.error
            )
        return handed^
    except error:
        log.emit("hostkeeper daemon: the hand-over of the update was not read: " + String(error))
        return Handed.not_pending()
