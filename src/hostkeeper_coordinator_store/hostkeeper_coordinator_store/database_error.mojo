# =============================================================================
# database_error.mojo -- why the Postgres store could not be opened at start.
# =============================================================================
#
# The port of `DatabaseError` of crates/hostkeeper-coordinator/src/store/postgres/mod.rs, with its `From<Fail>` (`of_fail`)
# and `From<DsnError>` (`of_dsn`). The text names neither the connection string nor the file it is in.
# =============================================================================

from hostkeeper_coordinator_store.dsn import DsnError
from hostkeeper_coordinator_store.pg_error import Fail, FailKind, describe, not_up


struct DatabaseError(Copyable, Equatable, Movable, Writable):
    """Why the store could not be opened at start: one struct for the Rust enum, `kind` one of its constants."""

    var kind: UInt8
    var text: String
    """The variant's words: the string of the connection string's refusal, the server's, the schema's or the load's."""

    comptime DSN: UInt8 = 0
    """The connection string is refused (`#[error(transparent)]`: the text is the refusal's)."""
    comptime NOT_UP: UInt8 = 1
    """The server is not up yet: nothing listens, or it is starting up. Its supervisor starts the coordinator again."""
    comptime REFUSED: UInt8 = 2
    """The server is up and refused: a login, a database, a setting, any other answer."""
    comptime LOCKED: UInt8 = 3
    """A session holds the coordinator's lock of the database exclusively: a release before this one, an import or an
    export."""
    comptime SCHEMA: UInt8 = 4
    """The migrations could not be brought up to date."""
    comptime LOAD: UInt8 = 5
    """The state the database holds could not be read."""

    def __init__(out self, kind: UInt8, var text: String):
        self.kind = kind
        self.text = text^

    @staticmethod
    def of_dsn(why: DsnError) -> Self:
        return Self(Self.DSN, String(why))

    @staticmethod
    def not_up(why: String) -> Self:
        return Self(Self.NOT_UP, why.copy())

    @staticmethod
    def refused(why: String) -> Self:
        return Self(Self.REFUSED, why.copy())

    @staticmethod
    def locked() -> Self:
        return Self(Self.LOCKED, String())

    @staticmethod
    def schema(why: String) -> Self:
        return Self(Self.SCHEMA, why.copy())

    @staticmethod
    def load(why: String) -> Self:
        return Self(Self.LOAD, why.copy())

    @staticmethod
    def of_fail(fail: Fail) -> Self:
        """`From<Fail>`: a client error that says the server is not up is `NOT_UP`; any other, and the store's own
        refusal, is `REFUSED`."""
        if fail.kind == FailKind.PG:
            if not_up(fail.text):
                return Self.not_up(describe(fail.text))
            return Self.refused(describe(fail.text))
        return Self.refused(fail.text)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """The Rust `#[error]` text of the variant."""
        if self.kind == Self.NOT_UP:
            writer.write("the database is not up: ", self.text)
        elif self.kind == Self.REFUSED:
            writer.write("the database refused the coordinator: ", self.text)
        elif self.kind == Self.LOCKED:
            writer.write("another coordinator holds the lock of this database")
        else:
            writer.write(self.text)
