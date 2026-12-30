# =============================================================================
# rows.mojo -- the store's checked rows, and the views the store answers with.
# =============================================================================
#
# The port of crates/hostkeeper-enrollment/src/enroll/rows.rs (the checked rows: every record the store reads through `Records`
# is checked here, whatever keeps it), of the views of enroll/mod.rs (`RequestView`, `EnrolledHost`, `Membership`, `HostHeld`,
# `RecordedApproval`, the state numbers) and of the `Claims` helpers of mod.rs (`data_macs`, `bmc`, `all_macs`).
#
# A request's state must be one this release knows and its key the one its id names; a host's key hash must be 32 bytes; a deny
# row's state must be one this release knows; host ids must parse; a record's schema must be 1 (the newest this release reads).
#
# Differences from the Rust:
# - The Rust file layer (`FileRecords`) checks the schema of a record as it decodes it (`the file has no schema`, `has schema
#   N; this release reads schema 1`). There is no file layer here, and the records are typed messages whose schema field a
#   writer of another release may have set: `check_schema` is the check, and every row check below runs it first.
# - The Rust `RequestState` enum is the state number (`comptime` constants `STATE_*`, the proto's numbers, 6 for `Expired`,
#   which the proto has no number for) and two words: `state_word` (the lower-case token, `duplicate_claim`) and `state_debug`
#   (the Rust `Debug` text, `DuplicateClaim`, which refusals quote). A view holds both (`state`, `state_name`).
# - `RequestView.expiry` (an `Option<Expiry>`) is two fields: `expired_unix` and `expired_after_secs`, both 0 unless the
#   request is `expired`.
# - The Rust `Claims` struct is the generated message `Claims`; `data_macs`, `bmc` and `all_macs` are free functions over it.
#   A MAC list is sorted by `MacAddress.__lt__` and deduplicated.
# - `view_of_request(r, now)` ignores `now` (Rust's view takes none): the clock is part of the signature the store was given.
#   It checks the state and the host ids, not the key (`RequestRow.check` does): the store checks the row it reads, then views it.
# - `RunningReport` and `ServiceReport` (the store's `HostRunning` and `RunningService`) are here, not in store_running.mojo,
#   because `EnrolledHost` holds one and store_running.mojo imports this module; store_running.mojo re-exports them.
# - `HostHeld` has the four Rust variants (`NONE`, `APPROVED`, `DENIED`, `RETIRED`).
# =============================================================================

from hostkeeper_enrollment.names import HostId, KeyHash, MacAddress, Role
from hostkeeper_enrollment.profile import P256Key
from hostkeeper_enrollment.record_key import RecordKey
from hostkeeper_enrollment.records import SCHEMA
from hostkeeper_enrollment.store_errors import (
    REASON_KEY_HASH_LEN,
    REASON_KEY_NOT_ID,
    REASON_NO_SCHEMA,
    StoreError,
)
from hostkeeper_enrollment_store.store import Claims, Deny, Host, Request, RunningBmc

# =============================================================================
# The states.
# =============================================================================

comptime STATE_PENDING: Int = 1
"""Waiting for an operator."""
comptime STATE_DUPLICATE_CLAIM: Int = 2
"""Waiting for an operator, and flagged as a duplicate claim (an alert was emitted)."""
comptime STATE_APPROVED: Int = 3
"""Approved; the certificate is made at the next poll."""
comptime STATE_ISSUED: Int = 4
"""The certificate of the current round is made."""
comptime STATE_DENIED: Int = 5
"""The host it was approved for is denied, or the request was rejected."""
comptime STATE_EXPIRED: Int = 6
"""It waited for an operator longer than the request TTL. Not a state the record's `state` field holds: the record keeps the
waiting state it expired in and sets `expired_unix`, which a release before expiry ignores."""

comptime DENY_RETIRING: Int = 1
"""A deny row whose host may still have an update in flight."""
comptime DENY_RETIRED: Int = 2
"""A deny row that is final."""
comptime DENY_CLEARED: Int = 3
"""A deny row an approval took the host id out of."""


def state_known(state: Int) -> Bool:
    """Whether `state` is a request state number a record holds (1 to 5; never `STATE_EXPIRED`)."""
    return state >= STATE_PENDING and state <= STATE_DENIED


