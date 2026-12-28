# =============================================================================
# errors_accounts.mojo -- the errors of the accounts.
# =============================================================================
#
# The port of `AccountsError` (accounts.rs) and `TokenNameError` (tokens.rs), each Rust enum a struct with a `kind` and the text of its `#[error]` word for word (the shape
# of every error of this package is described in errors.mojo).
# =============================================================================

from hostkeeper_coordinator_store.errors import StoreError

comptime MAX_HASH_BYTES: Int = 512
"""`accounts::MAX_HASH_BYTES`: the most bytes of a password hash (`AccountsError.HASH` says it)."""

# =============================================================================
# AccountsError and TokenNameError.
# =============================================================================


struct TokenNameError(Copyable, Equatable, Movable, Writable):
    """Why a token name is refused (`tokens::TokenNameError`): `GRAMMAR` or `RESERVED` (with the name)."""

    comptime GRAMMAR: UInt8 = 0
    comptime RESERVED: UInt8 = 1

    var kind: UInt8
    var name: String
    """For `RESERVED` the reserved name."""

    def __init__(out self, kind: UInt8, var name: String):
        self.kind = kind
        self.name = name^

    @staticmethod
    def grammar() -> Self:
        """`a token name is 1 to 32 bytes of a-z, 0-9 and -`."""
        return Self(Self.GRAMMAR, String())

    @staticmethod
    def reserved(name: String) -> Self:
        """`a token may not be named <name>: the audit uses that name for changes that are not an operator's`."""
        return Self(Self.RESERVED, name.copy())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.name == other.name

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.GRAMMAR:
            writer.write("a token name is 1 to 32 bytes of a-z, 0-9 and -")
        else:
            writer.write(
                "a token may not be named ",
                self.name,
                ": the audit uses that name for changes that are not an operator's",
            )


struct AccountsError(Copyable, Equatable, Movable, Writable):
    """Why the accounts were refused, or not written (`accounts::AccountsError`)."""

    comptime IO: UInt8 = 0
    comptime INVALID: UInt8 = 1
    """`<path>: <why>; the coordinator does not guess which users and tokens exist, so fix or remove the file to start`."""
    comptime NAME: UInt8 = 2
    """A name is refused as a name of a user or a token: `<name>: <token_name>`."""
    comptime TAKEN: UInt8 = 3
    comptime NO_USER: UInt8 = 4
    comptime NO_TOKEN: UInt8 = 5
    comptime LAST_ENABLED: UInt8 = 6
    comptime HASH: UInt8 = 7
    comptime DIGEST: UInt8 = 8
    comptime SHARED_DIGEST: UInt8 = 9

    var kind: UInt8
    var store: StoreError
    var path: String
    var why: String
    var name: String
    """The name of `NAME`, `TAKEN`, `NO_USER`, `NO_TOKEN`, `HASH` and `DIGEST`; `first` of `SHARED_DIGEST` is apart."""
    var token_name: TokenNameError
    var first: String
    var second: String

    def __init__(out self, kind: UInt8):
        self.kind = kind
        self.store = StoreError(StoreError.IO)
        self.path = String()
        self.why = String()
        self.name = String()
        self.token_name = TokenNameError(TokenNameError.GRAMMAR, String())
        self.first = String()
        self.second = String()

    @staticmethod
    def io(store: StoreError) -> Self:
        """`Io(#[from] StoreError)`: transparent."""
        var e = Self(Self.IO)
        e.store = store.copy()
        return e^

    @staticmethod
    def invalid(path: String, why: String) -> Self:
        """The file or table `path` holds a value this build cannot read, for `why`."""
        var e = Self(Self.INVALID)
        e.path = path.copy()
        e.why = why.copy()
        return e^

    @staticmethod
    def of_name(name: String, source: TokenNameError) -> Self:
        """`<name>: <source>`."""
        var e = Self(Self.NAME)
        e.name = name.copy()
        e.token_name = source.copy()
        return e^

    @staticmethod
    def taken(name: String) -> Self:
        """`the name <name> is already a user's or a token's`."""
        var e = Self(Self.TAKEN)
        e.name = name.copy()
        return e^

    @staticmethod
    def no_user(name: String) -> Self:
        """`there is no user named <name>`."""
        var e = Self(Self.NO_USER)
        e.name = name.copy()
        return e^

    @staticmethod
    def no_token(name: String) -> Self:
        """`there is no API token named <name>`."""
        var e = Self(Self.NO_TOKEN)
        e.name = name.copy()
        return e^

    @staticmethod
    def last_enabled() -> Self:
        """`the last enabled user cannot be disabled or deleted`."""
        return Self(Self.LAST_ENABLED)

    @staticmethod
    def hash(name: String) -> Self:
        """`the password hash of <name> is not an Argon2id PHC string of at most 512 bytes`."""
        var e = Self(Self.HASH)
        e.name = name.copy()
        return e^

    @staticmethod
    def digest(name: String) -> Self:
        """`the sha256 of the token <name> is not 64 lowercase hex digits`."""
        var e = Self(Self.DIGEST)
        e.name = name.copy()
        return e^

    @staticmethod
    def shared_digest(first: String, second: String) -> Self:
        """`the tokens <first> and <second> have the same sha256`."""
        var e = Self(Self.SHARED_DIGEST)
        e.first = first.copy()
        e.second = second.copy()
        return e^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.store == other.store
            and self.path == other.path
            and self.why == other.why
            and self.name == other.name
            and self.token_name == other.token_name
            and self.first == other.first
            and self.second == other.second
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.IO:
            writer.write(self.store)
        elif self.kind == Self.INVALID:
            writer.write(
                self.path,
                ": ",
                self.why,
                "; the coordinator does not guess which users and tokens exist, so fix or remove the file to start",
            )
        elif self.kind == Self.NAME:
            writer.write(self.name, ": ", self.token_name)
        elif self.kind == Self.TAKEN:
            writer.write("the name ", self.name, " is already a user's or a token's")
        elif self.kind == Self.NO_USER:
            writer.write("there is no user named ", self.name)
        elif self.kind == Self.NO_TOKEN:
            writer.write("there is no API token named ", self.name)
        elif self.kind == Self.LAST_ENABLED:
            writer.write("the last enabled user cannot be disabled or deleted")
        elif self.kind == Self.HASH:
            writer.write(
                "the password hash of ", self.name, " is not an Argon2id PHC string of at most ", MAX_HASH_BYTES, " bytes"
            )
        elif self.kind == Self.DIGEST:
            writer.write("the sha256 of the token ", self.name, " is not 64 lowercase hex digits")
        else:
            writer.write("the tokens ", self.first, " and ", self.second, " have the same sha256")
