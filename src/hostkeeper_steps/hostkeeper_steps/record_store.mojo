# =============================================================================
# record_store.mojo -- the record and the params file of one service's updates,
# in its state directory: read, written durably, and changed under one lock.
# =============================================================================
#
# The port of `RecordStore`, `RecordError`, `CrashGate` and `WriteFault` of
# crates/hostkeeper-steps/src/record.rs. `save` writes the record as a temporary
# file `step-record.json.tmp`, fsync, rename, directory fsync (`_sys.write_atomic`),
# `load` reads it (a record of a schema above `SCHEMA` is `Loaded.newer` and is
# never changed), and every compound operation (`close_halted`, `mark_forced`,
# `verdict_acknowledged`, `settle_awaiting_restart`, `pend_activate`,
# `settle_activate`, `clear_updater_old`) holds the record lock from its read to its
# write.
#
# Deviations from the Rust:
#
#   * The two test seams are data, not closures. A `CrashGate` is a handle (its copies
#     share what it holds) that stops at the `CrashPoint`s it was made with, or at
#     every point; it counts its calls and keeps the bytes the record file held at each
#     one, so a test reads what was on disk at `AfterWrite(n)`. A `WriteFault` fails the
#     write number `n`, or every write, with an errno.
#   * `RecordStore` is a handle too: its copies share the count of writes, the gate and
#     the lock, where Rust moves the one store. The lock is a `RecordLock`: stores of one
#     state directory are given the same one (`with_lock`).
#   * `hold()` gives a guard, `Held`, that unlocks when it is destroyed; Mojo destroys a
#     value after its last use, so the caller ends the hold with `_ = held^` where the
#     Rust guard ends with its scope. The store's own operations lock and unlock in
#     plain code, on every path, and so never depend on where a value is destroyed.
#   * the `Io` kind of `RecordError` carries the `IoError`, with its errno; the text of `Corrupt` is
#     komira's parse message, or the missing member or wrong type serde names.
# =============================================================================

from std.memory import ArcPointer

from libc.path_calls import FileKind, FileStat
from sync import SpinMutex

from hostkeeper_hook import Class, Phase, Verdict, VerdictKind
from json import JsonValue

from hostkeeper_steps._json import parse
from hostkeeper_steps._sys import (
    IoError,
    fsync_dir,
    geteuid,
    join,
    lstat,
    read_file,
    unlink,
    unlink_if_there,
    write_atomic,
)
from hostkeeper_steps._text import is_utf8
from hostkeeper_steps.record import (
    PARAMS_FILE,
    RECORD_FILE,
    REASON_SELF_UPDATE_FALLBACK,
    Activated,
    CrashPoint,
    Loaded,
    PendingActivate,
    Record,
    Settlement,
    State,
    reason_cleared_by_self_update,
)
from hostkeeper_steps.record_json import newer_schema, record_from_value, record_to_pretty


struct RecordError(Copyable, Equatable, Movable, Writable):
    """Why a record could not be read or written."""

    comptime IO: Int = 0
    """The state directory or a file in it cannot be used (`#[from] io::Error`)."""
    comptime CORRUPT: Int = 1
    """The record is not readable."""
    comptime CRASHED: Int = 2
    """A test gate stopped the updater here, as a crash would."""
    var kind: Int
    """Which: `IO`, `CORRUPT` or `CRASHED`."""
    var io: IoError
    """`IO`: the error, with its errno."""
    var text: String
    """`CORRUPT`: what is wrong with the record."""
    var point: CrashPoint
    """`CRASHED`: where the gate stopped."""

    def __init__(out self, kind: Int, io: IoError, text: String, point: CrashPoint):
        self.kind = kind
        self.io = io.copy()
        self.text = text.copy()
        self.point = point

    @staticmethod
    def from_io(io: IoError) -> Self:
        """An I/O error, converted as `#[from]` does."""
        return Self(Self.IO, io, String(), CrashPoint.before_write(UInt64(0)))

    @staticmethod
    def corrupt(text: String) -> Self:
        """The record is not readable, for the reason `text`."""
        return Self(Self.CORRUPT, IoError.other(String()), text, CrashPoint.before_write(UInt64(0)))

    @staticmethod
    def crashed(point: CrashPoint) -> Self:
        """The gate stopped the updater at `point`."""
        return Self(Self.CRASHED, IoError.other(String()), String(), point)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.IO:
            writer.write("cannot use the state directory: ", self.io)
        elif self.kind == Self.CORRUPT:
            writer.write("the step record is not readable: ", self.text)
        else:
            writer.write("stopped at ", self.point)


