# =============================================================================
# memory_records.mojo -- the records in memory, for tests that need no database.
# =============================================================================
#
# The port of crates/hostkeeper-enrollment/src/enroll/records/memory.rs (`MemoryRecords`).
#
# A commit is all or nothing, as a database transaction is: every record of it is written, or, when it fails, none. Every call of
# the `Records` port but `place` is one numbered operation, counted from 1, and the one numbered `fail_at` fails and changes
# nothing, so a test can stop the store at any call as a lost database would. A write checks what its decision saw (`Seen`) before
# it writes, and `Interleaving` runs another writer's decision just before that check, so a test can put another coordinator's write
# between a decision's reads and its own write.
#
# Differences from the Rust:
# - `MemoryRecords` is a handle: its copies share one set of records through an `ArcPointer` cell (the Rust `Arc<MemoryRecords>`),
#   so a store made again over a copy is the store after a restart, and two stores over copies are two coordinators over one
#   database. There is no mutex: no thread runs two calls at once in this step.
# - The records are two lists in the order of their keys (the Rust `BTreeMap<RecordKey, Record>`), searched by halving.
# - `interleave(closure)` is the wrapper `Interleaving[H, R]` and the trait `Interleave`: Mojo has no closure a struct can keep
#   and copy, so another writer's write is a small struct (`H`) that holds what it needs and runs in `run` of `Interleave`. `push`
#   queues one; each queued hook runs once, in the order pushed, just before the next write of the wrapper checks what its
#   decision saw: a commit, a serial taken or a host mark; a read is not a write. The hook's own writes go through its own store
#   over the plain records, not through the wrapper, so they run no hook (Rust's "none before a write `write` itself makes");
#   what the hook does counts as it would at any time. A record a write holds whose key does not parse is refused before
#   a hook runs, as in Rust.
# - `fail_at(n)` fails the operation numbered `n` of all operations counted since the records were made (or `reset_count`); 0
#   fails nothing. `count()` is how many were asked for, the failed one included.
# - `forget` (testing: a record another release's writer never wrote) removes a record without counting an operation: the
#   store's records are otherwise never deleted.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_enrollment.names import HostId, KeyHash
from hostkeeper_enrollment.record_key import MacNonceHash, Record, RecordKey, RecordsLock, Seen
from hostkeeper_enrollment.records import FIRST_SERIAL, Records, SCHEMA
from hostkeeper_enrollment.rows import check_schema
from hostkeeper_enrollment.store_errors import StoreError
from hostkeeper_enrollment_store.store import Deny, Host, Issued, MacNonce, Request, Running, SerialCounter


def host_id_of(host: Host) raises StoreError -> HostId:
    """The id a host record is kept under, read from its `host_id` text (`StoreError.UNKEYED` when it does not parse)."""
    try:
        return HostId.parse(host.host_id)
    except:
        raise StoreError.unkeyed("host")


struct _Held(Movable):
    """What the fake holds: every record, by its key, in the order of the keys, and the next serial (none until one is
    taken); and the counting of operations."""

    var keys: List[RecordKey]
    var records: List[Record]
    var count: Int
    var fail_at: Int

    def __init__(out self):
        self.keys = List[RecordKey]()
        self.records = List[Record]()
        self.count = 0
        self.fail_at = 0

    def lower_bound(self, key: RecordKey) -> Int:
        """The index of the first key not below `key`."""
        var low = 0
        var high = len(self.keys)
        while low < high:
            var middle = (low + high) // 2
            if self.keys[middle] < key:
                low = middle + 1
            else:
                high = middle
        return low

    def find(self, key: RecordKey) -> Int:
        """The index of `key`, or -1."""
        var at = self.lower_bound(key)
        if at < len(self.keys) and self.keys[at] == key:
            return at
        return -1

    def get(self, key: RecordKey) -> Optional[Record]:
        """The record kept under `key`."""
        var at = self.find(key)
        if at < 0:
            return Optional[Record]()
        return Optional[Record](self.records[at].copy())

    def put(mut self, key: RecordKey, record: Record):
        """Keeps `record` under `key`, over what was there."""
        var at = self.lower_bound(key)
        if at < len(self.keys) and self.keys[at] == key:
            self.records[at] = record.copy()
            return
        self.keys.insert(at, key.copy())
        self.records.insert(at, record.copy())