def is_waiting_state(state: Int) -> Bool:
    """Whether `state` is waiting for an operator: pending, or flagged a duplicate claim."""
    return state == STATE_PENDING or state == STATE_DUPLICATE_CLAIM


def state_word(state: Int) -> String:
    """The lower-case word of the state: `pending`, `duplicate_claim`, `approved`, `issued`, `denied`, `expired`."""
    if state == STATE_PENDING:
        return String("pending")
    if state == STATE_DUPLICATE_CLAIM:
        return String("duplicate_claim")
    if state == STATE_APPROVED:
        return String("approved")
    if state == STATE_ISSUED:
        return String("issued")
    if state == STATE_DENIED:
        return String("denied")
    return String("expired")


def state_debug(state: Int) -> String:
    """The Rust `Debug` text of the state, which a refusal quotes: `Pending`, `DuplicateClaim`, `Approved`, `Issued`,
    `Denied`, `Expired`."""
    if state == STATE_PENDING:
        return String("Pending")
    if state == STATE_DUPLICATE_CLAIM:
        return String("DuplicateClaim")
    if state == STATE_APPROVED:
        return String("Approved")
    if state == STATE_ISSUED:
        return String("Issued")
    if state == STATE_DENIED:
        return String("Denied")
    return String("Expired")


def is_waiting(r: Request) -> Bool:
    """Whether the request record is waiting for an operator (by the state it holds)."""
    return is_waiting_state(r.state.value)


def state_number(value: Int) -> UInt64:
    """`value` as the number an `unknown_state` error carries."""
    if value < 0:
        return 0
    return UInt64(value)


# =============================================================================
# Checks.
# =============================================================================


def check_schema(place: String, schema: UInt32) raises StoreError:
    """Refuses a record that carries no schema (`CORRUPT`, `the file has no schema`) or a schema newer than this release reads
    (`NEWER_SCHEMA`)."""
    if schema == 0:
        raise StoreError.corrupt(place, String(REASON_NO_SCHEMA))
    if schema > SCHEMA:
        raise StoreError.newer_schema(place, UInt64(schema))


def optional_host(place: String, text: String) raises StoreError -> Optional[HostId]:
    """`text` as an optional host id: empty is none; one outside the grammar is a corrupt record at `place`."""
    if len(text.as_bytes()) == 0:
        return Optional[HostId]()
    try:
        return Optional[HostId](HostId.parse(text))
    except e:
        raise StoreError.corrupt(place, String(e))


def claims_of_pb(claims: Optional[Claims]) -> Claims:
    """The claims of a record: the message, or empty claims when it holds none."""
    if claims:
        return claims.value().copy()
    return Claims(String(), String(), String(), List[String](), String(), String(), String())


# =============================================================================
# The request row.
# =============================================================================


