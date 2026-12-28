# =============================================================================
# instance.mojo -- the row of this instance in `instances`.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/postgres/instance.rs (migration `0022`;
# docs/design/coordinator-multi-instance.md, section 4, "Instances"): made at the start with a random id, in the transaction
# that raises the epoch, and upserted every `--instance-beat-secs` from then on, its `seen_unix` the database's clock. It
# tells an operator which instances serve on the database and since when; no decision reads it. A row of an instance that
# stopped stays as it was last seen.
#
# Differences from the Rust code: the beat loop is not a thread (the writers have none, `pool.mojo`): `beat_every` is a
# function the caller drives, whose wait is a struct the caller supplies (`BeatWait`: it says whether the beat's time has
# come, from a clock the caller injects, or that the loop is stopped), and `Postgres::instance` and `beat_instance` are the
# store's, which holds the `Instance`.
# =============================================================================

from db_postgres.wire.pg_types import PgValue

from hostkeeper_coordinator_store.link import Link
from hostkeeper_coordinator_store.on_writer import on_writer
from hostkeeper_coordinator_store.pg_error import Fail
from hostkeeper_coordinator_store.pool import Pool, WriterJob
from hostkeeper_coordinator_store.session import Session, int8_at, text_at
from hostkeeper_coordinator_store.writer import Tx, TxWork, Writer as StoreWriter
from hostkeeper_coordinator_store.writer_types import Halt, WriteFail


struct Instance(Copyable, Equatable, Movable, Writable):
    """What an instance says of itself in its row."""

    var id: String
    """Its id, random at its start."""
    var started_unix: Int64
    """When it started, by the database's clock."""
    var release: String
    """The release it runs."""
    var listen: String
    """The addresses it listens on."""

    def __init__(out self, var id: String, started_unix: Int64, var release: String, var listen: String):
        self.id = id^
        self.started_unix = started_unix
        self.release = release^
        self.listen = listen^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.id == other.id
            and self.started_unix == other.started_unix
            and self.release == other.release
            and self.listen == other.listen
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "Instance { id: ", self.id, ", started_unix: ", self.started_unix, ", release: ", self.release,
            ", listen: ", self.listen, " }",
        )


def start(mut session: Session, release: String, listen: String) raises Fail -> Instance:
    """Makes the row of a new instance running `release` and listening on `listen`, in the transaction open on
    `session`: its id is the database's `gen_random_uuid()`, and it started and was seen at the transaction's `now()`.

    Raises `Fail`: the client's error."""
    var params = List[PgValue]()
    params.append(PgValue.text(release.copy()))
    params.append(PgValue.text(listen.copy()))
    var row = session.query_one(
        "INSERT INTO instances (id, started_unix, seen_unix, release, listen) "
        "VALUES (gen_random_uuid(), extract(epoch FROM now())::bigint, "
        "extract(epoch FROM now())::bigint, $1, $2) "
        "RETURNING id::text, started_unix",
        params^,
    )
    return Instance(text_at(row, 0, 0), int8_at(row, 0, 1), release.copy(), listen.copy())


struct _Upsert(TxWork):
    """The body of the transaction that upserts an instance's row."""

    var instance: Instance

    def __init__(out self, var instance: Instance):
        self.instance = instance^

    def run(mut self, mut tx: Tx) raises Halt:
        var params = List[PgValue]()
        params.append(PgValue.text(self.instance.id.copy()))
        params.append(PgValue.int8(self.instance.started_unix))
        params.append(PgValue.text(self.instance.release.copy()))
        params.append(PgValue.text(self.instance.listen.copy()))
        _ = tx.execute(
            "INSERT INTO instances (id, started_unix, seen_unix, release, listen) "
            "VALUES ($1::text::uuid, $2, extract(epoch FROM now())::bigint, $3, $4) "
            "ON CONFLICT (id) DO UPDATE SET seen_unix = EXCLUDED.seen_unix",
            params^,
        )


struct _BeatJob(WriterJob):
    """The upsert on a writer, with what failed."""

    var body: _Upsert
    var fail: Optional[WriteFail]

    def __init__(out self, var instance: Instance):
        self.body = _Upsert(instance^)
        self.fail = Optional[WriteFail]()

    def run(mut self, mut writer: StoreWriter):
        try:
            writer.transact(Optional[UInt64](), self.body)
        except e:
            self.fail = Optional[WriteFail](e^)


def beat(pool: Pool, link: Link, instance: Instance) raises WriteFail:
    """Upserts the row of `instance` through `pool`: `seen_unix` moved to the database's `now()`, and the row made again
    as it was at the start when it is gone.

    Raises `WriteFail`: it is not written (at once while `link` says the store is lost), or its outcome is not known."""
    var job = _BeatJob(instance.copy())
    on_writer(pool, link, job)
    if job.fail:
        raise job.fail.take()


trait BeatWait:
    """What `beat_every` waits on: the clock and the stop of the beat loop."""

    def elapsed(mut self) -> Bool:
        """Waits for the next beat's time: true when it has come, false when the loop is told to stop (or whatever told
        it is gone)."""
        ...


trait BeatCall:
    """What `beat_every` calls at each beat's time."""

    def run(mut self):
        ...


def beat_every[W: BeatWait, B: BeatCall](mut wait: W, mut call: B):
    """Calls `call` each time `wait` says a beat's time has come, until it says it is stopped."""
    while wait.elapsed():
        call.run()
