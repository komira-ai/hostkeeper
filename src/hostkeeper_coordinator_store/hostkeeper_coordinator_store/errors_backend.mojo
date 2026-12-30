# =============================================================================
# errors_backend.mojo -- the error of a backend.
# =============================================================================
#
# The port of `BackendError` (store/mod.rs) and the conversion of ops.rs (`From<BackendError> for OpsError`), each Rust enum a struct with a `kind` and the text of its `#[error]` word for word (the shape
# of every error of this package is described in errors.mojo).
# =============================================================================

from hostkeeper_coordinator_store.errors import IoError, JtiError, OpsError, StoreError, VerdictsError
from hostkeeper_coordinator_store.errors_accounts import AccountsError
from hostkeeper_coordinator_store.errors_layout import LayoutError

# =============================================================================
# BackendError.
# =============================================================================


struct BackendError(Copyable, Equatable, Movable, Writable):
    """Why a backend did not load or commit: the error of the part it failed on, as the store of that part says it
    (`store::BackendError`). The variant's own field is set (`DESIRED` sets `desired`, `OPS` sets `ops`, ...); `SPENT`
    sets none."""

    comptime DESIRED: UInt8 = 0
    comptime OPS: UInt8 = 1
    comptime VERDICTS: UInt8 = 2
    comptime ACCOUNTS: UInt8 = 3
    comptime LAYOUT: UInt8 = 4
    comptime JTI: UInt8 = 5
    comptime SPENT: UInt8 = 6
    """The token id is spent and not yet past: a replay."""

    var kind: UInt8
    var desired: StoreError
    var ops: OpsError
    var verdicts: VerdictsError
    var accounts: AccountsError
    var layout: LayoutError
    var jti: JtiError

    def __init__(out self, kind: UInt8):
        self.kind = kind
        self.desired = StoreError(StoreError.IO)
        self.ops = OpsError(OpsError.DESIRED_CHANGED)
        self.verdicts = VerdictsError(VerdictsError.IO)
        self.accounts = AccountsError(AccountsError.IO)
        self.layout = LayoutError(LayoutError.IO)
        self.jti = JtiError(JtiError.IO)

    @staticmethod
    def of_desired(why: StoreError) -> Self:
        """`Desired(#[from] StoreError)`."""
        var e = Self(Self.DESIRED)
        e.desired = why.copy()
        return e^

    @staticmethod
    def of_ops(why: OpsError) -> Self:
        """`Ops(#[from] OpsError)`."""
        var e = Self(Self.OPS)
        e.ops = why.copy()
        return e^

    @staticmethod
    def of_verdicts(why: VerdictsError) -> Self:
        """`Verdicts(#[from] VerdictsError)`."""
        var e = Self(Self.VERDICTS)
        e.verdicts = why.copy()
        return e^

    @staticmethod
    def of_accounts(why: AccountsError) -> Self:
        """`Accounts(#[from] AccountsError)`."""
        var e = Self(Self.ACCOUNTS)
        e.accounts = why.copy()
        return e^

    @staticmethod
    def of_layout(why: LayoutError) -> Self:
        """`Layout(#[from] LayoutError)`."""
        var e = Self(Self.LAYOUT)
        e.layout = why.copy()
        return e^

    @staticmethod
    def of_jti(why: JtiError) -> Self:
        """`Jti(#[from] JtiError)`."""
        var e = Self(Self.JTI)
        e.jti = why.copy()
        return e^

    @staticmethod
    def spent() -> Self:
        """`the token id is spent`."""
        return Self(Self.SPENT)

    def into_store(var self) -> StoreError:
        """The error as a file operation's: what it is when it is one (`Desired`, or the `Io` of `Ops`, `Verdicts`,
        `Accounts` or `Layout`), and otherwise an `Io` error at the path `store` that says it (`io::Error::other` of
        the error's text)."""
        if self.kind == Self.DESIRED:
            return self.desired.copy()
        if self.kind == Self.OPS and self.ops.kind == OpsError.IO:
            return self.ops.store.copy()
        if self.kind == Self.VERDICTS and self.verdicts.kind == VerdictsError.IO:
            return self.verdicts.store.copy()
        if self.kind == Self.ACCOUNTS and self.accounts.kind == AccountsError.IO:
            return self.accounts.store.copy()
        if self.kind == Self.LAYOUT and self.layout.kind == LayoutError.IO:
            return self.layout.store.copy()
        return StoreError.io(String("store"), IoError.other(String(self)))

    def into_io(var self) -> IoError:
        """The error as the `io::Error` the spent-ids adapter of the store gives: `AlreadyExists` for `SPENT`, `Other`
        for every other error, each with the error's text."""
        if self.kind == Self.SPENT:
            return IoError.already_exists(String(self))
        return IoError.other(String(self))

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.desired == other.desired
            and self.ops == other.ops
            and self.verdicts == other.verdicts
            and self.accounts == other.accounts
            and self.layout == other.layout
            and self.jti == other.jti
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.DESIRED:
            writer.write(self.desired)
        elif self.kind == Self.OPS:
            writer.write(self.ops)
        elif self.kind == Self.VERDICTS:
            writer.write(self.verdicts)
        elif self.kind == Self.ACCOUNTS:
            writer.write(self.accounts)
        elif self.kind == Self.LAYOUT:
            writer.write(self.layout)
        elif self.kind == Self.JTI:
            writer.write(self.jti)
        else:
            writer.write("the token id is spent")


def ops_of_backend(var why: BackendError) -> OpsError:
    """`impl From<BackendError> for OpsError` (ops.rs): an `Ops` error is its own error, and every other is an `Io` of
    the error as a store error (`BackendError.into_store`)."""
    if why.kind == BackendError.OPS:
        return why.ops.copy()
    return OpsError.io(why^.into_store())
