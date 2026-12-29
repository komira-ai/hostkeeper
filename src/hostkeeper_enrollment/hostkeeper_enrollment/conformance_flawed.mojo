# =============================================================================
# conformance_flawed.mojo -- the fake, wrong in one way each, for the suite's own test.
# =============================================================================
#
# The port of `Defect`, `Broken` and `BrokenSubject` of crates/hostkeeper-enrollment/tests/records.rs: records that are the in-memory
# fake except for one defect, and the subject that holds them (`FlawedSubject`). The suite's own test (tests/test_records_conformance.mojo)
# runs the suite on each and finds that the clause that names the defect fails.
#
# Differences from the Rust:
# - A defect is a type (`Ghost`, `HalfCommit`, ...: sixteen zero-sized structs, and `Down`) that names its code in a `comptime`
#   (`Defect.CODE`), where Rust has an enum value; `Flawed[R, D]` is the decorator over any records `R`, the test uses it over
#   `MemoryRecords`. The state a defect keeps (the hosts in the order written, the keys committed, how often the lock was
#   taken, whether the next commit is told to fail) is one cell shared by every handle a subject opens.
# - `Down` is a defect of its own: every operation fails with `no host down was approved` (Rust `UnknownHost("down")`).
# - `Nth` and `ShortId` are the Mojo port's own (the Rust has no such defect): `Nth` fails the one operation of the records (or of
#   the subject: its `open`, its `fail_next_commit`) that is numbered `_FlawShared.fail_at`, counted from 1, with the failure of
#   `Down`; the suite is run once for each number to show that a failure at any operation fails its clause and no other.
#   `ShortId` lists a request whose id is not 32 bytes, as a store of another kind could.
# - The Rust `Down` is the seventeenth variant of `Defect`; the sixteen others each name the clause they break in the comment
#   of their struct.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_enrollment.conformance import Subject
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.names import HostId, KeyHash
from hostkeeper_enrollment.record_key import MacNonceHash, Record, RecordKey, RecordsLock, Seen
from hostkeeper_enrollment.records import FIRST_SERIAL, Records
from hostkeeper_enrollment.store_errors import StoreError
from hostkeeper_enrollment_store.store import Deny, Host, Issued, MacNonce, Request, Running


trait Defect:
    """One way records can be wrong."""

    comptime CODE: Int
    """The defect's number."""


struct Ghost(Defect):
    """Loads a host that was never written. Breaks `Empty`."""

    comptime CODE = 0


struct HalfCommit(Defect):
    """Writes only the first record of a commit. Breaks `RoundTrip`."""

    comptime CODE = 1


struct Forgetful(Defect):
    """Keeps nothing across an open. Breaks `RoundTrip`."""

    comptime CODE = 2


struct FirstWins(Defect):
    """Keeps the first record of a key; a later commit of it is dropped. Breaks `Overwrite`."""

    comptime CODE = 3


struct Backwards(Defect):
    """Lists the requests backwards. Breaks `RequestsInOrder`."""

    comptime CODE = 4


struct DropsUnknown(Defect):
    """Leaves a request of an unknown state out of the list. Breaks `RequestsInOrder`."""

    comptime CODE = 5


struct Unsorted(Defect):
    """Lists the hosts in the order they were written. Breaks `HostIdsSorted`."""

    comptime CODE = 6


struct SameSerial(Defect):
    """Hands out the same serial every time. Breaks `Serial`."""

    comptime CODE = 7


struct ForgetsReservation(Defect):
    """Takes a serial without writing the request it reserves it in. Breaks `Serial`."""

    comptime CODE = 8


struct WideMark(Defect):
    """The duplicate mark also clears the first heartbeat. Breaks `HostMarks`."""

    comptime CODE = 9


struct WideServing(Defect):
    """The first serving heartbeat also clears the first heartbeat. Breaks `HostMarks`."""

    comptime CODE = 10


struct WideRunning(Defect):
    """What the host runs also clears the first serving heartbeat. Breaks `HostMarks`."""

    comptime CODE = 11


struct WritesWhenFailing(Defect):
    """A commit told to fail writes anyway. Breaks `FailedCommit`."""

    comptime CODE = 12


struct KeepsBeforeUnkeyed(Defect):
    """A commit with a record whose key does not parse writes the records before it. Breaks `Unkeyed`."""

    comptime CODE = 13


struct LockOnce(Defect):
    """The lock is taken once only. Breaks `Lock`."""

    comptime CODE = 14


struct Unchecked(Defect):
    """A write lands whatever became of the records its decision saw. Breaks `Checked`."""

    comptime CODE = 15


struct Down(Defect):
    """Every operation fails. Breaks every clause."""

    comptime CODE = 16


struct Nth(Defect):
    """The operation numbered `fail_at` fails, the others work. Breaks the clause that makes it."""

    comptime CODE = 17