struct RecordLock(Copyable, Movable):
    """The record lock: held from a read of the record to the write that follows it, wherever the record may be written by two
    parties (the runner and a `force` that flags it). A handle: its copies are the one lock."""

    var _mutex: ArcPointer[SpinMutex]

    def __init__(out self):
        self._mutex = ArcPointer[SpinMutex](SpinMutex())

    def lock(self):
        """Waits for the lock and takes it. It is not reentrant."""
        self._mutex[].lock()

    def try_lock(self) -> Bool:
        """Takes the lock if it is free; `True` when this call took it."""
        return self._mutex[].try_lock()

    def unlock(self):
        """Releases the lock; the caller holds it."""
        self._mutex[].unlock()


struct Held(Movable):
    """The record lock, held until this value is destroyed (`RecordStore.hold`)."""

    var _lock: RecordLock

    def __init__(out self, lock: RecordLock):
        lock.lock()
        self._lock = lock.copy()

    def __del__(deinit self):
        self._lock.unlock()


struct _GateState(Movable):
    var always: Bool
    var stops: List[CrashPoint]
    var seen: List[CrashPoint]
    var files: List[List[UInt8]]
    var across: Optional[CrashPoint]
    var before_seen: UInt64
    var after_seen: UInt64
    var text_path: String
    var needle: Optional[String]
    var dead: Bool

    def __init__(out self, always: Bool, var stops: List[CrashPoint]):
        self.always = always
        self.stops = stops^
        self.across = None
        self.before_seen = 0
        self.after_seen = 0
        self.text_path = String("")
        self.needle = None
        self.dead = False
        self.seen = List[CrashPoint]()
        self.files = List[List[UInt8]]()


struct CrashGate(Copyable, Movable):
    """The seam of the crash-and-resume tests: the store asks it at every point of a write whether the updater dies there. It
    stops at the points it was made with (`at`), at every point (`always`), or at none (`never`, which only watches); it
    counts its calls and keeps the bytes of the record file at each. A handle: its copies are the one gate, so one gate can
    count the writes of every store it was given to."""

    var _state: ArcPointer[_GateState]

    def __init__(out self, always: Bool, var stops: List[CrashPoint]):
        self._state = ArcPointer[_GateState](_GateState(always, stops^))

    @staticmethod
    def at(points: List[CrashPoint]) -> Self:
        """A gate that stops at each of `points`."""
        return Self(False, points.copy())

    @staticmethod
    def always() -> Self:
        """A gate that stops at every point."""
        return Self(True, List[CrashPoint]())

    @staticmethod
    def never() -> Self:
        """A gate that stops nowhere: it counts and keeps what the disk held."""
        return Self(False, List[CrashPoint]())

    @staticmethod
    def across(at: CrashPoint) -> Self:
        """A gate that counts the writes of every store it is given to, not of each store alone, and stops at the `at.n`-th
        before-write (or after-write, by `at.kind`) of them all. Once it has stopped it stays dead: every later call of any store
        stops too, before the write touches the disk."""
        var gate = Self(False, List[CrashPoint]())
        gate._state[].across = Optional[CrashPoint](at)
        return gate^

    @staticmethod
    def after_text(record_path: String, needle: String) -> Self:
        """A gate that stops after a write of the record file `record_path` whose bytes hold `needle`, the write durable, and
        stays dead from then on. A write of another file is never stopped."""
        var gate = Self(False, List[CrashPoint]())
        gate._state[].text_path = record_path.copy()
        gate._state[].needle = Optional[String](needle.copy())
        return gate^

    def cross(self, point: CrashPoint, record_path: String) -> Bool:
        """The store is at `point`, its record at `record_path`: whether the updater dies here. The call is counted, and the bytes
        of the record file (none when it is not there) are kept."""
        var bytes = List[UInt8]()
        try:
            bytes = read_file(record_path)
        except:
            pass
        self._state[].seen.append(point)
        self._state[].files.append(bytes^)
        if self._state[].always or self._state[].dead:
            return True
        if self._state[].across:
            if point.kind == CrashPoint.BEFORE_WRITE:
                self._state[].before_seen += 1
            else:
                self._state[].after_seen += 1
            var target = self._state[].across.value()
            var counted = self._state[].before_seen if point.kind == CrashPoint.BEFORE_WRITE else self._state[].after_seen
            if point.kind == target.kind and counted == target.n:
                self._state[].dead = True
                return True
            return False
        if self._state[].needle and point.kind == CrashPoint.AFTER_WRITE and record_path == self._state[].text_path:
            if is_utf8(Span(self._state[].files[len(self._state[].files) - 1])):
                var text = String(unsafe_from_utf8=Span(self._state[].files[len(self._state[].files) - 1]))
                if text.find(self._state[].needle.value()).or_else(-1) >= 0:
                    self._state[].dead = True
                    return True
            return False
        for i in range(len(self._state[].stops)):
            if self._state[].stops[i] == point:
                return True
        return False

    def calls(self) -> Int:
        """How many times the store asked."""
        return len(self._state[].seen)

    def seen(self) -> List[CrashPoint]:
        """The points the store asked about, in order."""
        return self._state[].seen.copy()

    def before_writes(self) -> Int:
        """How many writes began: the calls at a `BEFORE_WRITE`."""
        var count = 0
        for i in range(len(self._state[].seen)):
            if self._state[].seen[i].kind == CrashPoint.BEFORE_WRITE:
                count += 1
        return count

    def file_at(self, point: CrashPoint) -> Optional[List[UInt8]]:
        """The bytes the record file held when the store first asked about `point` (empty when it was not there); none when it
        never asked about it."""
        for i in range(len(self._state[].seen)):
            if self._state[].seen[i] == point:
                return Optional[List[UInt8]](self._state[].files[i].copy())
        return None