struct RequestRow(Copyable, Movable):
    """A request record, checked."""

    var place: String
    """Where the record is kept."""
    var pb: Request
    """The message."""
    var id: KeyHash
    """The id it is kept under."""
    var key: P256Key
    """The key its `spki_der` holds."""
    var state: Int
    """The state number, `STATE_EXPIRED` for a waiting request with `expired_unix` set."""

    def __init__(out self, var place: String, var pb: Request, var id: KeyHash, var key: P256Key, state: Int):
        self.place = place^
        self.pb = pb^
        self.id = id^
        self.key = key^
        self.state = state

    @staticmethod
    def check(var place: String, var pb: Request, id: KeyHash) raises StoreError -> Self:
        """Checks the request `pb`, kept at `place` under the id `id`: its schema, its state (`UNKNOWN_STATE`) and that its
        key is the one its id names (`CORRUPT`). A waiting request with `expired_unix` set is `STATE_EXPIRED`."""
        check_schema(place, pb.schema)
        var stored = pb.state.value
        if not state_known(stored):
            raise StoreError.unknown_state(place, state_number(stored))
        var state = stored
        if is_waiting_state(stored) and pb.expired_unix != 0:
            state = STATE_EXPIRED
        var parsed = Optional[P256Key]()
        try:
            parsed = Optional[P256Key](P256Key.from_spki(Span(pb.spki_der)))
        except:
            pass
        if not parsed or parsed.value().key_hash() != id or pb.request_id != id.as_bytes():
            raise StoreError.corrupt(place, String(REASON_KEY_NOT_ID))
        return Self(place^, pb^, id.copy(), parsed.take(), state)

    def machine_id(self) -> String:
        """The machine id the request claims."""
        if self.pb.claims:
            return self.pb.claims.value().machine_id.copy()
        return String()

    def mac_serial(self) -> String:
        """The Mac serial number the request claims; empty when it claims none."""
        if self.pb.claims:
            return self.pb.claims.value().mac_serial.copy()
        return String()

    def renewal_of(self) raises StoreError -> Optional[HostId]:
        """The host this request renews."""
        return optional_host(self.place, self.pb.renewal_of)

    def host_id(self) raises StoreError -> Optional[HostId]:
        """The host id it was approved as."""
        if not self.pb.approved:
            return Optional[HostId]()
        return optional_host(self.place, self.pb.approved.value().host_id)

    def set_state(mut self, state: Int):
        """Sets a state the record holds, in the row and in its message; never `STATE_EXPIRED`, which `expire` sets."""
        self.state = state
        self.pb.state.value = state

    def expire(mut self, now: UInt64, ttl_secs: UInt64):
        """Marks the waiting request expired at `now` under `ttl_secs`: the message keeps its waiting state, so a release
        that does not know `expired_unix` reads it as waiting."""
        self.state = STATE_EXPIRED
        # A clock at 0 is not a time a request expires at: 0 means "not expired".
        self.pb.expired_unix = now if now > 1 else UInt64(1)
        self.pb.expired_after_secs = ttl_secs


# =============================================================================
# The host row, the deny row.
# =============================================================================


struct HostRow(Copyable, Movable):
    """A host record, checked."""

    var pb: Host
    """The message."""
    var key: KeyHash
    """The hash of the key the host holds."""

    def __init__(out self, var pb: Host, var key: KeyHash):
        self.pb = pb^
        self.key = key^

    @staticmethod
    def check(place: String, var pb: Host) raises StoreError -> Self:
        """Checks the host `pb`, kept at `place`: its schema, and that its key hash is 32 bytes."""
        check_schema(place, pb.schema)
        var key = KeyHash.from_bytes(Span(pb.key_hash))
        if not key:
            raise StoreError.corrupt(place, String(REASON_KEY_HASH_LEN))
        return Self(pb^, key.take())


def deny_state(place: String, pb: Deny) raises StoreError -> Int:
    """The state number of the deny row `pb`, kept at `place` (`DENY_RETIRING`, `DENY_RETIRED` or `DENY_CLEARED`): its
    schema is checked first, a state this release does not know is `UNKNOWN_STATE`."""
    check_schema(place, pb.schema)
    var state = pb.state.value
    if state < DENY_RETIRING or state > DENY_CLEARED:
        raise StoreError.unknown_state(place, state_number(state))
    return state


def deny_is_active(state: Int) -> Bool:
    """Whether the host is denied by a deny row in `state`: retiring or retired."""
    return state != DENY_CLEARED


# =============================================================================
# Views.
# =============================================================================


