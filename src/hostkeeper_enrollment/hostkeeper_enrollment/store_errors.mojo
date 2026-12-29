# =============================================================================
# store_errors.mojo -- the errors of the enrollment store.
# =============================================================================
#
# The port of the error enums of crates/hostkeeper-enrollment/src/enroll/mod.rs (`StoreError`, `PostError`, `ApproveError`,
# `IssueError`, `PollError`) and of reject.rs and mac_nonce.rs (`RejectError`, `MacNonceRefusal`), each with the text of its
# `#[error("...")]` word for word, so `String(error)` is what Rust's `to_string()` is.
#
# Each Rust enum is a struct here: a `kind` (the `comptime` constant of the variant, numbered from 0 in the Rust declaration
# order) and the fields the variants have; a variant sets its own fields and leaves the others empty. The constructors are
# static methods named after the variant (`StoreError.io(path, source)`). An error that holds another (`PostError` over
# `ProfileError` and `StoreError`) holds it in an `Optional` field set by the variant that holds it (`Store(#[from]
# StoreError)` is `PostError.of_store(e)`); its text is the held error's (`#[error(transparent)]`).
#
# Differences from the Rust:
# - A `PathBuf` is a `String`: the place of a record (`place` of `Records`).
# - `token()` answers a `String` where Rust answers an `Option<&str>`: a failure of the store, or of the CA's signing, is
#   `store_failed` (the one `Option::None` of Rust that a caller of Mojo needs a word for) and `sign_failed`; `NotApproved`,
#   which Rust answers `None` for, is `not_approved`.
# - `UnknownHost(HostId)` is `StoreError.no_host(host: String)` and `Unkeyed(&'static str)` is `StoreError.unkeyed(kind)`.
# - `Raced` has a constructor, `StoreError.raced(path)`, and a predicate, `raced(self)` (Rust's `Contended` trait of the
#   coordinator), of the same name: they differ in their arguments.
# - `NotPending(RequestState)` holds the Rust `Debug` text of the state (`Pending`, `Approved`, `Issued`, ...) as a `String`,
#   which is what `RequestView.state_name` is.
#
# `StoreError` of `hostkeeper_coordinator_store` (desired.rs) has the same name: a module importing both aliases this one,
# `from hostkeeper_enrollment.store_errors import StoreError as EnrollStoreError`.
# =============================================================================

from hostkeeper_enrollment.issue import SignError
from hostkeeper_enrollment.profile import ProfileError

comptime REASON_KEY_NOT_ID = "the request's key is not the one its id names"
"""The reason of a corrupt request whose key hash is not its id."""
comptime REASON_KEY_HASH_LEN = "the key hash is not 32 bytes"
"""The reason of a corrupt host record whose key hash is not 32 bytes."""
comptime REASON_HOST_REQUEST_MISSING = "the host's request is missing"
"""The reason of a host record whose request is not held."""
comptime REASON_APPROVED_NO_HOST = "an approved request names no host id"
"""The reason of an approved request that names no host id."""
comptime REASON_ISSUED_FILE_GONE = "the request is issued but its certificate file is gone"
"""The reason of an issued request whose certificate record is not held."""
comptime REASON_NO_SCHEMA = "the file has no schema"
"""The reason of a record that carries no schema."""


# =============================================================================
# StoreError.
# =============================================================================