struct ShortId(Defect):
    """Lists the requests with an id that is not 32 bytes long."""

    comptime CODE = 18


struct _FlawShared(Movable):
    """What the defects keep, shared by every handle of one subject."""

    var written: List[HostId]
    """The hosts in the order they were first written (`Unsorted`)."""
    var committed: List[RecordKey]
    """Every key committed (`FirstWins`)."""
    var locks: Int
    """How often the lock was taken (`LockOnce`)."""
    var failing: Bool
    """The next commit is told to fail (`Subject.fail_next_commit`)."""
    var ops: Int
    """How many operations were made so far (`Nth`)."""
    var fail_at: Int
    """The number of the operation that fails (`Nth`); 0 fails none."""

    def __init__(out self):
        self.written = List[HostId]()
        self.committed = List[RecordKey]()
        self.locks = 0
        self.failing = False
        self.ops = 0
        self.fail_at = 0

    def count(mut self) raises StoreError:
        """Counts one operation, and fails it when it is the one numbered `fail_at`."""
        self.ops += 1
        if self.ops == self.fail_at:
            raise _down()

    def forget(mut self):
        self.written = List[HostId]()
        self.committed = List[RecordKey]()
        self.locks = 0


def _down() -> StoreError:
    return StoreError.no_host("down")


def _empty_host() -> Host:
    """A host as a record of nothing: what a ghost loads."""
    return Host(
        schema=UInt32(0),
        host_id=String(),
        key_hash=List[UInt8](),
        machine_id=String(),
        role=String(),
        services=List[String](),
        duplicate=False,
        first_heartbeat_unix=Optional[UInt64](),
        first_serving_unix=Optional[UInt64](),
        running=Optional[Running](),
        host_group=String(),
        moving_from=Optional[String](),
        facts_generation=Optional[UInt64](),
    )


def _holds_key(keys: List[RecordKey], key: RecordKey) -> Bool:
    for i in range(len(keys)):
        if keys[i] == key:
            return True
    return False


