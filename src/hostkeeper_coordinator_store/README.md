# hostkeeper_coordinator_store

The coordinator's store in Mojo: the port of the `store` module of the Rust crate `hostkeeper-coordinator`
(`crates/hostkeeper-coordinator/src/store`), step H8 of [the design page](../../docs/design/mojo-hostkeeper.md), with the records
the store holds. The Rust crate stays the one a release ships; this package is built and tested beside it. The files backend is
not ported. Each name is imported from the module that defines it (`from hostkeeper_coordinator_store.audit import Query`).

- Errors and helpers: `errors`, `errors_accounts`, `errors_backend`, `errors_layout` (the errors every call can fail with, each
  the Rust text word for word), `database_error` (why the Postgres store could not be opened), `ordered` (`OrderedMap` and
  `OrderedSet`, Rust's `BTreeMap<String, V>` and `BTreeSet<String>`), `_json` (the JSON the store keeps, read and written as serde
  does), `_debug` (Rust's `{:?}` of a string), `state_json`, `table_of`.
- The state records: `desired`, `desired_file`, `role_limits`, `registry`, `releases`, `write_record` (the desired state, its
  file's text and the records of a service's writes), `ops_state` (everything the operations state holds), `assignment`,
  `force`, `groups_marks`, `halts`, `holds`, `inventory`, `rollouts`, `trusted_publishers`, `maintenance_runs`, `policy`,
  `policy_maintenance`, `host_groups`, `repositories`, `verdicts`, `accounts`, `layout`, `layout_types`, `layout_device`,
  `layout_sled`, `audit` (the audit entry, line, `Filter` and `Query`).
- The migrations: `migrate` (the shipped set, its checks and the runner), `migrate_lint` (the statement splitter and the lint's
  rules), `_migrations_a`, `_migrations_b`, `_migrations_c` (the generated text of the migrations).
- The Postgres client: `dsn` (the connection string of `--database-dsn-file`), `session` (one session, checked when it connects),
  `pool` (the pool of writing sessions), `writer`, `writer_types` (a writing session: transactions with a ledger row, loss and
  revival), `link` (the state of the writing sessions as every caller sees it), `pg_error` (how a client error is read and told),
  `on_writer` (a job on a writer unless the store is lost), `writers` (the writers' lock, which its holder may take again).
- The row protocols: `rows` (the rows of the tables as values, and the statements that write them), `at`, `generations`,
  `state_desired`, `state_ops_of`, `state_ops_rows`, `rows_groups`, `rows_groups_ops`, `rows_maintenance`, `rows_small`,
  `ops_cells`, `parts` (the parts of the state as rows, read whole in one snapshot), `queue_seq` (the number a desired version is
  set under), `fleet_rows` (a heartbeat kept as the host's row, its bakes and orders), `beat`, `instance` (this instance's row).
- The Backend surface: `backend` (the Backend, what it loads, its health), `commit` (one change, and what a commit of unknown
  outcome turned out to be), `edit` (one edit as one transaction: its `Part`s, `Scope`s and lock order), `decision` (a
  heartbeat's deciding transaction), `beat`.
- The fake and the conformance suite: `fake` (the in-memory Backend), `conformance` (the contract of a Backend as one suite run
  against every implementation), `conformance_data` (the states the suite commits), `conformance_flawed` (the fake wrong in one
  way each, for the suite's own test).
- The Postgres store: `store_core` (what the handles of one store share), `pg_edit` (an edit as one transaction on a writing
  session), `landing` (what a commit of unknown outcome that landed gives memory), `postgres_audit` (the audit lines' statement and
  reads), `postgres_open` (the start: sessions, lock, migrations, epoch, load), `postgres` (the store behind the Backend), `decide`,
  `decide_rows` (a heartbeat's decision on a writing session, and what it reads of the fleet's rows under the gate).
- The enrollment store's records on the store's tables (step H10): `pg_records` (`PgRecords`, the `Records` port of
  `hostkeeper_enrollment` over the sessions of a `Postgres` store: `PgRecords.over(store)`), `pg_records_rows` (the rows, the
  statements and where each record is kept).

- The stores over a Backend (step H9): `ops_store` (the operations store: its changes, memory first or storage first, the audit-only
  line and the changes pending), `ops_pending` (the pending changes' data and their marker file), `desired_store`, `desired_edit`
  (the desired-state store and a change staged on it), `via` (the commit an edit makes through the backend), `audit_actions` (the
  names of the audit entries and the audit-only ones), `unix_clock`, `facts_generations`, `inventory_window` (the approval window of an
  inventory record). A change is begun and landed in two calls (`open_change`, `land`), where the Rust passes a closure.

Every error writes the Rust text word for word, but where only a library's own message differs. The differences from the Rust a
user of the package meets:

- A `postgres://` URL is refused as malformed: komira's client has one host and no URL parser, so a connection string is
  `key=value` pairs alone (`dsn`).
- There is no thread per writing session: a job runs inline on the thread that calls the pool, under the writer's lease (`pool`,
  `writer`).
- A release keeps its canonical JSON verbatim: Mojo has no proto3 JSON codec, so the `targets` are kept as text and compared as
  text (`releases`).
- A database error's text lacks the table, constraint and `where` fields of the Rust text: komira's client does not carry them
  (`pg_error`).

The tests named `test_pg_*` start a Postgres server of their own (`src/hostkeeper_testdb`); the examples below need none.

## Examples

A connection string is `key=value` pairs; it makes the configuration of a session, and a URL is refused:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_coordinator_store.dsn import TIMEOUTS, Dsn, DsnError, DsnErrorKind

var config = Dsn.parse("host=db.example port=6543 user=ana password=pw dbname=hk").config(TIMEOUTS)
var host = config.host.copy()
var port = config.port
var database = config.database.copy()
assert_equal(host, "db.example")
assert_equal(port, UInt16(6543))
assert_equal(database, "hk")

var refused = False
try:
    _ = Dsn.parse("postgres://ana@db.example/hk")
except e:
    refused = e.kind == DsnErrorKind.MALFORMED
assert_true(refused)
```

An ops state reads from its JSON and writes back the same text:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.ops_state import OpsState

var text = '{"schema":1,"hosts":{"n1":{"labels":{"zone":"a"}}},"excluded":[],"services":{},"audit":[]}'
var state = OpsState.from_json(parse_document(text))
assert_equal(len(state.hosts), 1)
assert_equal(write_text(state.to_json()), text)
assert_equal(write_text(OpsState().to_json()), '{"schema":1,"hosts":{},"excluded":[],"services":{},"audit":[]}')
```

A commit to the in-memory backend is what `load` gives back:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.commit import Commit, Pair
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.ops_state import OpsState

var after = OpsState.from_json(
    parse_document('{"schema":1,"hosts":{"n1":{"labels":{}}},"excluded":[],"services":{},"audit":[]}')
)
var change = Commit()
change.ops = Optional[Pair[OpsState]](Pair[OpsState](OpsState(), after.copy()))
var fake = Fake()
fake.commit(change)
assert_equal(fake.commits(), 1)
assert_true(fake.load().ops == after)
```

The fake and the Postgres store are one `Backend`, so code written over the trait runs on either. `open_store` opens the
Postgres store and checks what it is given before it connects, so these refusals need no server:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_oidc.testing import SettableClock
from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.commit import Commit, Pair
from hostkeeper_coordinator_store.database_error import DatabaseError
from hostkeeper_coordinator_store.dsn import Dsn
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.migrate import Retry
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.postgres import open_store
from hostkeeper_coordinator_store.postgres_open import Options

def hosts_after[B: Backend](store: B, change: Commit) raises -> Int:
    store.commit(change)
    return len(store.load().ops.hosts)

var after = OpsState.from_json(
    parse_document('{"schema":1,"hosts":{"n1":{"labels":{}}},"excluded":[],"services":{},"audit":[]}')
)
var change = Commit()
change.ops = Optional[Pair[OpsState]](Pair[OpsState](OpsState(), after.copy()))
assert_equal(hosts_after(Fake(), change), 1)

var dsn = Dsn.parse("host=db.example user=hk dbname=hk sslmode=disable")
var no_pool = Options(0, Retry(defaults=True), 3_600_000, "a-release", "", 30_000, Timing.of(30, 30))
var refused = False
try:
    _ = open_store(dsn, no_pool, "coordinator-1", 1_900_000_000, SettableClock(0))
except e:
    refused = e.kind == DatabaseError.REFUSED
    assert_equal(
        String(e),
        "the database refused the coordinator: --database-pool: the pool holds at least one writing session",
    )
assert_true(refused)

var pool = Options(4, Retry(defaults=True), 3_600_000, "a-release", "", 30_000, Timing.of(30, 30))
var socket = Dsn.parse("host=/no-such-socket-dir user=hk dbname=hk sslmode=disable")
var socket_refused = False
try:
    _ = open_store(socket, pool, "coordinator-1", 1_900_000_000, SettableClock(0))
except e:
    socket_refused = e.kind == DatabaseError.DSN
assert_true(socket_refused)
```

A query keeps the audit lines its filter names:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_coordinator_store.audit import Actor, AuditEntry, Filter, Query

def ci() -> Actor:
    return Actor.of("ci")

var actions = List[String]()
actions.append("halt")
var filter = Filter(
    Optional[Actor](ci()),
    Optional[String](),
    actions^,
    Optional[String]("kbf"),
    Optional[String](),
    Optional[String](),
)
var query = Query(0, 10, False, filter^)

var wanted = AuditEntry.new("ci", "halt")
wanted.service = Optional[String]("kbf")
var other = AuditEntry.new("alice", "halt")
other.service = Optional[String]("kbf")
assert_true(query.filter.keeps(wanted))
assert_true(not query.filter.keeps(other))
```

An edit's scope names the parts it locks, and the locks are taken in one order (the gate, the parts in their order, then the audit
counter):

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_coordinator_store.edit import Lock, Part, Scope

var parts = Scope.DESIRED_AND_OPS.parts()
assert_equal(len(parts), 2)
assert_true(parts[0] == Part.DESIRED and parts[1] == Part.OPS)

var locks = Scope.DESIRED_AND_OPS.locks()
assert_equal(len(locks), 4)
assert_true(locks[0] == Lock.gate())
assert_true(locks[1] == Lock.of_part(Part.DESIRED) and locks[2] == Lock.of_part(Part.OPS))
assert_true(locks[3] == Lock.audit_counter())
```

`PgRecords` needs a server, so its examples are its `test_pg_*` tests; where each record is kept, the place its errors name,
needs none:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_coordinator_store.pg_records_rows import place_of
from hostkeeper_enrollment.record_key import RecordKey
from hostkeeper_enrollment.testing import host_id

assert_equal(place_of(RecordKey.host_key(host_id("web-1"))), "database:enrollment_hosts/web-1")
assert_equal(place_of(RecordKey.deny(host_id("web-1"))), "database:enrollment_deny/web-1")
assert_equal(place_of(RecordKey.serial()), "database:enrollment_serial")
```
