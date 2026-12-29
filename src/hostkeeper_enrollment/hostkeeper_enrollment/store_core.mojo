# =============================================================================
# store_core.mojo -- the enrollment store itself: its records, the decision that retries over a raced write, the checked
# loaders and the readers.
# =============================================================================
#
# The port of crates/hostkeeper-enrollment/src/enroll/store.rs (the structure, `decided`, the `saw_*` and `load_*`
# readers, `bound_macs`, `recorded_approvals`), of the readers of hosts.rs (`held`, `is_denied`, `is_retiring`,
# `host_role_for`, `enrolled_host`, `enrolled_host_ids`, `enrolled_hosts`, `renew_allowed`, `is_duplicate`), of the readers
# of groups.rs (`membership`, `memberships`), of rows.rs (the checked rows: `RequestRow`, `HostRow` and the deny state) and
# of `RecordedApproval` and `NewRequest` of mod.rs. The operations that write are free functions of the modules
# `store_post`, `store_approve`, `store_issue`, `store_nonce`, `store_reject` and `store_running`, which take the store as
# `mut store` (a Rust `&self` method that mutates through a Mutex is a `mut` borrow here).
#
# Every decision that writes runs in `decided`: it reads the records it decides by, noting each as it was read (`Seen`), and
# its write lands only when they still are so. When another writer changed one in between, the write is refused with
# nothing written and the decision runs once more on what that writer left, up to `DECISION_RUNS` runs (S8).
#
# Differences from the Rust code:
# - No thread and no mutex: `RecordsLock.exclusive` is not read. Each run of a decision takes `records.lock()` (a counted
#   operation of the fake), as Rust's `lock` does, and the store holds nothing between calls.
# - A Rust closure `decide` is a struct that implements `Decide` and keeps its answer, and the refusals of its operation, in
#   its fields; `decided` answers the store's failure, if any, and the operation then raises what the struct kept. A refusal
#   that is not a store failure ends the decision at once (it is never retried), as in Rust.
# - The checked rows (`RequestRow`, `HostRow`, the deny state, the schema checks) are rows.mojo's; the loaders here read through
#   `Records` and note each record in `seen` before checking it, so a deny or a retire of a host whose request is unreadable
#   still commits the deny row. The serial counter's record is read by `Records.take_serial`, which checks its own.
# - The caches (`live`, `heard`, `served`, `running`, `bmcs`) are lists of small structs searched in order, keyed by the
#   host id's text, where Rust has maps behind mutexes.
# - A request's state is an `Int` (`STATE_PENDING` .. `STATE_EXPIRED`, the proto numbers and 6 for the derived expired
#   state); the view of it is `rows.view_of_request`'s. `RequestRow.state` is the state with `expired_unix` applied.
# - The warn events are komira `log` calls with the Rust message texts; the debug event of a decision run again is too.
# - `with_max_pending` and `with_host_validity_secs` consume the store and return it; `max_pending` and
#   `host_validity_secs` are fields.
# - `is_duplicate` takes `now` and does not read it (the Mojo callers have it at hand; Rust does not take it).
# =============================================================================

from hostkeeper_config.ip import IpAddr
from hostkeeper_enrollment.issue import HOST_VALIDITY_SECS
from hostkeeper_enrollment.names import HostId, KeyHash, MacAddress, Role
from hostkeeper_enrollment.record_key import Record, RecordKey, Seen
from hostkeeper_enrollment.records import DECISION_RUNS, DEFAULT_MAX_PENDING, Records, SCHEMA
from hostkeeper_enrollment.rows import (
    DENY_CLEARED,
    DENY_RETIRED,
    DENY_RETIRING,
    EnrolledHost,
    HostHeld,
    HostRow,
    Membership,
    RecordedApproval,
    RequestRow,
    RequestView,
    RunningReport,
    STATE_EXPIRED,
    all_macs,
    check_schema,
    claims_of_pb,
    deny_is_active,
    deny_state,
    is_waiting_state,
    view_of_request,
)
from hostkeeper_enrollment.running_report import report_of_record
from hostkeeper_enrollment.store_errors import (
    REASON_HOST_REQUEST_MISSING,
    REASON_KEY_NOT_ID,
    StoreError,
)
from hostkeeper_enrollment_store.store import (
    Claims,
    Deny,
    DenyState,
    Host,
    Issued,
    MacNonce,
    Request,
    RunningBmc,
)
from log import ArgStr, Field, debug