struct MemoryRecords(Records, Copyable, Movable, Writable):
    """The records in memory. Copies of a `MemoryRecords` see one set of records: a store made again over a copy is the
    store after a restart."""

    var cell: ArcPointer[_Held]

    def __init__(out self):
        """Records that hold nothing, failing nothing until told to."""
        self.cell = ArcPointer[_Held](_Held())

    def fail_at(self, n: Int):
        """Fails the operation numbered `n` (counted from 1 since these records were made or `reset_count`); 0 fails
        nothing."""
        self.cell[].fail_at = n

    def count(self) -> Int:
        """How many operations were asked for so far, the failed one included."""
        return self.cell[].count

    def reset_count(self):
        """Starts counting operations again from 0."""
        self.cell[].count = 0

    def forget(self, key: RecordKey):
        """Removes the record kept under `key`, as no writer of the store does (a test's way to leave the records as another
        release's writer, or a lost row, would). It counts no operation."""
        var at = self.cell[].find(key)
        if at >= 0:
            _ = self.cell[].keys.pop(at)
            _ = self.cell[].records.pop(at)

    def _step(self, what: String) raises StoreError:
        """Counts one operation, `what`, and fails it when it is the chosen one."""
        self.cell[].count += 1
        var n = self.cell[].count
        if n == self.cell[].fail_at:
            raise StoreError.io(String("memory/") + what, String("injected failure at operation ") + String(n))

    def _checked(self, seen: List[Seen]) raises StoreError:
        """Checks that every record of `seen` is as seen."""
        for i in range(len(seen)):
            var current = self.cell[].get(seen[i].key)
            if not seen[i].holds(current):
                raise StoreError.raced(self.place(seen[i].key))

    def lock(self) raises StoreError -> RecordsLock:
        self._step("lock")
        return RecordsLock.in_process()

    def place(self, key: RecordKey) -> String:
        return key.place()

    def request(self, id: KeyHash) raises StoreError -> Optional[Request]:
        self._step("request")
        var held = self.cell[].get(RecordKey.request(id))
        if held and held.value().kind == Record.REQUEST:
            return held.value().request.copy()
        return Optional[Request]()

    def requests(self) raises StoreError -> List[Request]:
        self._step("requests")
        var out = List[Request]()
        for i in range(len(self.cell[].keys)):
            if self.cell[].keys[i].kind == RecordKey.REQUEST:
                out.append(self.cell[].records[i].request.value().copy())
        return out^

    def issued(self, id: KeyHash) raises StoreError -> Optional[Issued]:
        self._step("issued")
        var held = self.cell[].get(RecordKey.issued(id))
        if held and held.value().kind == Record.ISSUED:
            return held.value().issued.copy()
        return Optional[Issued]()

    def host(self, host: HostId) raises StoreError -> Optional[Host]:
        self._step("host")
        var held = self.cell[].get(RecordKey.host_key(host))
        if held and held.value().kind == Record.HOST:
            return held.value().host.copy()
        return Optional[Host]()

    def host_ids(self) raises StoreError -> List[HostId]:
        self._step("hosts")
        var out = List[HostId]()
        for i in range(len(self.cell[].keys)):
            if self.cell[].keys[i].kind == RecordKey.HOST:
                out.append(self.cell[].records[i].host_id.value().copy())
        return out^

    def deny(self, host: HostId) raises StoreError -> Optional[Deny]:
        self._step("deny")
        var held = self.cell[].get(RecordKey.deny(host))
        if held and held.value().kind == Record.DENY:
            return held.value().deny.copy()
        return Optional[Deny]()

    def mac_nonce(self, hash: MacNonceHash) raises StoreError -> Optional[MacNonce]:
        self._step("mac nonce")
        var held = self.cell[].get(RecordKey.mac_nonce(hash))
        if held and held.value().kind == Record.MAC_NONCE:
            return held.value().mac_nonce.copy()
        return Optional[MacNonce]()

    def commit(self, seen: List[Seen], records: List[Record]) raises StoreError:
        var keys = List[RecordKey]()
        for i in range(len(records)):
            keys.append(records[i].key())
        self._step("commit")
        self._checked(seen)
        for i in range(len(records)):
            self.cell[].put(keys[i], records[i])

    def take_serial(self, seen: List[Seen], reserving: Optional[Request]) raises StoreError -> UInt64:
        var key = RecordKey.serial()
        if reserving:
            key = Record.of_request(reserving.value()).key()
        self._step("serial")
        self._checked(seen)
        var next = FIRST_SERIAL
        var held = self.cell[].get(RecordKey.serial())
        if held and held.value().kind == Record.SERIAL:
            var counter = held.value().serial.value().copy()
            check_schema(RecordKey.serial().place(), counter.schema)
            next = counter.next
        self.cell[].put(RecordKey.serial(), Record.of_serial(SerialCounter(SCHEMA, next + 1)))
        if reserving:
            var request = reserving.value().copy()
            request.serial = next
            self.cell[].put(key, Record.of_request(request))
        return next

    def _mark(self, host: Host, marked: Host) raises StoreError:
        """A commit of `marked` over `host` as the store loaded it."""
        var id = host_id_of(host)
        var seen = List[Seen]()
        seen.append(Seen.of(RecordKey.host_key(id), Record.of_host(id, host)))
        var writes = List[Record]()
        writes.append(Record.of_host(id, marked))
        self.commit(seen, writes)

    def set_first_heartbeat(self, host: Host, at_unix: UInt64) raises StoreError:
        var marked = host.copy()
        marked.first_heartbeat_unix = Optional[UInt64](at_unix)
        self._mark(host, marked)

    def set_first_serving(self, host: Host, at_unix: UInt64) raises StoreError:
        var marked = host.copy()
        marked.first_serving_unix = Optional[UInt64](at_unix)
        self._mark(host, marked)

    def set_running(self, host: Host, running: Running) raises StoreError:
        var marked = host.copy()
        marked.running = Optional[Running](running.copy())
        self._mark(host, marked)

    def set_duplicate(self, host: Host) raises StoreError:
        var marked = host.copy()
        marked.duplicate = True
        self._mark(host, marked)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("MemoryRecords")