struct StoreError(Copyable, Equatable, Movable, Writable):
    """The store could not read or write its records. `path` is where the record is kept (`place` of `Records`): a place text."""

    comptime IO: UInt8 = 0
    """`cannot use {path}: {source}`."""
    comptime CORRUPT: UInt8 = 1
    """`{path} is not a store file this release reads: {reason}`: a record this release cannot read."""
    comptime NEWER_SCHEMA: UInt8 = 2
    """`{path} has schema {schema}; this release reads schema 1`: a record written by a newer release."""
    comptime UNKNOWN_STATE: UInt8 = 3
    """`{path} holds state {value}, which this release does not know`."""
    comptime NO_HOST: UInt8 = 4
    """`no host {0} was approved`."""
    comptime UNKEYED: UInt8 = 5
    """`a {0} record whose key does not parse is not kept`: nothing of the commit is written."""
    comptime RACED: UInt8 = 6
    """`{path} was changed by another writer since it was read: nothing is written`."""

    var kind: UInt8
    """One of the constants."""
    var path: String
    """The place text; for `NO_HOST` the host id; for `UNKEYED` the kind of record (`request`, `issued`, `host`, `deny`,
    `mac nonce`)."""
    var detail: String
    """For `IO` the source's text, for `CORRUPT` the reason; empty otherwise."""
    var number: UInt64
    """For `NEWER_SCHEMA` the schema, for `UNKNOWN_STATE` the state's number; 0 otherwise."""

    def __init__(out self, kind: UInt8, var path: String, var detail: String, number: UInt64):
        self.kind = kind
        self.path = path^
        self.detail = detail^
        self.number = number

    @staticmethod
    def io(path: String, source: String) -> Self:
        """`Io { path, source }`."""
        return Self(Self.IO, path.copy(), source.copy(), 0)

    @staticmethod
    def corrupt(path: String, reason: String) -> Self:
        """`Corrupt { path, reason }`."""
        return Self(Self.CORRUPT, path.copy(), reason.copy(), 0)

    @staticmethod
    def newer_schema(path: String, schema: UInt64) -> Self:
        """`NewerSchema { path, schema }`."""
        return Self(Self.NEWER_SCHEMA, path.copy(), String(), schema)

    @staticmethod
    def unknown_state(path: String, value: UInt64) -> Self:
        """`UnknownState { path, value }`."""
        return Self(Self.UNKNOWN_STATE, path.copy(), String(), value)

    @staticmethod
    def no_host(host: String) -> Self:
        """`UnknownHost(host)`: no host of this id was ever approved."""
        return Self(Self.NO_HOST, host.copy(), String(), 0)

    @staticmethod
    def unkeyed(record_kind: String) -> Self:
        """`Unkeyed(kind)`: a record given to a commit whose key does not parse."""
        return Self(Self.UNKEYED, record_kind.copy(), String(), 0)

    @staticmethod
    def raced(path: String) -> Self:
        """`Raced { path }`: a write whose decision read the record at `path` found it changed since."""
        return Self(Self.RACED, path.copy(), String(), 0)

    def raced(self) -> Bool:
        """Whether this is `Raced` (the coordinator's `Contended::raced`): the decision is made again on what the other
        writer left."""
        return self.kind == Self.RACED

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.path == other.path
            and self.detail == other.detail
            and self.number == other.number
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.IO:
            writer.write("cannot use ", self.path, ": ", self.detail)
        elif self.kind == Self.CORRUPT:
            writer.write(self.path, " is not a store file this release reads: ", self.detail)
        elif self.kind == Self.NEWER_SCHEMA:
            writer.write(self.path, " has schema ", self.number, "; this release reads schema 1")
        elif self.kind == Self.UNKNOWN_STATE:
            writer.write(self.path, " holds state ", self.number, ", which this release does not know")
        elif self.kind == Self.NO_HOST:
            writer.write("no host ", self.path, " was approved")
        elif self.kind == Self.UNKEYED:
            writer.write("a ", self.path, " record whose key does not parse is not kept")
        else:
            writer.write(self.path, " was changed by another writer since it was read: nothing is written")


# =============================================================================
# MacNonceRefusal.
# =============================================================================