def corrupt(path: String, reason: String) -> StoreError:
    """A record this release cannot read, kept at `path`."""
    return StoreError.corrupt(path.copy(), reason.copy())


def _approved_unix(row: RequestRow) -> UInt64:
    """When the request was approved; 0 for an approval recorded without an approver, and for none."""
    if row.pb.approved:
        return row.pb.approved.value().approved_unix
    return 0


def deny_record(host: HostId, state: Int, cleared_by: List[UInt8]) -> Record:
    """The deny row of `host` in `state`, cleared by the request `cleared_by` (none: empty)."""
    return Record.of_deny(host, Deny(SCHEMA, host.as_str(), DenyState(state), cleared_by.copy()))


def mac_less(a: MacAddress, b: MacAddress) -> Bool:
    """Whether the octets of `a` sort before those of `b`."""
    var left = a.octets()
    var right = b.octets()
    for i in range(5):
        if left[i] != right[i]:
            return left[i] < right[i]
    return left[5] < right[5]


def sorted_unique_macs(var macs: List[MacAddress]) -> List[MacAddress]:
    """`macs` in octet order, each once."""
    var out = List[MacAddress]()
    for i in range(len(macs)):
        var at = len(out)
        var present = False
        for j in range(len(out)):
            if out[j] == macs[i]:
                present = True
                break
            if mac_less(macs[i], out[j]):
                at = j
                break
        if present:
            continue
        out.insert(at, macs[i].copy())
    return out^


def canonical_ip(text: String) -> Optional[String]:
    """The text Rust's `Display` writes for the IPv4 or IPv6 address `text` names (hostkeeper_config's `IpAddr`), or
    nothing when `text` names none."""
    var ip = IpAddr.parse(text)
    if not ip:
        return Optional[String]()
    return Optional[String](String(ip.value()))


def kept_bmc(record: RunningBmc) -> Optional[RunningBmc]:
    """What `record` holds, its address and MAC each in their one spelling; none when its address or MAC does not read as
    one (a record this release did not write), which the next report writes over."""
    var ip = canonical_ip(record.ip)
    if not ip:
        return Optional[RunningBmc]()
    var mac: MacAddress
    try:
        mac = MacAddress.parse(record.mac)
    except:
        return Optional[RunningBmc]()
    return Optional[RunningBmc](RunningBmc(ip.take(), String(mac), record.at_unix))


@fieldwise_init
struct NewRequest(Copyable, Movable):
    """A request as the coordinator received it."""

    var csr_der: List[UInt8]
    """The PKCS#10 request, DER."""
    var claims: Claims
    var image: String
    """The boot image or package the host says it was installed from."""
    var renewal_of: Optional[HostId]
    """The host this request renews, for a host whose certificate expired."""
    var mac_nonce_presented: Bool
    """The host presented a Mac nonce with the request (the nonce is checked when the request is approved)."""


@fieldwise_init
struct LiveMark(Copyable, Movable):
    """A machine id that reported a host id live, and when."""

    var host: String
    var machine: String
    var at: UInt64


@fieldwise_init
struct RunningNote(Copyable, Movable):
    """What a host's record is known to hold of what it runs."""

    var host: String
    var report: RunningReport


@fieldwise_init
struct BmcNote(Copyable, Movable):
    """The BMC a host's record is known to hold, and when it was noted."""

    var host: String
    var ip: String
    var mac: String
    var at: UInt64


