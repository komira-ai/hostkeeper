# =============================================================================
# records.mojo -- the port of records the enrollment store keeps its state through, and the constants the store shares.
# =============================================================================
#
# The port of crates/hostkeeper-enrollment/src/enroll/records/mod.rs (the `Records` trait; the types it uses are
# record_key.mojo) and of the constants of enroll/{mod,store,bmc,poll,mac_nonce,rows}.rs.
#
# A record is one of the store's messages (`hostkeeper_enrollment_store`): a request, an issued certificate, a host, a deny
# row, a Mac nonce and the serial counter. The store reads them through `Records`, checks every value it reads (a state it
# does not know, a key that is not the one a request's id names, a host id outside its grammar), and writes them in
# `Records.commit`. Every write says what the decision it records read (`Seen`): each record, as it was read or as absent;
# the write lands only when every one of them still is so, and is refused `StoreError.RACED`, with nothing written, when
# another writer changed one in between. There are two implementations in the repository: `MemoryRecords` (memory_records.mojo)
# and the coordinator's database (`PgRecords`, hostkeeper_coordinator_store), the file records of Rust not being ported
# (Decision D5). `conformance.mojo` is the contract every implementation is held to.
#
# Differences from the Rust trait (they are the Mojo shape of the same calls):
# - The trait is `Copyable`: an implementation is a handle on shared records, so a copy is another writer over the same
#   records (the Rust `Arc<dyn Records>`); and `Writable`, the Rust `fmt::Debug` bound (a store writes its records' name).
# - Every method takes `self`: the in-memory fake keeps its state in a shared cell, the database in its connection pool.
# - `requests` answers the requests alone, in the order of their ids (each carries its `request_id`); Rust answers
#   `(KeyHash, Request)` pairs.
# - `place` answers a `String`; `lock` answers a `RecordsLock` value.
# - `set_first_heartbeat`, `set_first_serving`, `set_running` and `set_duplicate` take the host message as the store
#   loaded it (as Rust does) and raise `StoreError.RACED` when the host's record no longer is that message. They answer
#   nothing.
# - There is no `Persist` item and no `files` module: `commit` takes the records as `List[Record]`.
# =============================================================================

from hostkeeper_enrollment.names import HostId, KeyHash
from hostkeeper_enrollment.record_key import MacNonceHash, Record, RecordKey, RecordsLock, Seen
from hostkeeper_enrollment.store_errors import StoreError
from hostkeeper_enrollment_store.store import Deny, Host, Issued, MacNonce, Request, Running

comptime SCHEMA: UInt32 = 1
"""The schema this release writes and the newest it reads (`rows::SCHEMA`)."""
comptime FIRST_SERIAL: UInt64 = 2
"""The first serial the store hands out: 1 is the CA's own (`CA_SERIAL`)."""
comptime LIVE_WINDOW_SECS: UInt64 = 600
"""How long after a heartbeat a host counts as live (`LIVE_WINDOW_SECS`): two daemons heard inside it on one id are a
duplicate."""
comptime DEFAULT_MAX_PENDING: Int = 256
"""How many requests may wait for an operator, unless a store is given another cap."""
comptime BMC_REMEMBERED_SECS: UInt64 = 600
"""How long a BMC report is remembered (`BMC_REMEMBERED_SECS`)."""
comptime MAC_NONCE_VALID_SECS: UInt64 = 3600
"""How long a Mac nonce is good for after its issue, in seconds: one hour."""
comptime MIN_NONCE_BYTES: Int = 16
"""The shortest poll nonce."""
comptime MAX_NONCE_BYTES: Int = 64
"""The longest poll nonce."""
comptime DECISION_RUNS: Int = 3
"""How many runs a decision gets when another writer's change refuses its write: two refused runs and the run that reads
what the others left."""


trait Records(Copyable, Deinitable, Movable, Writable):
    """Where the enrollment store's records are durable.

    Every load returns a record exactly as the last commit that wrote it left it, and none for one never written: a record is
    never deleted. A write is durable when it returns. The store calls every write, and every read it decides by, under
    `lock`; every write lands only when what its decision read is unchanged (`Seen`), and is refused `StoreError.RACED`,
    writing nothing, when it is not.
    """

    def lock(self) raises StoreError -> RecordsLock:
        """Keeps other writers off the records while the store decides and writes, or, for records whose writes check what was
        read (`RecordsLock.none`), nothing."""
        ...

    def place(self, key: RecordKey) -> String:
        """Where `key` is kept, as an error about it names it: the name of the record."""
        ...

    def request(self, id: KeyHash) raises StoreError -> Optional[Request]:
        """The request `id`."""
        ...

    def requests(self) raises StoreError -> List[Request]:
        """Every request, in the order of their ids. The store checks every one it is given, whatever it then looks for."""
        ...

    def issued(self, id: KeyHash) raises StoreError -> Optional[Issued]:
        """The issued certificate of request `id`."""
        ...

    def host(self, host: HostId) raises StoreError -> Optional[Host]:
        """The host `host`."""
        ...

    def host_ids(self) raises StoreError -> List[HostId]:
        """The ids of every host, sorted."""
        ...

    def deny(self, host: HostId) raises StoreError -> Optional[Deny]:
        """The deny row of `host`."""
        ...

    def mac_nonce(self, hash: MacNonceHash) raises StoreError -> Optional[MacNonce]:
        """The Mac nonce of SHA-256 `hash`, with the request that consumed it, if one did."""
        ...

    def commit(self, seen: List[Seen], records: List[Record]) raises StoreError:
        """Writes `records`, each over the record of its key, in one commit, when every record of `seen` still is as it was
        seen; a record of `records` whose key `seen` names absent is written only where none is.

        Raises `StoreError.RACED` when a record of `seen` is not as seen (nothing is written), `StoreError.UNKEYED` for a
        record whose key does not parse (`Record.key`), another `StoreError` when they cannot be written. What a failed commit
        leaves is the implementation's to say; the fake keeps all or nothing.
        """
        ...

    def take_serial(self, seen: List[Seen], reserving: Optional[Request]) raises StoreError -> UInt64:
        """Takes the next serial (`FIRST_SERIAL` when none was taken) and records the one after it, when every record of
        `seen` still is as it was seen; with `reserving`, also writes that request with its `serial` set to the one taken.
        The serial is never taken again once this returns.

        Raises `StoreError.RACED` when a record of `seen` is not as seen: no serial is taken and nothing is written.
        """
        ...

    def set_first_heartbeat(self, host: Host, at_unix: UInt64) raises StoreError:
        """Writes `host`, as the store loaded it, with its first heartbeat at `at_unix`, when the host's record still is
        `host`; `StoreError.RACED` when it is not: nothing is written."""
        ...

    def set_first_serving(self, host: Host, at_unix: UInt64) raises StoreError:
        """Writes `host`, as the store loaded it, serving since `at_unix`, when the host's record still is `host`;
        `StoreError.RACED` when it is not: nothing is written."""
        ...

    def set_running(self, host: Host, running: Running) raises StoreError:
        """Writes `host`, as the store loaded it, with `running` as what its daemon said it runs, when the host's record
        still is `host`; `StoreError.RACED` when it is not: nothing is written."""
        ...

    def set_duplicate(self, host: Host) raises StoreError:
        """Writes `host`, as the store loaded it, marked duplicate, when the host's record still is `host`;
        `StoreError.RACED` when it is not: nothing is written."""
        ...