# =============================================================================
# Another writer's decisions, run before a write.
# =============================================================================


trait Interleave(Copyable, Deinitable, Movable):
    """Another writer's write: run once, just before the next write of an `Interleaving` checks what its decision saw."""

    def run(mut self) raises StoreError:
        """Makes the other writer's write (through its own store over the same records)."""
        ...


struct _Queue[H: Interleave](Movable):
    """The queued hooks, and whether one is running."""

    var hooks: List[Self.H]
    var running: Bool

    def __init__(out self):
        self.hooks = List[Self.H]()
        self.running = False


struct Interleaving[H: Interleave, R: Records](Records, Copyable, Movable, Writable):
    """`R` with another writer's decisions run before its writes: `push` a hook, and it runs once, before the next commit, serial
    taken or host mark of this wrapper checks what its decision saw. A hook's own writes go through its own store over `R`, so
    they run no hook. Copies share the queue."""

    var inner: Self.R
    var hooks: ArcPointer[_Queue[Self.H]]

    def __init__(out self, var inner: Self.R):
        self.inner = inner^
        self.hooks = ArcPointer[_Queue[Self.H]](_Queue[Self.H]())

    def push(self, var hook: Self.H):
        """Queues `hook`: it runs once, after the hooks queued before it, before a write that checks what it saw."""
        self.hooks[].hooks.append(hook^)

    def _run_next(self) raises StoreError:
        """Runs the next queued hook, if any and none is running (a hook's own writes run none)."""
        if self.hooks[].running or len(self.hooks[].hooks) == 0:
            return
        self.hooks[].running = True
        var next = self.hooks[].hooks.pop(0)
        try:
            next.run()
        except e:
            self.hooks[].running = False
            raise e^
        self.hooks[].running = False

    def lock(self) raises StoreError -> RecordsLock:
        return self.inner.lock()

    def place(self, key: RecordKey) -> String:
        return self.inner.place(key)

    def request(self, id: KeyHash) raises StoreError -> Optional[Request]:
        return self.inner.request(id)

    def requests(self) raises StoreError -> List[Request]:
        return self.inner.requests()

    def issued(self, id: KeyHash) raises StoreError -> Optional[Issued]:
        return self.inner.issued(id)

    def host(self, host: HostId) raises StoreError -> Optional[Host]:
        return self.inner.host(host)

    def host_ids(self) raises StoreError -> List[HostId]:
        return self.inner.host_ids()

    def deny(self, host: HostId) raises StoreError -> Optional[Deny]:
        return self.inner.deny(host)

    def mac_nonce(self, hash: MacNonceHash) raises StoreError -> Optional[MacNonce]:
        return self.inner.mac_nonce(hash)

    def commit(self, seen: List[Seen], records: List[Record]) raises StoreError:
        for i in range(len(records)):
            _ = records[i].key()
        self._run_next()
        self.inner.commit(seen, records)

    def take_serial(self, seen: List[Seen], reserving: Optional[Request]) raises StoreError -> UInt64:
        if reserving:
            _ = Record.of_request(reserving.value()).key()
        self._run_next()
        return self.inner.take_serial(seen, reserving)

    def set_first_heartbeat(self, host: Host, at_unix: UInt64) raises StoreError:
        _ = host_id_of(host)
        self._run_next()
        self.inner.set_first_heartbeat(host, at_unix)

    def set_first_serving(self, host: Host, at_unix: UInt64) raises StoreError:
        _ = host_id_of(host)
        self._run_next()
        self.inner.set_first_serving(host, at_unix)

    def set_running(self, host: Host, running: Running) raises StoreError:
        _ = host_id_of(host)
        self._run_next()
        self.inner.set_running(host, running)

    def set_duplicate(self, host: Host) raises StoreError:
        _ = host_id_of(host)
        self._run_next()
        self.inner.set_duplicate(host)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Interleaving(", self.inner, ")")