struct EnrollmentStore[R: Records](Copyable, Movable, Writable):
    """The enrollment store over its `Records`."""

    var records: Self.R
    var max_pending: Int
    """The most requests that may wait for an operator."""
    var host_validity_secs: UInt64
    """How long a host certificate the store issues is valid, in seconds."""
    var live: List[LiveMark]
    """Per host id, the machine ids that reported it live and when, within the window."""
    var heard: List[String]
    """The hosts whose host record is known to hold a first heartbeat since its approval."""
    var served: List[String]
    """The hosts whose host record is known to hold the first heartbeat that reported a managed service serving."""
    var running: List[RunningNote]
    """Per host, what its host record is known to hold of what it runs."""
    var bmcs: List[BmcNote]
    """Per host, the BMC its host record is known to hold and when it was noted."""

    def __init__(out self, var records: Self.R):
        self.records = records^
        self.max_pending = DEFAULT_MAX_PENDING
        self.host_validity_secs = HOST_VALIDITY_SECS
        self.live = List[LiveMark]()
        self.heard = List[String]()
        self.served = List[String]()
        self.running = List[RunningNote]()
        self.bmcs = List[BmcNote]()

    def with_max_pending(var self, max: Int) -> Self:
        """The same store, letting at most `max` requests wait for an operator."""
        self.max_pending = max
        return self^

    def with_host_validity_secs(var self, secs: UInt64) -> Self:
        """The same store, issuing host certificates valid `secs` from their signing. The CA refuses a value of 0 or over
        `HOST_VALIDITY_SECS` when it signs."""
        self.host_validity_secs = secs
        return self^

    def write_to(self, mut writer: Some[Writer]):
        writer.write("EnrollmentStore(", self.records, ")")

    # -- what the store keeps in memory -------------------------------------------------------------------------

    def forget(mut self, host: HostId):
        """Forgets everything held in memory of `host`: an approval writes the host record anew, so nothing the store
        remembered of the old one holds."""
        var name = host.as_str()
        var live = List[LiveMark]()
        for i in range(len(self.live)):
            if self.live[i].host != name:
                live.append(self.live[i].copy())
        self.live = live^
        var heard = List[String]()
        for i in range(len(self.heard)):
            if self.heard[i] != name:
                heard.append(self.heard[i].copy())
        self.heard = heard^
        var served = List[String]()
        for i in range(len(self.served)):
            if self.served[i] != name:
                served.append(self.served[i].copy())
        self.served = served^
        var running = List[RunningNote]()
        for i in range(len(self.running)):
            if self.running[i].host != name:
                running.append(self.running[i].copy())
        self.running = running^
        var bmcs = List[BmcNote]()
        for i in range(len(self.bmcs)):
            if self.bmcs[i].host != name:
                bmcs.append(self.bmcs[i].copy())
        self.bmcs = bmcs^

    # -- the checked loaders ------------------------------------------------------------------------------------

    def host_path(self, host: HostId) -> String:
        """Where the host record of `host` is kept."""
        return self.records.place(RecordKey.host_key(host))

    def load_request(self, id: KeyHash) raises StoreError -> Optional[RequestRow]:
        """The request `id`, checked."""
        var seen = List[Seen]()
        return self.saw_request(id, seen)

    def saw_request(self, id: KeyHash, mut seen: List[Seen]) raises StoreError -> Optional[RequestRow]:
        """The request `id`, checked, noted in `seen` as it was read."""
        var held = self.records.request(id)
        var key = RecordKey.request(id)
        if held:
            seen.append(Seen.of(key.copy(), Record.of_request(held.value().copy())))
        else:
            seen.append(Seen.absent(key.copy()))
        if not held:
            return Optional[RequestRow]()
        return Optional[RequestRow](RequestRow.check(self.records.place(key), held.take(), id))

    def saw_issued(self, id: KeyHash, mut seen: List[Seen]) raises StoreError -> Optional[Issued]:
        """The issued certificate of request `id`, noted in `seen` as it was read."""
        var held = self.records.issued(id)
        var key = RecordKey.issued(id)
        if held:
            seen.append(Seen.of(key.copy(), Record.of_issued(held.value().copy())))
        else:
            seen.append(Seen.absent(key.copy()))
        if held:
            check_schema(self.records.place(key), held.value().schema)
        return held^

    def all_requests(self) raises StoreError -> List[RequestRow]:
        """Every request, checked, in the order of their ids."""
        var out = List[RequestRow]()
        var all = self.records.requests()
        for i in range(len(all)):
            var named = KeyHash.from_bytes(Span(all[i].request_id))
            if not named:
                raise corrupt(String("the requests"), String(REASON_KEY_NOT_ID))
            var id = named.take()
            out.append(RequestRow.check(self.records.place(RecordKey.request(id)), all[i].copy(), id))
        return out^

    def load_host(self, host: HostId) raises StoreError -> Optional[HostRow]:
        """The host `host`, checked."""
        var seen = List[Seen]()
        return self.saw_host(host, seen)

    def saw_host(self, host: HostId, mut seen: List[Seen]) raises StoreError -> Optional[HostRow]:
        """The host `host`, checked, noted in `seen` as it was read."""
        var held = self.records.host(host)
        var key = RecordKey.host_key(host)
        if held:
            seen.append(Seen.of(key.copy(), Record.of_host(host, held.value().copy())))
        else:
            seen.append(Seen.absent(key.copy()))
        if not held:
            return Optional[HostRow]()
        return Optional[HostRow](HostRow.check(self.records.place(key), held.take()))

    def host_ids(self) raises StoreError -> List[HostId]:
        """The host ids of every host record, sorted."""
        return self.records.host_ids()

    def load_deny(self, host: HostId) raises StoreError -> Optional[Int]:
        """The state of the deny row of `host` (`DENY_RETIRING` ..), none for no row."""
        var seen = List[Seen]()
        return self.saw_deny(host, seen)

    def saw_deny(self, host: HostId, mut seen: List[Seen]) raises StoreError -> Optional[Int]:
        """The state of the deny row of `host`, noted in `seen` as it was read."""
        var held = self.records.deny(host)
        var key = RecordKey.deny(host)
        if held:
            seen.append(Seen.of(key.copy(), Record.of_deny(host, held.value().copy())))
        else:
            seen.append(Seen.absent(key.copy()))
        if not held:
            return Optional[Int]()
        return Optional[Int](deny_state(self.records.place(key), held.value()))

    def saw_denied(self, host: HostId, mut seen: List[Seen]) raises StoreError -> Bool:
        """Whether `host` is denied (retiring or retired), its deny row noted in `seen`."""
        var state = self.saw_deny(host, seen)
        return Bool(state) and deny_is_active(state.value())

    def denied(self, host: HostId) raises StoreError -> Bool:
        """The host id is denied: retiring or retired."""
        var state = self.load_deny(host)
        return Bool(state) and deny_is_active(state.value())

    # -- the readers --------------------------------------------------------------------------------------------

    def request(self, id: KeyHash, now: UInt64) raises StoreError -> Optional[RequestView]:
        """The request `id`, as the store holds it."""
        var row = self.load_request(id)
        if not row:
            return Optional[RequestView]()
        return Optional[RequestView](view_of_request(row.value().pb, now))

    def pending(self, now: UInt64) raises StoreError -> List[RequestView]:
        """The requests waiting for an operator, duplicate claims included, in the order of their ids."""
        var out = List[RequestView]()
        var rows = self.all_requests()
        for i in range(len(rows)):
            if is_waiting_state(rows[i].state):
                out.append(view_of_request(rows[i].pb, now))
        return out^

    def expired(self, now: UInt64) raises StoreError -> List[RequestView]:
        """The requests that expired, in the order of their ids."""
        var out = List[RequestView]()
        var rows = self.all_requests()
        for i in range(len(rows)):
            if rows[i].state == STATE_EXPIRED:
                out.append(view_of_request(rows[i].pb, now))
        return out^

    def held(self, host: HostId) raises StoreError -> HostHeld:
        """What the store holds for `host`: its deny row when it has one that is not cleared, else an approved host when
        its host record is there, else nothing."""
        var state = self.load_deny(host)
        if state:
            if state.value() == DENY_RETIRING:
                return HostHeld(HostHeld.DENIED)
            if state.value() == DENY_RETIRED:
                return HostHeld(HostHeld.RETIRED)
        if self.load_host(host):
            return HostHeld(HostHeld.APPROVED)
        return HostHeld(HostHeld.NONE)

    def is_denied(self, host: HostId) raises StoreError -> Bool:
        """Whether `host` is denied (retiring or retired): what the heartbeat handshake and `Renew` check."""
        return self.denied(host)

    def is_retiring(self, host: HostId) raises StoreError -> Bool:
        """Whether `host` is denied and may still have an update in flight."""
        var state = self.load_deny(host)
        return Bool(state) and state.value() == DENY_RETIRING

    def is_duplicate(self, host: HostId, now: UInt64) raises StoreError -> Bool:
        """Whether `host` is marked duplicate: two live daemons with different machine ids reported it within one window.
        The mark is durable, and only an approval of a new key for the host id (`replace`) clears it."""
        var row = self.load_host(host)
        return Bool(row) and row.value().pb.duplicate

    def role_of(self, host: HostId, row: HostRow) raises StoreError -> Role:
        """The role the host record `row` of `host` holds."""
        try:
            return Role.parse(row.pb.role)
        except e:
            raise corrupt(self.host_path(host), String(e))

    def host_role(self, host: HostId) raises StoreError -> Optional[Role]:
        """The role `host` was approved for; none for a host id never approved."""
        var row = self.load_host(host)
        if not row:
            return Optional[Role]()
        return Optional[Role](self.role_of(host, row.value()))

    def host_role_for(self, host: HostId, key: KeyHash) raises StoreError -> Optional[Role]:
        """The role `host` was approved for, when its approval is for the key `key`; none for a host id never approved,
        or taken over by another key since (an approval with `replace`)."""
        var row = self.load_host(host)
        if not row or not row.value().key.equals_in_constant_time(key):
            return Optional[Role]()
        return Optional[Role](self.role_of(host, row.value()))

    def renewal_allowed(self, host: HostId, key: KeyHash) raises StoreError -> Bool:
        """Whether `key` may renew the certificate of `host`: the host was approved for that key and is not denied."""
        var denied = self.denied(host)
        var row = self.load_host(host)
        var holds = Bool(row) and row.value().key == key
        return holds and not denied

    def enrolled_host(self, host: HostId) raises StoreError -> Optional[EnrolledHost]:
        """`host` as enrolled: its host record names the key it was approved for, and the request of that key holds what
        it claimed and when it was approved. None for a host id never approved, or denied."""
        var held = self.load_host(host)
        if not held:
            return Optional[EnrolledHost]()
        var row = held.take()
        if self.denied(host):
            return Optional[EnrolledHost]()
        var role = self.role_of(host, row)
        var request = self.load_request(row.key)
        if not request:
            raise corrupt(self.host_path(host), String(REASON_HOST_REQUEST_MISSING))
        var running = Optional[RunningReport]()
        var running_unix = Optional[UInt64]()
        var bmc = Optional[RunningBmc]()
        if row.pb.running:
            running = Optional[RunningReport](report_of_record(row.pb.running.value()))
            running_unix = Optional[UInt64](row.pb.running.value().at_unix)
            if row.pb.running.value().bmc:
                bmc = kept_bmc(row.pb.running.value().bmc.value())
        return Optional[EnrolledHost](
            EnrolledHost(
                host.copy(),
                claims_of_pb(request.value().pb.claims),
                _approved_unix(request.value()),
                row.pb.first_heartbeat_unix.copy(),
                row.pb.first_serving_unix.copy(),
                role,
                row.pb.host_group.copy(),
                row.pb.moving_from.copy(),
                running^,
                running_unix^,
                bmc^,
            )
        )

    def enrolled_host_ids(self) raises StoreError -> List[HostId]:
        """The host ids of every enrolled host: those with a host record that are not denied, by host id. Reads no
        request."""
        var ids = List[HostId]()
        var all = self.host_ids()
        for i in range(len(all)):
            if not self.denied(all[i]):
                ids.append(all[i])
        return ids^

    def enrolled_hosts(self) raises StoreError -> List[EnrolledHost]:
        """Every enrolled host, by host id."""
        var enrolled = List[EnrolledHost]()
        var all = self.host_ids()
        for i in range(len(all)):
            var one = self.enrolled_host(all[i])
            if one:
                enrolled.append(one.take())
        return enrolled^

    def membership(self, host: HostId) raises StoreError -> Optional[Membership]:
        """The group of `host`, and the group it moves from if it is moving; none for a host id never approved, or
        denied."""
        var row = self.load_host(host)
        if not row:
            return Optional[Membership]()
        if self.denied(host):
            return Optional[Membership]()
        return Optional[Membership](Membership(row.value().pb.host_group.copy(), row.value().pb.moving_from.copy()))

    def memberships(self) raises StoreError -> List[Tuple[HostId, Membership]]:
        """The group of every enrolled host, by host id. Reads no request."""
        var all = List[Tuple[HostId, Membership]]()
        var ids = self.host_ids()
        for i in range(len(ids)):
            var held = self.membership(ids[i])
            if held:
                all.append((ids[i], held.take()))
        return all^

    def bound_macs(self) raises StoreError -> List[MacAddress]:
        """The MACs bound to enrolled hosts: the universally administered unicast MACs (data and BMC) claimed by the
        request each approved host's key came from, for every host that is not denied. Sorted, each once."""
        var hosts = List[HostId]()
        var rows = List[HostRow]()
        var ids = self.host_ids()
        for i in range(len(ids)):
            if not self.denied(ids[i]):
                var row = self.load_host(ids[i])
                if row:
                    hosts.append(ids[i])
                    rows.append(row.take())
        var bound = List[MacAddress]()
        for i in range(len(rows)):
            var request = self.load_request(rows[i].key)
            if not request:
                raise corrupt(self.host_path(hosts[i]), String(REASON_HOST_REQUEST_MISSING))
            var macs = all_macs(claims_of_pb(request.value().pb.claims))
            for j in range(len(macs)):
                if macs[j].is_universal_unicast():
                    bound.append(macs[j].copy())
        return sorted_unique_macs(bound^)

    def recorded_approvals(self) raises StoreError -> List[RecordedApproval]:
        """The approvals recorded with an approver, in the order of their request ids: what the coordinator audits, and
        audits again at a start when its entry is missing."""
        var out = List[RecordedApproval]()
        var rows = self.all_requests()
        for i in range(len(rows)):
            if not rows[i].pb.approved:
                continue
            var approved = rows[i].pb.approved.value().copy()
            if approved.approver.byte_length() == 0:
                continue
            out.append(
                RecordedApproval(
                    rows[i].id.copy(),
                    approved.host_id.copy(),
                    approved.role.copy(),
                    approved.host_group.copy(),
                    approved.services.copy(),
                    approved.replace,
                    approved.approver.copy(),
                    approved.approved_unix,
                    approved.reason.copy(),
                    claims_of_pb(rows[i].pb.claims),
                    len(approved.mac_nonce_sha256) > 0,
                )
            )
        return out^

    # -- the writes the operations share ------------------------------------------------------------------------

    def commit(self, seen: List[Seen], records: List[Record]) raises StoreError:
        """Writes `records` in one commit, when every record of `seen` still is as it was read."""
        self.records.commit(seen, records)


