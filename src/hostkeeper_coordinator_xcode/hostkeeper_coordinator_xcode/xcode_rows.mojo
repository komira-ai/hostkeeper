# =============================================================================
# xcode_rows.mojo -- the Xcode releases the feed last named, as rows of `xcode_releases` in the coordinator's database.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/postgres/xcode_rows.rs (migration 0028; docs/design/maintenance-updates.md,
# section 1.1, job `xcode-feed`): the job replaces the table whole, in one transaction, after each read of the feed that succeeds, and
# a coordinator reads it to tell whether a release is waiting. A release is its version, its build and its channel, with the macOS it
# requires, as text. `PgReleases` is the `KnownReleases` over the store's Postgres, made as `PgRecords` is: over the sessions of a
# `Postgres[C]` (`PgReleases[C].over(store)`), a write on a writer of the pool and a read on the read-only session.
#
# Differences from the Rust code:
# - A write is a struct that keeps its answer in its fields (`_Keep`, a `TxWork`, run by `_KeepJob` on a writer of the pool), and a read
#   a struct that keeps its rows (`_Rows`, a `ReadJob`): the rows are turned into releases after the session is given back.
# - The rows are sorted by an insertion sort on the `compare` of `XcodeRelease` (the order of Rust's derived `Ord`).
# - The Rust's `KnownReleases` answers a `String`; this answers a `KnownError` of the same text.
#
# Not here (step H14's): the claim of the job `xcode-feed` by one coordinator a day (`periodic.rs`).
# =============================================================================

from std.memory import ArcPointer

from db_postgres.wire.pg_types import PgRows, PgValue
from hostkeeper_oidc.spent import Clock

from hostkeeper_coordinator_store.on_writer import on_writer
from hostkeeper_coordinator_store.pg_error import ends_session
from hostkeeper_coordinator_store.pool import WriterJob
from hostkeeper_coordinator_store.postgres import Postgres
from hostkeeper_coordinator_store.session import Session
from hostkeeper_coordinator_store.store_core import Core, ReadJob, read_on
from hostkeeper_coordinator_store.writer import Tx, TxWork, Writer as StoreWriter
from hostkeeper_coordinator_store.writer_types import Halt, WriteFail
from hostkeeper_coordinator_xcode.kept_release import KeptRelease
from hostkeeper_coordinator_xcode.xcode_known import KnownError, KnownReleases
from hostkeeper_coordinator_xcode.xcode_version import XcodeRelease

comptime _INSERT: StaticString = (
    "INSERT INTO xcode_releases (version, build, channel, requires_macos) "
    "SELECT version, build, channel, requires_macos "
    "FROM unnest($1::text[], $2::text[], $3::text[], $4::text[]) AS u(version, build, channel, requires_macos) "
    "ON CONFLICT DO NOTHING"
)
comptime _SELECT: StaticString = "SELECT version, build, channel, requires_macos FROM xcode_releases"


struct _Keep(TxWork):
    """A write: every row deleted, the releases inserted."""

    var versions: List[String]
    var builds: List[String]
    var channels: List[String]
    var macs: List[String]

    def __init__(
        out self, var versions: List[String], var builds: List[String], var channels: List[String], var macs: List[String]
    ):
        self.versions = versions^
        self.builds = builds^
        self.channels = channels^
        self.macs = macs^

    def run(mut self, mut tx: Tx) raises Halt:
        _ = tx.execute("DELETE FROM xcode_releases", List[PgValue]())
        var params = List[PgValue]()
        params.append(PgValue.text_array(self.versions))
        params.append(PgValue.text_array(self.builds))
        params.append(PgValue.text_array(self.channels))
        params.append(PgValue.text_array(self.macs))
        _ = tx.execute(String(_INSERT), params)


struct _KeepJob(WriterJob):
    """`_Keep` on a writer of the pool, and why it failed."""

    var body: _Keep
    var fail: Optional[WriteFail]

    def __init__(out self, var body: _Keep):
        self.body = body^
        self.fail = Optional[WriteFail]()

    def run(mut self, mut writer: StoreWriter):
        try:
            writer.transact(Optional[UInt64](), self.body)
        except e:
            self.fail = Optional[WriteFail](e^)


struct _Rows(ReadJob):
    """The query of the rows on the reading session: its rows, or why it failed."""

    var rows: Optional[PgRows]
    var fail: Optional[String]

    def __init__(out self):
        self.rows = Optional[PgRows]()
        self.fail = Optional[String]()

    def run(mut self, mut session: Session) -> Bool:
        try:
            self.rows = Optional[PgRows](session.query(String(_SELECT), List[PgValue]()))
        except fail:
            var ends = ends_session(fail.text, fail.closed)
            self.fail = Optional[String](String(fail))
            return not ends
        return True


def _sorted(var releases: List[XcodeRelease]) -> List[XcodeRelease]:
    """`releases` oldest first: by version number, build and channel (the text order of the version column is not the number
    order)."""
    for i in range(1, len(releases)):
        var j = i
        while j > 0 and releases[j].compare(releases[j - 1]) < 0:
            releases.swap_elements(j, j - 1)
            j -= 1
    return releases^


struct PgReleases[C: Clock & Copyable](Copyable, KnownReleases, Movable, Writable):
    """The Xcode release rows of a coordinator over a database."""

    var core: ArcPointer[Core]

    def __init__(out self, var core: ArcPointer[Core]):
        self.core = core^

    @staticmethod
    def over(store: Postgres[Self.C]) -> Self:
        """The Xcode release rows of `store`: they share its sessions."""
        return Self(store.core())

    def write_to(self, mut writer: Some[Writer]):
        writer.write("PgReleases { .. }")

    def keep(mut self, releases: List[XcodeRelease]) raises KnownError:
        """Deletes every row and inserts `releases`, in one transaction: a failure leaves the rows as they were. A release listed
        twice is one row. Raises `KnownError` with the store's reason when it could not be written."""
        var versions = List[String]()
        var builds = List[String]()
        var channels = List[String]()
        var macs = List[String]()
        for i in range(len(releases)):
            var kept = KeptRelease.of(releases[i])
            versions.append(kept.version.copy())
            builds.append(kept.build.copy())
            channels.append(kept.channel.copy())
            macs.append(kept.requires_macos.copy())
        var job = _KeepJob(_Keep(versions^, builds^, channels^, macs^))
        try:
            on_writer(self.core[].pool, self.core[].link, job)
        except lost:
            raise KnownError(lost.why)
        if job.fail:
            raise KnownError(job.fail.value().why)

    def known(mut self) raises KnownError -> List[XcodeRelease]:
        """The rows, read on the read-only session, oldest first (by version number, build and channel). Raises `KnownError` when
        they could not be read, or a row is no release (its version or its channel cannot be read)."""
        var job = _Rows()
        var unread = read_on(self.core, job)
        if unread:
            raise KnownError(unread.value())
        if job.fail:
            raise KnownError(job.fail.value())
        var rows = job.rows.take()
        var kept = List[KeptRelease]()
        try:
            for i in range(rows.__len__()):
                var row = rows.row(i).copy()
                kept.append(KeptRelease(row.get_text(0), row.get_text(1), row.get_text(2), row.get_text(3)))
        except:
            raise KnownError("the database answered a cell that is not a text")
        var releases = List[XcodeRelease]()
        for i in range(len(kept)):
            try:
                releases.append(kept[i].release())
            except why:
                raise KnownError(why.text)
        return _sorted(releases^)