struct WriteFault(Copyable, Movable):
    """A test's way to make the n-th write of the record (counted from 1) fail with an I/O error before it touches the disk, as a
    full disk would: one write, or every write, with an errno."""

    var _every: Bool
    var _n: UInt64
    var _errno: Int

    def __init__(out self, every: Bool, n: UInt64, errno: Int):
        self._every = every
        self._n = n
        self._errno = errno

    @staticmethod
    def at(n: UInt64, errno: Int) -> Self:
        """Fails the write number `n` with the error number `errno`."""
        return Self(False, n, errno)

    @staticmethod
    def every_write(errno: Int) -> Self:
        """Fails every write with the error number `errno`."""
        return Self(True, UInt64(0), errno)

    def fires(self, n: UInt64) -> Optional[IoError]:
        """The error the write number `n` fails with; none for a write that goes through."""
        if self._every or self._n == n:
            return Optional[IoError](IoError.os(self._errno))
        return None


struct _Writes(Movable):
    var n: UInt64

    def __init__(out self):
        self.n = 0


struct RecordStore(Copyable, Movable):
    """The record and the params file of one service's updates, in its state directory."""

    var _dir: String
    var _gate: Optional[CrashGate]
    var _fault: Optional[WriteFault]
    var _writes: ArcPointer[_Writes]
    var _lock: RecordLock

    def __init__(out self, dir: String):
        """The store in `dir`, which exists, with a record lock of its own."""
        self._dir = dir.copy()
        self._gate = None
        self._fault = None
        self._writes = ArcPointer[_Writes](_Writes())
        self._lock = RecordLock()

    def with_lock(var self, lock: RecordLock) -> Self:
        """The same store, its record lock `lock`: every store of one state directory is given the same lock, so that a `force`
        flagging the record (`mark_forced`) and the runner writing it take turns."""
        self._lock = lock.copy()
        return self^

    def with_crash_gate(var self, gate: CrashGate) -> Self:
        """The same store, stopped wherever `gate` says: the seam of the crash-and-resume tests."""
        self._gate = Optional[CrashGate](gate.copy())
        return self^

    def with_write_fault(var self, fault: WriteFault) -> Self:
        """The same store, its writes of the record failed wherever `fault` says: the seam of the tests of a record that cannot
        be written. It can only make a write fail."""
        self._fault = Optional[WriteFault](fault.copy())
        return self^

    def lock(self) -> RecordLock:
        """The record lock, to give to another store of the same state directory."""
        return self._lock.copy()

    def hold(self) -> Held:
        """The record lock, held until the guard is destroyed (`_ = held^`)."""
        return Held(self._lock)

    def dir(self) -> String:
        """The state directory the store keeps its files in."""
        return self._dir.copy()

    def params_path(self) -> String:
        """The params file the updater writes once per update."""
        return join(self._dir, String(PARAMS_FILE))

    def record_path(self) -> String:
        """The record file."""
        return join(self._dir, String(RECORD_FILE))

    def load(self) raises RecordError -> Loaded:
        """Reads the record."""
        var bytes: List[UInt8]
        try:
            bytes = read_file(self.record_path())
        except e:
            if e.kind == IoError.NOT_FOUND:
                return Loaded.absent()
            raise RecordError.from_io(e)
        if not is_utf8(Span(bytes)):
            raise RecordError.corrupt("invalid unicode code point")
        var value: JsonValue
        try:
            value = parse(String(unsafe_from_utf8=Span(bytes)))
        except e:
            raise RecordError.corrupt(String(e))
        var schema = newer_schema(value)
        if schema:
            return Loaded.newer(schema.value())
        var record: Record
        try:
            record = record_from_value(value)
        except e:
            raise RecordError.corrupt(String(e))
        return Loaded.current(record^)

    def save(self, record: Record) raises RecordError:
        """Writes the record, durably."""
        self._writes[].n += 1
        var n = self._writes[].n
        self._cross(CrashPoint.before_write(n))
        if self._fault:
            var failure = self._fault.value().fires(n)
            if failure:
                raise RecordError.from_io(failure.value())
        var bytes: List[UInt8]
        try:
            bytes = record_to_pretty(record)
        except e:
            raise RecordError.corrupt(String(e))
        self._write(String(RECORD_FILE), Span(bytes))
        self._cross(CrashPoint.after_write(n))

    def check_private(self) raises RecordError:
        """Refuses a state directory that is not the updater's alone: the params file and the record live there, so it must be
        owned by the running user and closed to group and others."""
        var found: Optional[FileStat]
        try:
            found = lstat(self._dir)
        except e:
            raise RecordError.from_io(e)
        if not found:
            raise RecordError.from_io(IoError.os(2))
        var meta = found.value()
        var private = meta.kind == FileKind.DIRECTORY and meta.uid == geteuid() and (meta.mode & 0o077) == 0
        if not private:
            raise RecordError.from_io(
                IoError.own(IoError.PERMISSION_DENIED, "the state directory is not a private directory of the updater")
            )

    def remove_params(self) raises RecordError:
        """Removes the params file; one that is not there is fine."""
        try:
            _ = unlink_if_there(self.params_path())
        except e:
            raise RecordError.from_io(e)

    def save_params(self, text: String) raises RecordError:
        """Writes the params file, durably."""
        self._write(String(PARAMS_FILE), text.as_bytes())

    def _write(self, name: String, data: Span[UInt8, _]) raises RecordError:
        try:
            write_atomic(self._dir, name, data)
        except e:
            raise RecordError.from_io(e)

    def _cross(self, point: CrashPoint) raises RecordError:
        if self._gate:
            if self._gate.value().cross(point, self.record_path()):
                raise RecordError.crashed(point)

    def _current(self) raises RecordError -> Optional[Record]:
        """The record, when there is one this binary writes; none for no record or one of a newer schema."""
        var loaded = self.load()
        if loaded.kind != Loaded.CURRENT:
            return None
        return Optional[Record](loaded.record.take())

    # ---- the compound operations: each holds the record lock from its read to its write ----

    def close_halted(self, reason: String) raises RecordError -> Optional[Record]:
        """Under the record lock, closes the unfinished hooked update the record holds `Finished{Halt}` with `reason`, launching
        nothing: what an `abort` writes for an update whose runner is gone or held in a step whose unit the abort could not
        stop. A record that is already finished is left as it is. Returns the record as it now stands; none, and nothing
        written, when it is absent, the journal of a force, or written by a newer daemon. The params file is left to the
        caller."""
        self._lock.lock()
        var out = Optional[Record]()
        try:
            out = self._close_halted(reason)
        except e:
            self._lock.unlock()
            raise e^
        self._lock.unlock()
        return out^

    def _close_halted(self, reason: String) raises RecordError -> Optional[Record]:
        var found = self._current()
        if not found:
            return None
        var rec = found.take()
        if rec.force:
            return None
        if not rec.state.is_finished():
            rec.state = State.finished(Verdict.halt(), Optional[String](reason.copy()))
            self.save(rec)
        return Optional[Record](rec^)

    def mark_forced(self) raises RecordError -> Optional[Record]:
        """Step 4 of a `force` (design section 5.6): under the record lock, flags the unfinished hooked update the record holds
        `forced` and writes it, unless it already is. Returns that record; none, and nothing written, when the record is absent,
        finished, the journal of a force, or written by a newer daemon."""
        self._lock.lock()
        var out = Optional[Record]()
        try:
            out = self._mark_forced()
        except e:
            self._lock.unlock()
            raise e^
        self._lock.unlock()
        return out^

    def _mark_forced(self) raises RecordError -> Optional[Record]:
        var found = self._current()
        if not found:
            return None
        var rec = found.take()
        if rec.state.is_finished() or Bool(rec.force):
            return None
        if not rec.forced:
            rec.forced = True
            self.save(rec)
        return Optional[Record](rec^)

    def verdict_acknowledged(self, order_id: String, order_try: UInt64) raises RecordError -> Bool:
        """Under the record lock, when the record holds a verdict to report under `order_id` and `order_try`
        (`Progress.report_order_id`), marks it reported: the coordinator acknowledged it. `True` when it wrote; any other
        record, of another order or try, or none, is left as it is."""
        self._lock.lock()
        var out = False
        try:
            out = self._verdict_acknowledged(order_id, order_try)
        except e:
            self._lock.unlock()
            raise e^
        self._lock.unlock()
        return out

    def _verdict_acknowledged(self, order_id: String, order_try: UInt64) raises RecordError -> Bool:
        var found = self._current()
        if not found:
            return False
        var rec = found.take()
        var named = Bool(rec.progress.report_order_id) and rec.progress.report_order_id.value() == order_id
        var tried = Bool(rec.order_try) and rec.order_try.value() == order_try
        if not (named and tried):
            return False
        rec.progress.report_order_id = None
        self.save(rec)
        return True

    def settle_awaiting_restart(self, outcome: Settlement) raises RecordError -> Bool:
        """Under the record lock, closes the update the record holds as waiting for the restart (`Progress.awaiting_restart`) in
        one write, the field cleared and its order id kept as the one to report the verdict under
        (`Progress.report_order_id`): `Succeeded` for `Settlement.CONFIRMED`, with the promotion the field kept, and `Failed`
        after the commit, of class release, `REASON_SELF_UPDATE_FALLBACK`, for `Settlement.FELL_BACK`. For
        `Settlement.ACTIVATE` the record stays unfinished, the wait replaced by the `activate` still to be done
        (`Progress.activate`, which keeps the order id), in the same one write. `False`, and nothing written, when the record is
        absent, newer, or waits for no restart."""
        self._lock.lock()
        var out = False
        try:
            out = self._settle_awaiting_restart(outcome)
        except e:
            self._lock.unlock()
            raise e^
        self._lock.unlock()
        return out

    def _settle_awaiting_restart(self, outcome: Settlement) raises RecordError -> Bool:
        var found = self._current()
        if not found:
            return False
        var rec = found.take()
        if not rec.progress.awaiting_restart:
            return False
        var awaiting = rec.progress.awaiting_restart.take()
        if outcome == Settlement.ACTIVATE:
            rec.progress.activate = Optional[PendingActivate](
                PendingActivate(awaiting.version.copy(), awaiting.verdict_promotion_pending, awaiting.order_id.copy())
            )
        elif outcome == Settlement.CONFIRMED:
            rec.progress.report_order_id = awaiting.order_id.copy()
            rec.state = State.finished(Verdict.succeeded(awaiting.verdict_promotion_pending), Optional[String]())
        else:
            rec.progress.report_order_id = awaiting.order_id.copy()
            rec.state = State.finished(
                Verdict.failed(Phase.AFTER_COMMIT, Class.RELEASE),
                Optional[String](String(REASON_SELF_UPDATE_FALLBACK)),
            )
        self.save(rec)
        return True

    def pend_activate(
        self, version: String, verdict_promotion_pending: Bool, order_id: Optional[String]
    ) raises RecordError -> Bool:
        """Under the record lock, marks the unfinished update to `version`, which the binary that runs already is, as waiting for
        the `activate` of its own package (`Progress.activate`), with the promotion of `verdict_promotion_pending` and
        `order_id`: an update or an install of the version that runs, which needs no restart. A record that already waits for
        it is not written again. `False`, and nothing written, when the record holds no unfinished update to `version` (or is
        absent or newer)."""
        self._lock.lock()
        var out = False
        try:
            out = self._pend_activate(version, verdict_promotion_pending, order_id)
        except e:
            self._lock.unlock()
            raise e^
        self._lock.unlock()
        return out

    def _pend_activate(
        self, version: String, verdict_promotion_pending: Bool, order_id: Optional[String]
    ) raises RecordError -> Bool:
        var found = self._current()
        if not found:
            return False
        var rec = found.take()
        if rec.state.is_finished() or rec.target_version != version:
            return False
        var pending = PendingActivate(version.copy(), verdict_promotion_pending, order_id.copy())
        var already = Bool(rec.progress.activate) and rec.progress.activate.value() == pending
        if not already:
            rec.progress.awaiting_restart = None
            rec.progress.activate = Optional[PendingActivate](pending^)
            self.save(rec)
        return True

    def settle_activate(self, ended: Activated) raises RecordError -> Bool:
        """Under the record lock, closes the update whose own package's `activate` waited (`Progress.activate`) as `ended`
        says, in one write: the field cleared, its order id kept as the one to report the verdict under
        (`Progress.report_order_id`). `False`, and nothing written, when the record is absent, newer, or waits for no
        `activate`."""
        self._lock.lock()
        var out = False
        try:
            out = self._settle_activate(ended)
        except e:
            self._lock.unlock()
            raise e^
        self._lock.unlock()
        return out

    def _settle_activate(self, ended: Activated) raises RecordError -> Bool:
        var found = self._current()
        if not found:
            return False
        var rec = found.take()
        if not rec.progress.activate:
            return False
        var pending = rec.progress.activate.take()
        rec.progress.report_order_id = pending.order_id.copy()
        if ended.kind == Activated.SUCCEEDED:
            rec.state = State.finished(Verdict.succeeded(pending.verdict_promotion_pending), ended.reason.copy())
        else:
            rec.state = State.finished(Verdict.failed(Phase.AFTER_COMMIT, ended.class_), ended.reason.copy())
        self.save(rec)
        return True

    def clear_updater_old(self) raises RecordError -> Bool:
        """Under the record lock, removes the record when it holds a `Deferred` verdict whose reason is one that a confirmed
        update of the updater itself clears (`reason_cleared_by_self_update`): the updater that deferred the order is gone, and
        the next order runs. Any other record, of any state, verdict or reason, is left as it is, and so is a newer one; no
        record is fine. `True` when it removed one."""
        self._lock.lock()
        var out = False
        try:
            out = self._clear_updater_old()
        except e:
            self._lock.unlock()
            raise e^
        self._lock.unlock()
        return out

    def _clear_updater_old(self) raises RecordError -> Bool:
        var found = self._current()
        if not found:
            return False
        var rec = found.take()
        var cleared = (
            rec.state.is_finished()
            and rec.state.verdict.kind == VerdictKind.DEFERRED
            and Bool(rec.state.reason)
            and reason_cleared_by_self_update(rec.state.reason.value())
        )
        if cleared:
            try:
                unlink(self.record_path())
                fsync_dir(self._dir)
            except e:
                raise RecordError.from_io(e)
        return cleared