struct RequestView(Copyable, Movable):
    """A request as the store holds it."""

    var request_id: KeyHash
    """The SHA-256 of the CSR's SubjectPublicKeyInfo."""
    var state: String
    """`pending`, `duplicate_claim`, `approved`, `issued`, `denied` or `expired` (`state_word`)."""
    var state_name: String
    """The Rust `Debug` text of the state, which a refusal quotes (`state_debug`)."""
    var claims: Claims
    var image: String
    var posted_unix: UInt64
    var renewal_of: Optional[HostId]
    """The host the request renews."""
    var round: UInt32
    var host_id: Optional[HostId]
    """The host id it was approved as."""
    var mac_nonce_presented: Bool
    """The host presented a Mac nonce with the request."""
    var expired_unix: UInt64
    """When the sweep expired it, unix seconds; 0 unless the state is `expired`."""
    var expired_after_secs: UInt64
    """The request TTL it expired under, in seconds; 0 unless the state is `expired`."""

    def __init__(
        out self,
        var request_id: KeyHash,
        state: Int,
        var claims: Claims,
        var image: String,
        posted_unix: UInt64,
        var renewal_of: Optional[HostId],
        round: UInt32,
        var host_id: Optional[HostId],
        mac_nonce_presented: Bool,
        expired_unix: UInt64,
        expired_after_secs: UInt64,
    ):
        self.request_id = request_id^
        self.state = state_word(state)
        self.state_name = state_debug(state)
        self.claims = claims^
        self.image = image^
        self.posted_unix = posted_unix
        self.renewal_of = renewal_of^
        self.round = round
        self.host_id = host_id^
        self.mac_nonce_presented = mac_nonce_presented
        self.expired_unix = expired_unix
        self.expired_after_secs = expired_after_secs

    def number(self) -> Int:
        """The state number of the view (`STATE_*`)."""
        if self.state == "pending":
            return STATE_PENDING
        if self.state == "duplicate_claim":
            return STATE_DUPLICATE_CLAIM
        if self.state == "approved":
            return STATE_APPROVED
        if self.state == "issued":
            return STATE_ISSUED
        if self.state == "denied":
            return STATE_DENIED
        return STATE_EXPIRED

    def is_pending(self) -> Bool:
        """Whether the request waits for an operator: pending, or flagged a duplicate claim."""
        return self.state == "pending" or self.state == "duplicate_claim"


def view_of_request_at(place: String, r: Request) raises StoreError -> RequestView:
    """The view of the request record `r` kept at `place`: the state it holds (`UNKNOWN_STATE` when this release does not
    know it), `STATE_EXPIRED` for a waiting request with `expired_unix` set, and its host ids (`CORRUPT` when one does not
    parse). The key is not checked (`RequestRow.check`)."""
    var stored = r.state.value
    if not state_known(stored):
        raise StoreError.unknown_state(place, state_number(stored))
    var id = KeyHash.from_bytes(Span(r.request_id))
    if not id:
        raise StoreError.corrupt(place, String(REASON_KEY_NOT_ID))
    var state = stored
    var expired = False
    if is_waiting_state(stored) and r.expired_unix != 0:
        state = STATE_EXPIRED
        expired = True
    var host_text = String()
    if r.approved:
        host_text = r.approved.value().host_id.copy()
    return RequestView(
        id.take(),
        state,
        claims_of_pb(r.claims),
        r.image.copy(),
        r.posted_unix,
        optional_host(place, r.renewal_of),
        r.round,
        optional_host(place, host_text),
        r.mac_nonce_presented,
        r.expired_unix if expired else UInt64(0),
        r.expired_after_secs if expired else UInt64(0),
    )


def view_of_request(r: Request, now: UInt64) raises StoreError -> RequestView:
    """`view_of_request_at` for a record kept where the in-memory fake keeps it (`memory/requests/<hex>`). `now` is not
    read."""
    var id = KeyHash.from_bytes(Span(r.request_id))
    if not id:
        raise StoreError.unkeyed("request")
    return view_of_request_at(RecordKey.request(id.value()).place(), r)


