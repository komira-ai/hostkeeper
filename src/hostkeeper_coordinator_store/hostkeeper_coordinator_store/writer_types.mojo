# =============================================================================
# writer_types.mojo -- what the writing session answers with, and its constants.
# =============================================================================
#
# The port of `WriteFail`, `Halt`, `Fault`, `FaultSlot`, `Unknown`, `LOCK_KEY`, `WAITED` and the ledger constants of
# crates/hostkeeper-coordinator/src/store/postgres/writer.rs. They are a module of their own because the writer's own
# module names its struct `Writer`, which is also the name of the trait that `write_to` takes.
#
# Differences from the Rust code: the change a commit made is a token the caller chose (`Optional[UInt64]`), as in
# `link.mojo`; the faults a Rust test makes the next commit meet (`Fault`, cfg(test) there) are a slot the writer holds.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_coordinator_store.pg_error import Fail, waited_out

comptime LOCK_KEY: Int = 0x686B63706731
"""The key of the coordinator's advisory lock: a constant that never changes, which the trigger `lease_fenced` of `0001`
names by its two halves."""

comptime LEDGER_KEEP_SECS: Int = 3600
"""How long a row of `tx_ledger` is kept at least. A revival that finds a commit older than this, and its row gone,
refuses to answer that it did not land."""

comptime LEDGER_PURGE_BATCH: Int = 100
"""The most rows of `tx_ledger` one transaction deletes."""

comptime WAITED: StaticString = (
    "a statement of this write ran out its bounded wait (for a lock another transaction held, or for its own run):"
    " nothing of it is written, and the session stays"
)
"""What a statement whose bounded wait ran out is refused with, before the server's text."""

comptime LOST_TEXT: StaticString = "the database session is lost"
"""What a call is refused with at once when the writer holds no session."""


struct WriteFail(Copyable, Equatable, Movable, Writable):
    """Why a write did not commit: `REFUSED` (the server refused a statement or the commit: nothing of it is written,
    and the session stays), `LOST` (the session is lost, or was before the transaction's `COMMIT`: nothing of it is
    written) or `UNKNOWN` (the session was lost while the `COMMIT` of transaction `id` was in flight: it may or may not
    have landed, which the revival settles)."""

    var kind: UInt8
    var why: String
    """What the client said."""
    var id: String
    """The transaction's id, for `UNKNOWN`; empty otherwise."""

    comptime REFUSED: UInt8 = 0
    comptime LOST: UInt8 = 1
    comptime UNKNOWN: UInt8 = 2

    def __init__(out self, kind: UInt8, var why: String, var id: String):
        self.kind = kind
        self.why = why^
        self.id = id^

    @staticmethod
    def refused(why: String) -> WriteFail:
        return WriteFail(WriteFail.REFUSED, why.copy(), String())

    @staticmethod
    def lost(why: String) -> WriteFail:
        return WriteFail(WriteFail.LOST, why.copy(), String())

    @staticmethod
    def unknown(id: String, why: String) -> WriteFail:
        return WriteFail(WriteFail.UNKNOWN, why.copy(), id.copy())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.why == other.why and self.id == other.id

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the text of the failure."""
        writer.write(self.why)


struct Halt(Copyable, Movable, Writable):
    """Why the body of a transaction stopped before its commit: `PG` (a statement failed: the session stays for a
    refusal, and is lost otherwise) or `REFUSE` (the body refused, for the reason given, after a statement the server
    refused or before any: the transaction is rolled back and the session stays)."""

    var kind: UInt8
    var fail: Fail
    var why: String

    comptime PG: UInt8 = 0
    comptime REFUSE: UInt8 = 1

    def __init__(out self, kind: UInt8, var fail: Fail, var why: String):
        self.kind = kind
        self.fail = fail^
        self.why = why^

    @staticmethod
    def pg(fail: Fail) -> Halt:
        return Halt(Halt.PG, fail.copy(), String())

    @staticmethod
    def refuse(why: String) -> Halt:
        return Halt(Halt.REFUSE, Fail.refused(why), why.copy())

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Halt.PG:
            writer.write(self.fail)
        else:
            writer.write(self.why)


struct Fault(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A fault a test makes the writer meet at the commit of its next transaction."""

    var _index: Int

    def __init__(out self, index: Int):
        self._index = index

    comptime NONE = Fault(0)
    comptime LOSE_AFTER_COMMIT = Fault(1)
    """The `COMMIT` lands, and the session ends before its answer is read: a commit of unknown outcome that landed."""
    comptime CANCEL_AT_COMMIT = Fault(2)
    """In place of the `COMMIT`, a statement the server cancels: the answer a `COMMIT` cancelled or out of time is, whose
    outcome is not known; here the transaction did not land."""

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        if self == Fault.NONE:
            writer.write("None")
        elif self == Fault.LOSE_AFTER_COMMIT:
            writer.write("LoseAfterCommit")
        else:
            writer.write("CancelAtCommit")


struct _FaultCell(Movable):
    var mutex: SpinMutex
    var fault: Fault

    def __init__(out self):
        self.mutex = SpinMutex()
        self.fault = Fault.NONE


struct FaultSlot(Copyable, Movable):
    """The fault the next commit of any writer sharing the slot meets, which a test sets."""

    var _cell: ArcPointer[_FaultCell]

    def __init__(out self):
        self._cell = ArcPointer[_FaultCell](_FaultCell())

    def set(self, fault: Fault):
        self._cell[].mutex.lock()
        self._cell[].fault = fault
        self._cell[].mutex.unlock()

    def take(self) -> Fault:
        """The fault set, which is cleared."""
        self._cell[].mutex.lock()
        var fault = self._cell[].fault
        self._cell[].fault = Fault.NONE
        self._cell[].mutex.unlock()
        return fault


struct Unknown(Copyable, Movable):
    """A commit whose `COMMIT` was in flight when its writer's session was lost: its id, its change, and when it began by
    the database's clock (its row's `at_unix`). The ledger purges rows older than `LEDGER_KEEP_SECS`, so a missing row of
    an older one says nothing."""

    var id: String
    var change: Optional[UInt64]
    var begun: Int64

    def __init__(out self, var id: String, change: Optional[UInt64], begun: Int64):
        self.id = id^
        self.change = change
        self.begun = begun


def refusal(text: String, why: String) -> String:
    """The text of a statement the server refused for `why`: led by `WAITED` when its bounded wait ran out."""
    if waited_out(text):
        return String(WAITED) + ": " + why
    return why.copy()