@fieldwise_init
struct MacNonceRefusal(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a Mac nonce does not approve a request. Each names its token."""

    comptime UNKNOWN: UInt8 = 0
    """No nonce of this hash was issued."""
    comptime EXPIRED: UInt8 = 1
    """More than `MAC_NONCE_VALID_SECS` have passed since its issue."""
    comptime USED: UInt8 = 2
    """An approval consumed it already."""
    comptime WRONG_SERIAL: UInt8 = 3
    """It was issued for another serial than the one the request claims."""
    comptime WRONG_REQUEST: UInt8 = 4
    """It was issued for another request (another key) than the one it is presented with."""

    var kind: UInt8
    """One of the constants."""

    def token(self) -> String:
        """The token of the refusal."""
        if self.kind == Self.UNKNOWN:
            return String("nonce_unknown")
        if self.kind == Self.EXPIRED:
            return String("nonce_expired")
        if self.kind == Self.USED:
            return String("nonce_used")
        if self.kind == Self.WRONG_SERIAL:
            return String("nonce_wrong_serial")
        return String("nonce_wrong_request")

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.UNKNOWN:
            writer.write("nonce_unknown: no nonce of this hash was issued")
        elif self.kind == Self.EXPIRED:
            writer.write("nonce_expired: the nonce is older than one hour")
        elif self.kind == Self.USED:
            writer.write("nonce_used: an approval consumed the nonce already")
        elif self.kind == Self.WRONG_SERIAL:
            writer.write("nonce_wrong_serial: the nonce was issued for another serial")
        else:
            writer.write("nonce_wrong_request: the nonce was issued for another request")


# =============================================================================
# PostError.
# =============================================================================


struct PostError(Copyable, Equatable, Movable, Writable):
    """Why a post was refused."""

    comptime PROFILE: UInt8 = 0
    """The CSR does not meet the profile (`bad_csr`, `key_not_p256`): the profile error's text."""
    comptime RENEWAL_NOT_ALLOWED: UInt8 = 1
    """A `renewal_of` for a host that does not exist, is denied, or holds another key."""
    comptime PENDING_FULL: UInt8 = 2
    """As many requests as the store holds wait for an operator already."""
    comptime STORE: UInt8 = 3
    """The store failed: its text."""

    var kind: UInt8
    """One of the constants."""
    var profile: Optional[ProfileError]
    """The profile error of `PROFILE`."""
    var store: Optional[StoreError]
    """The store error of `STORE`."""

    def __init__(out self, kind: UInt8):
        self.kind = kind
        self.profile = Optional[ProfileError]()
        self.store = Optional[StoreError]()

    @staticmethod
    def renewal_not_allowed() -> Self:
        """`RenewalNotAllowed`."""
        return Self(Self.RENEWAL_NOT_ALLOWED)

    @staticmethod
    def pending_full() -> Self:
        """`PendingFull`."""
        return Self(Self.PENDING_FULL)

    @staticmethod
    def of_profile(e: ProfileError) -> Self:
        """`Profile(#[from] ProfileError)`."""
        var out = Self(Self.PROFILE)
        out.profile = Optional[ProfileError](e)
        return out^

    @staticmethod
    def of_store(e: StoreError) -> Self:
        """`Store(#[from] StoreError)`."""
        var out = Self(Self.STORE)
        out.store = Optional[StoreError](e.copy())
        return out^

    def token(self) -> String:
        """The refusal token the coordinator answers with; `store_failed` for a failure of the store."""
        if self.kind == Self.PROFILE:
            return self.profile.value().token()
        if self.kind == Self.RENEWAL_NOT_ALLOWED:
            return String("renewal_not_allowed")
        if self.kind == Self.PENDING_FULL:
            return String("pending_full")
        return String("store_failed")

    def raced(self) -> Bool:
        """Whether the store raced."""
        return self.kind == Self.STORE and self.store.value().raced()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.PROFILE:
            writer.write(self.profile.value())
        elif self.kind == Self.RENEWAL_NOT_ALLOWED:
            writer.write("renewal_not_allowed: the host does not exist, is denied, or holds another key")
        elif self.kind == Self.PENDING_FULL:
            writer.write("pending_full: the pending queue is full")
        else:
            writer.write(self.store.value())


# =============================================================================
# ApproveError.
# =============================================================================


struct ApproveError(Copyable, Equatable, Movable, Writable):
    """Why an approval was refused. The operator RPC maps these to its refusals."""

    comptime UNKNOWN_REQUEST: UInt8 = 0
    comptime KEY_MISMATCH: UInt8 = 1
    """The key hash the operator named is not the request's."""
    comptime NOT_PENDING: UInt8 = 2
    comptime HOST_ID_TAKEN: UInt8 = 3
    """Another key holds the host id and `replace` was not asked for."""
    comptime DENIED: UInt8 = 4
    """The host id is denied and `replace` was not asked for (or the request is a renewal)."""
    comptime RENEWAL_OF_OTHER_HOST: UInt8 = 5
    """A renewal approved under another host id than the one it renews."""
    comptime DUPLICATE_CLAIM: UInt8 = 6
    """The request is flagged a duplicate claim and the recorded decision does not replace."""
    comptime HOST_GROUP_DIFFERS: UInt8 = 7
    """A renewal, or a `replace` of a host that is not denied, names another host group than the one that host is in."""
    comptime MAC_NONCE: UInt8 = 8
    """The Mac nonce of a recorded approval is refused: the refusal's text."""
    comptime STORE: UInt8 = 9
    """The store failed: its text."""

    var kind: UInt8
    """One of the constants."""
    var state: String
    """For `NOT_PENDING` the Rust `Debug` text of the request's state."""
    var held: String
    """For `HOST_GROUP_DIFFERS` the group the host is in."""
    var named: String
    """For `HOST_GROUP_DIFFERS` the group the approval named."""
    var nonce: Optional[MacNonceRefusal]
    """The refusal of `MAC_NONCE`."""
    var store: Optional[StoreError]
    """The store error of `STORE`."""

    def __init__(out self, kind: UInt8):
        self.kind = kind
        self.state = String()
        self.held = String()
        self.named = String()
        self.nonce = Optional[MacNonceRefusal]()
        self.store = Optional[StoreError]()

    @staticmethod
    def unknown_request() -> Self:
        """`UnknownRequest`."""
        return Self(Self.UNKNOWN_REQUEST)

    @staticmethod
    def key_mismatch() -> Self:
        """`KeyMismatch`."""
        return Self(Self.KEY_MISMATCH)

    @staticmethod
    def not_pending(state: String) -> Self:
        """`NotPending(state)`, `state` being the Rust `Debug` text of the request's state."""
        var out = Self(Self.NOT_PENDING)
        out.state = state.copy()
        return out^

    @staticmethod
    def host_id_taken() -> Self:
        """`HostIdTaken`."""
        return Self(Self.HOST_ID_TAKEN)

    @staticmethod
    def denied() -> Self:
        """`Denied`."""
        return Self(Self.DENIED)

    @staticmethod
    def renewal_of_other_host() -> Self:
        """`RenewalOfOtherHost`."""
        return Self(Self.RENEWAL_OF_OTHER_HOST)

    @staticmethod
    def duplicate_claim() -> Self:
        """`DuplicateClaim`."""
        return Self(Self.DUPLICATE_CLAIM)

    @staticmethod
    def host_group_differs(held: String, named: String) -> Self:
        """`HostGroupDiffers { held, named }`."""
        var out = Self(Self.HOST_GROUP_DIFFERS)
        out.held = held.copy()
        out.named = named.copy()
        return out^

    @staticmethod
    def of_nonce(r: MacNonceRefusal) -> Self:
        """`MacNonce(#[from] MacNonceRefusal)`."""
        var out = Self(Self.MAC_NONCE)
        out.nonce = Optional[MacNonceRefusal](r)
        return out^

    @staticmethod
    def of_store(e: StoreError) -> Self:
        """`Store(#[from] StoreError)`."""
        var out = Self(Self.STORE)
        out.store = Optional[StoreError](e.copy())
        return out^

    def token(self) -> String:
        """The refusal token; `store_failed` for a failure of the store."""
        if self.kind == Self.UNKNOWN_REQUEST:
            return String("unknown_request")
        if self.kind == Self.KEY_MISMATCH:
            return String("key_mismatch")
        if self.kind == Self.NOT_PENDING:
            return String("not_pending")
        if self.kind == Self.HOST_ID_TAKEN:
            return String("host_id_taken")
        if self.kind == Self.DENIED:
            return String("denied")
        if self.kind == Self.RENEWAL_OF_OTHER_HOST:
            return String("renewal_of_other_host")
        if self.kind == Self.DUPLICATE_CLAIM:
            return String("duplicate_claim")
        if self.kind == Self.HOST_GROUP_DIFFERS:
            return String("host_group_differs")
        if self.kind == Self.MAC_NONCE:
            return self.nonce.value().token()
        return String("store_failed")

    def raced(self) -> Bool:
        """Whether the store raced."""
        return self.kind == Self.STORE and self.store.value().raced()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.UNKNOWN_REQUEST:
            writer.write("unknown_request: no request has this id")
        elif self.kind == Self.KEY_MISMATCH:
            writer.write("key_mismatch: the key hash is not the request's")
        elif self.kind == Self.NOT_PENDING:
            writer.write("not_pending: the request is ", self.state)
        elif self.kind == Self.HOST_ID_TAKEN:
            writer.write("host_id_taken: another key holds this host id")
        elif self.kind == Self.DENIED:
            writer.write("denied: the host id is denied")
        elif self.kind == Self.RENEWAL_OF_OTHER_HOST:
            writer.write("renewal_of_other_host: the request renews another host id")
        elif self.kind == Self.DUPLICATE_CLAIM:
            writer.write("duplicate_claim: the request is a duplicate claim and replace was not asked for")
        elif self.kind == Self.HOST_GROUP_DIFFERS:
            writer.write("host_group_differs: the host is in host group ", self.held, ", not ", self.named)
        elif self.kind == Self.MAC_NONCE:
            writer.write(self.nonce.value())
        else:
            writer.write(self.store.value())


# =============================================================================
# IssueError.
# =============================================================================


struct IssueError(Copyable, Equatable, Movable, Writable):
    """Why no certificate was returned."""

    comptime UNKNOWN_REQUEST: UInt8 = 0
    comptime NOT_APPROVED: UInt8 = 1
    """The request waits for an operator: the poll's answer is "pending", not a refusal."""
    comptime DENIED: UInt8 = 2
    """The request or its host id is denied."""
    comptime SIGN: UInt8 = 3
    """The CA refused to sign: the signing error's text."""
    comptime STORE: UInt8 = 4
    """The store failed: its text."""

    var kind: UInt8
    """One of the constants."""
    var state: String
    """For `NOT_APPROVED` the Rust `Debug` text of the request's state."""
    var sign: Optional[SignError]
    """The signing error of `SIGN`."""
    var store: Optional[StoreError]
    """The store error of `STORE`."""

    def __init__(out self, kind: UInt8):
        self.kind = kind
        self.state = String()
        self.sign = Optional[SignError]()
        self.store = Optional[StoreError]()

    @staticmethod
    def unknown_request() -> Self:
        """`UnknownRequest`."""
        return Self(Self.UNKNOWN_REQUEST)

    @staticmethod
    def not_approved(state: String) -> Self:
        """`NotApproved(state)`, `state` being the Rust `Debug` text of the request's state."""
        var out = Self(Self.NOT_APPROVED)
        out.state = state.copy()
        return out^

    @staticmethod
    def denied() -> Self:
        """`Denied`."""
        return Self(Self.DENIED)

    @staticmethod
    def of_sign(e: SignError) -> Self:
        """`Sign(#[from] SignError)`."""
        var out = Self(Self.SIGN)
        out.sign = Optional[SignError](e)
        return out^

    @staticmethod
    def of_store(e: StoreError) -> Self:
        """`Store(#[from] StoreError)`."""
        var out = Self(Self.STORE)
        out.store = Optional[StoreError](e.copy())
        return out^

    def token(self) -> String:
        """The refusal token: `not_approved` for a pending request (Rust: none), `sign_failed` for a signing failure
        (Rust: none), `store_failed` for a failure of the store."""
        if self.kind == Self.UNKNOWN_REQUEST:
            return String("unknown_request")
        if self.kind == Self.NOT_APPROVED:
            return String("not_approved")
        if self.kind == Self.DENIED:
            return String("denied")
        if self.kind == Self.SIGN:
            return String("sign_failed")
        return String("store_failed")

    def raced(self) -> Bool:
        """Whether the store raced."""
        return self.kind == Self.STORE and self.store.value().raced()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.UNKNOWN_REQUEST:
            writer.write("unknown_request: no request has this id")
        elif self.kind == Self.NOT_APPROVED:
            writer.write("the request is ", self.state, ", not approved")
        elif self.kind == Self.DENIED:
            writer.write("denied: the host is denied")
        elif self.kind == Self.SIGN:
            writer.write(self.sign.value())
        else:
            writer.write(self.store.value())


# =============================================================================
# PollError.
# =============================================================================


struct PollError(Copyable, Equatable, Movable, Writable):
    """Why a poll's signature was refused."""

    comptime UNKNOWN_REQUEST: UInt8 = 0
    comptime BAD_SIGNATURE: UInt8 = 1
    """The signature is not the request's key's over the poll message."""
    comptime BAD_NONCE_LENGTH: UInt8 = 2
    """The nonce is shorter than 16 or longer than 64 bytes; on the wire, `bad_signature`."""
    comptime STORE: UInt8 = 3
    """The store failed: its text."""

    var kind: UInt8
    """One of the constants."""
    var length: Int
    """For `BAD_NONCE_LENGTH` the nonce's length in bytes."""
    var store: Optional[StoreError]
    """The store error of `STORE`."""

    def __init__(out self, kind: UInt8):
        self.kind = kind
        self.length = 0
        self.store = Optional[StoreError]()

    @staticmethod
    def unknown_request() -> Self:
        """`UnknownRequest`."""
        return Self(Self.UNKNOWN_REQUEST)

    @staticmethod
    def bad_signature() -> Self:
        """`BadSignature`."""
        return Self(Self.BAD_SIGNATURE)

    @staticmethod
    def bad_nonce_length(length: Int) -> Self:
        """`BadNonce(length)`."""
        var out = Self(Self.BAD_NONCE_LENGTH)
        out.length = length
        return out^

    @staticmethod
    def of_store(e: StoreError) -> Self:
        """`Store(#[from] StoreError)`."""
        var out = Self(Self.STORE)
        out.store = Optional[StoreError](e.copy())
        return out^

    def token(self) -> String:
        """The refusal token; `store_failed` for a failure of the store."""
        if self.kind == Self.UNKNOWN_REQUEST:
            return String("unknown_request")
        if self.kind == Self.STORE:
            return String("store_failed")
        return String("bad_signature")

    def raced(self) -> Bool:
        """Whether the store raced."""
        return self.kind == Self.STORE and self.store.value().raced()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.UNKNOWN_REQUEST:
            writer.write("unknown_request: no request has this id")
        elif self.kind == Self.BAD_SIGNATURE:
            writer.write("bad_signature: the signature does not verify under the request's key")
        elif self.kind == Self.BAD_NONCE_LENGTH:
            writer.write("bad_signature: the nonce is ", self.length, " bytes, not 16 to 64")
        else:
            writer.write(self.store.value())


# =============================================================================
# RejectError.
# =============================================================================


struct RejectError(Copyable, Equatable, Movable, Writable):
    """Why a rejection was refused; nothing is written when one is returned."""

    comptime UNKNOWN_REQUEST: UInt8 = 0
    comptime NOT_PENDING: UInt8 = 1
    """The request was approved, its certificate issued, or its host denied after its approval."""
    comptime STORE: UInt8 = 2
    """The store failed: its text."""

    var kind: UInt8
    """One of the constants."""
    var state: String
    """For `NOT_PENDING` the Rust `Debug` text of the request's state."""
    var store: Optional[StoreError]
    """The store error of `STORE`."""

    def __init__(out self, kind: UInt8):
        self.kind = kind
        self.state = String()
        self.store = Optional[StoreError]()

    @staticmethod
    def unknown_request() -> Self:
        """`UnknownRequest`."""
        return Self(Self.UNKNOWN_REQUEST)

    @staticmethod
    def not_pending(state: String) -> Self:
        """`NotPending(state)`, `state` being the Rust `Debug` text of the request's state."""
        var out = Self(Self.NOT_PENDING)
        out.state = state.copy()
        return out^

    @staticmethod
    def of_store(e: StoreError) -> Self:
        """`Store(#[from] StoreError)`."""
        var out = Self(Self.STORE)
        out.store = Optional[StoreError](e.copy())
        return out^

    def token(self) -> String:
        """The refusal token; `store_failed` for a failure of the store."""
        if self.kind == Self.UNKNOWN_REQUEST:
            return String("unknown_request")
        if self.kind == Self.NOT_PENDING:
            return String("not_pending")
        return String("store_failed")

    def raced(self) -> Bool:
        """Whether the store raced."""
        return self.kind == Self.STORE and self.store.value().raced()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.UNKNOWN_REQUEST:
            writer.write("unknown_request: no request has this id")
        elif self.kind == Self.NOT_PENDING:
            writer.write("not_pending: the request is ", self.state)
        else:
            writer.write(self.store.value())