struct Flawed[R: Records, D: Defect](Records, Copyable, Movable, Writable):
    """`R` with the defect `D`."""

    var inner: Self.R
    var shared: ArcPointer[_FlawShared]

    def __init__(out self, var inner: Self.R, var shared: ArcPointer[_FlawShared]):
        self.inner = inner^
        self.shared = shared^

    def _up(self) raises StoreError:
        if Self.D.CODE == Down.CODE:
            raise _down()
        if Self.D.CODE == Nth.CODE:
            self.shared[].count()

    def lock(self) raises StoreError -> RecordsLock:
        self._up()
        if Self.D.CODE == LockOnce.CODE:
            var taken = self.shared[].locks
            self.shared[].locks += 1
            if taken > 0:
                raise _down()
        return self.inner.lock()

    def place(self, key: RecordKey) -> String:
        return self.inner.place(key)

    def request(self, id: KeyHash) raises StoreError -> Optional[Request]:
        self._up()
        return self.inner.request(id)

    def requests(self) raises StoreError -> List[Request]:
        self._up()
        var listed = self.inner.requests()
        if Self.D.CODE == ShortId.CODE:
            var cut = List[Request]()
            for i in range(len(listed)):
                var short = listed[i].copy()
                short.request_id = List[UInt8]()
                cut.append(short^)
            return cut^
        if Self.D.CODE == Backwards.CODE:
            var reversed = List[Request]()
            for i in range(len(listed)):
                reversed.append(listed[len(listed) - 1 - i].copy())
            return reversed^
        if Self.D.CODE == DropsUnknown.CODE:
            var kept = List[Request]()
            for i in range(len(listed)):
                if listed[i].state.value <= 5:
                    kept.append(listed[i].copy())
            return kept^
        return listed^

    def issued(self, id: KeyHash) raises StoreError -> Optional[Issued]:
        self._up()
        return self.inner.issued(id)

    def host(self, host: HostId) raises StoreError -> Optional[Host]:
        self._up()
        var found = self.inner.host(host)
        if Self.D.CODE == Ghost.CODE and not found:
            return Optional[Host](_empty_host())
        return found^

    def host_ids(self) raises StoreError -> List[HostId]:
        self._up()
        if Self.D.CODE == Unsorted.CODE:
            return self.shared[].written.copy()
        return self.inner.host_ids()

    def deny(self, host: HostId) raises StoreError -> Optional[Deny]:
        self._up()
        return self.inner.deny(host)

    def mac_nonce(self, hash: MacNonceHash) raises StoreError -> Optional[MacNonce]:
        self._up()
        return self.inner.mac_nonce(hash)

    def commit(self, seen: List[Seen], records: List[Record]) raises StoreError:
        self._up()
        var checked = List[Seen]()
        if Self.D.CODE != Unchecked.CODE:
            checked = seen.copy()
        var failing = self.shared[].failing
        self.shared[].failing = False
        var kept = records.copy()
        if Self.D.CODE == HalfCommit.CODE:
            while len(kept) > 1:
                _ = kept.pop()
        elif Self.D.CODE == FirstWins.CODE:
            var fresh = List[Record]()
            for i in range(len(kept)):
                var key = Optional[RecordKey]()
                try:
                    key = Optional[RecordKey](kept[i].key())
                except:
                    pass
                if not key:
                    fresh.append(kept[i].copy())
                    continue
                var new = not _holds_key(self.shared[].committed, key.value())
                self.shared[].committed.append(key.take())
                if new:
                    fresh.append(kept[i].copy())
            kept = fresh^
        elif Self.D.CODE == KeepsBeforeUnkeyed.CODE:
            var good = List[Record]()
            for i in range(len(kept)):
                try:
                    _ = kept[i].key()
                except:
                    break
                good.append(kept[i].copy())
            if len(good) < len(kept):
                self.inner.commit(checked, good)
        for i in range(len(kept)):
            var key = Optional[RecordKey]()
            try:
                key = Optional[RecordKey](kept[i].key())
            except:
                pass
            if key and key.value().kind == RecordKey.HOST:
                var host = kept[i].host_id.value().copy()
                var known = False
                for j in range(len(self.shared[].written)):
                    if self.shared[].written[j] == host:
                        known = True
                if not known:
                    self.shared[].written.append(host^)
        if failing:
            if Self.D.CODE == WritesWhenFailing.CODE:
                self.inner.commit(checked, kept)
            raise _down()
        self.inner.commit(checked, kept)

    def take_serial(self, seen: List[Seen], reserving: Optional[Request]) raises StoreError -> UInt64:
        self._up()
        if Self.D.CODE == SameSerial.CODE:
            return FIRST_SERIAL
        if Self.D.CODE == ForgetsReservation.CODE:
            return self.inner.take_serial(seen, Optional[Request]())
        if Self.D.CODE == Unchecked.CODE:
            return self.inner.take_serial(List[Seen](), reserving)
        return self.inner.take_serial(seen, reserving)

    def set_first_heartbeat(self, host: Host, at_unix: UInt64) raises StoreError:
        self._up()
        if Self.D.CODE == Unchecked.CODE:
            var heard = host.copy()
            heard.first_heartbeat_unix = Optional[UInt64](at_unix)
            var writes = List[Record]()
            writes.append(Record.of_host_message(heard))
            self.inner.commit(List[Seen](), writes)
            return
        self.inner.set_first_heartbeat(host, at_unix)

    def set_first_serving(self, host: Host, at_unix: UInt64) raises StoreError:
        self._up()
        if Self.D.CODE == WideServing.CODE:
            var cleared = host.copy()
            cleared.first_heartbeat_unix = Optional[UInt64]()
            self.inner.set_first_serving(cleared, at_unix)
            return
        self.inner.set_first_serving(host, at_unix)

    def set_running(self, host: Host, running: Running) raises StoreError:
        self._up()
        if Self.D.CODE == WideRunning.CODE:
            var cleared = host.copy()
            cleared.first_serving_unix = Optional[UInt64]()
            self.inner.set_running(cleared, running)
            return
        self.inner.set_running(host, running)

    def set_duplicate(self, host: Host) raises StoreError:
        self._up()
        if Self.D.CODE == WideMark.CODE:
            var cleared = host.copy()
            cleared.first_heartbeat_unix = Optional[UInt64]()
            self.inner.set_duplicate(cleared)
            return
        self.inner.set_duplicate(host)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Flawed(", self.inner, ")")


struct _SubjectCell(Movable):
    """What a subject holds: the fake, and what the defects keep."""

    var inner: MemoryRecords
    var shared: ArcPointer[_FlawShared]

    def __init__(out self):
        self.inner = MemoryRecords()
        self.shared = ArcPointer[_FlawShared](_FlawShared())


struct FlawedSubject[D: Defect](Subject):
    """A subject over the fake with the defect `D`: every open is the same records (a new, empty set for `Forgetful`)."""

    comptime R = Flawed[MemoryRecords, Self.D]

    var cell: ArcPointer[_SubjectCell]

    def __init__(out self):
        self.cell = ArcPointer[_SubjectCell](_SubjectCell())

    def open(self) raises StoreError -> Flawed[MemoryRecords, Self.D]:
        if Self.D.CODE == Nth.CODE:
            self.cell[].shared[].count()
        if Self.D.CODE == Forgetful.CODE:
            self.cell[].inner = MemoryRecords()
            self.cell[].shared[].forget()
        return Flawed[MemoryRecords, Self.D](self.cell[].inner.copy(), self.cell[].shared.copy())

    def fail_next_commit(self) raises StoreError:
        if Self.D.CODE == Nth.CODE:
            self.cell[].shared[].count()
        self.cell[].shared[].failing = True