trait Decide:
    """One decision of the store: what runs under `decided`, again when its write is refused for a raced record. It keeps
    its answer, and the refusal of its operation, in its fields; a run starts by clearing what the run before left."""

    def run[R: Records](mut self, mut store: EnrollmentStore[R]) raises StoreError:
        """Reads, decides and writes once; raises the store's failure, a `Raced` one among them."""
        ...


def decided[R: Records, B: Decide](mut store: EnrollmentStore[R], mut body: B) -> Optional[StoreError]:
    """Runs `body` under the records' lock, and again when its write was refused because another writer changed a record
    it read (`StoreError.RACED`), up to `DECISION_RUNS` runs: each run reads what the writers before it left, so the caller
    is answered as the decision stands after them. The last run's failure, if any, is returned."""
    var failure = Optional[StoreError]()
    for attempt in range(DECISION_RUNS):
        failure = Optional[StoreError]()
        try:
            _ = store.records.lock()
            body.run(store)
        except e:
            failure = Optional[StoreError](e^)
        if not failure or not failure.value().raced() or attempt == DECISION_RUNS - 1:
            break
        debug[
            "another writer changed a record this decision read: again",
            "hostkeeper_enrollment.store_core",
        ](Field("run", ArgStr(String(attempt + 1))))
    return failure^