struct HostHeld(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """What the store holds for a host id (`EnrollmentStore.held`). It is read from the store's records alone, so it is the
    same before and after a restart."""

    comptime NONE: UInt8 = 0
    """No host: the id was never approved, and is not denied."""
    comptime APPROVED: UInt8 = 1
    """A host was approved as the id (its host record names its key), and the id is not denied."""
    comptime DENIED: UInt8 = 2
    """The id is denied and its deny row is retiring: an update may still be in flight on it."""
    comptime RETIRED: UInt8 = 3
    """The id is denied and its deny row is final."""

    var kind: UInt8
    """One of the constants."""

    def __init__(out self, kind: UInt8):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind


@fieldwise_init
struct Membership(Copyable, Movable):
    """The host group of an enrolled host, as its host record keeps it."""

    var host_group: String
    """The group the host is in; empty for a host in none."""
    var moving_from: Optional[String]
    """The group the host moves from while a move runs (empty when it was in none); none when it is not moving."""


@fieldwise_init
struct ServiceReport(Copyable, Movable):
    """One service of what a daemon says it runs (`RunningService`)."""

    var service: String
    var version: String
    var installer: String
    var updating: Optional[String]
    """The version the service is updating to; none when it is not."""


@fieldwise_init
struct RunningReport(Copyable, Movable):
    """What a host's daemon said it runs (`HostRunning`): its agent and its services, as far as the store keeps it."""

    var agent_name: String
    var agent_version: String
    var services: List[ServiceReport]


@fieldwise_init
struct EnrolledHost(Copyable, Movable):
    """A host that holds an approval and is not denied: what the coordinator matches against its host inventory."""

    var host_id: HostId
    var claims: Claims
    """What the host claimed in the request its key was approved from."""
    var approved_unix: UInt64
    """When that request was last approved, unix seconds; 0 for an approval recorded without an approver."""
    var first_heartbeat_unix: Optional[UInt64]
    """When the coordinator accepted the host's first heartbeat since that approval; none until it does."""
    var first_serving_unix: Optional[UInt64]
    """When the coordinator accepted the host's first heartbeat since that approval that reported a service it manages for
    the host installed and healthy; none until it does."""
    var role: Role
    var host_group: String
    """The host group the host is in; empty for a host in none."""
    var moving_from: Optional[String]
    """The group the host moves from while a move runs; none when it is not moving."""
    var running: Optional[RunningReport]
    """What the host's daemon last said it runs; none until a heartbeat after the approval."""
    var running_unix: Optional[UInt64]
    """When the coordinator accepted the heartbeat `running` was last written from; none with it."""
    var bmc: Optional[RunningBmc]
    """The host's BMC as its daemon last reported it; none until a heartbeat after the approval carries one, or when the
    stored address does not parse."""


@fieldwise_init
struct RecordedApproval(Copyable, Movable):
    """An approval as the store holds it with its record: what the coordinator audits."""

    var request_id: KeyHash
    var host_id: String
    var role: String
    var host_group: String
    """The host group the approval put the host in; empty for none."""
    var services: List[String]
    var replace: Bool
    """The approval was asked to take the host id over (`replace`), or a Mac's request took its own host id over from its
    earlier key."""
    var approver: String
    var approved_unix: UInt64
    var reason: String
    var claims: Claims
    """What the host claimed when it asked."""
    var mac_nonce: Bool
    """The approval consumed a Mac nonce."""


# =============================================================================
# The MACs a host claims.
# =============================================================================


def _sorted_unique(macs: List[MacAddress]) -> List[MacAddress]:
    """`macs` sorted (insertion sort: the lists are a handful of addresses) without duplicates."""
    var sorted = List[MacAddress]()
    for i in range(len(macs)):
        sorted.append(macs[i].copy())
        var j = len(sorted) - 1
        while j > 0 and sorted[j] < sorted[j - 1]:
            var held = sorted[j].copy()
            sorted[j] = sorted[j - 1].copy()
            sorted[j - 1] = held^
            j -= 1
    var out = List[MacAddress]()
    for i in range(len(sorted)):
        if i == 0 or sorted[i] != sorted[i - 1]:
            out.append(sorted[i].copy())
    return out^


def data_macs(c: Claims) -> List[MacAddress]:
    """The claimed addresses that read as MAC addresses, in their one spelling, sorted, without duplicates. An address of
    another shape (an InfiniBand address) is left out."""
    var macs = List[MacAddress]()
    for i in range(len(c.addresses)):
        try:
            macs.append(MacAddress.parse(c.addresses[i]))
        except:
            pass
    return _sorted_unique(macs)


def bmc(c: Claims) -> Optional[MacAddress]:
    """The claimed BMC MAC, when there is one that reads as a MAC address."""
    try:
        return Optional[MacAddress](MacAddress.parse(c.bmc_mac))
    except:
        return Optional[MacAddress]()


def all_macs(c: Claims) -> List[MacAddress]:
    """Every MAC the host claims: its data MACs and its BMC MAC, sorted, without duplicates."""
    var macs = data_macs(c)
    var kept = bmc(c)
    if kept:
        macs.append(kept.take())
    return _sorted_unique(macs)
