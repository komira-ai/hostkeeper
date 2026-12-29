# =============================================================================
# inventory_match.mojo -- the match of a pending enrollment request against the host inventory.
# =============================================================================
#
# The port of the parts of crates/hostkeeper-coordinator/src/inventory.rs and inventory_window.rs that enrollment calls
# (design 5.7, **The match**), over hostkeeper_coordinator_store's `InventoryRecord` and `RecordUse` (step H8 named them
# "service logic over enrollment claims"): `InventoryRecord::group`, `macs`, `matches`, `matches_exactly`, `describe`
# and `state_at` (free functions here, the record being the store's), `InventoryMatch`, `match_claims`, `contests`,
# `RecordIndex` (`new`, `matching`, `matched`), `show_match` and `mark_used`.
#
# Differences from the Rust:
# - The methods of `InventoryRecord` are free functions taking the record; its MACs are the one-spelling texts the record
#   holds (`macs` answers texts, not `MacAddress`es, which the Rust iterates as `&str`).
# - `InventoryMatch` is a struct of a kind (`NONE`, `MATCHED`, `AMBIGUOUS`), the records found (one for `MATCHED`, every
#   candidate in the order of the inventory for `AMBIGUOUS`) and whether a matched record matches exactly; the Rust enum
#   borrows the record, which a Mojo return cannot, so it holds a copy. `host_ids` is the Rust `Ambiguous(ids)`.
# - `RecordIndex` holds a copy of the records. The contested requests are a list of `Contested` (the request id and the ids
#   of the others, both as the 64 hex digits and sorted), in the order of the request ids, where the Rust holds a
#   `BTreeMap<KeyHash, BTreeSet<KeyHash>>`.
# - `show_match` reads the claims from the proto request's claims, as the Rust does, and fills in the proto fields; its
#   `by_group` is the Rust's.
# - `mark_used` is the pure function over the records (the Rust `mark_used(&mut [InventoryRecord], ..)`); the port's
#   `mark_used` (ops.mojo) calls it.
# - Not ported: `RecordIndex::enrolled` and `enrolled_as`, `show_inventory`, `record_proto` and the other operator
#   calls of inventory.rs, which are `Hosts.List` and `Enrollment.ListRecords` (step H11), and `RecordWindow` and the
#   record's operator calls (`OpenRecord`, `AddRecord`, ...: step H11).
# =============================================================================

from hostkeeper_coordinator_store.inventory import InventoryRecord, RecordUse
from hostkeeper_enrollment.names import MacAddress
from hostkeeper_enrollment.records import Records
from hostkeeper_enrollment.rows import RequestView
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_enrollment.store_errors import StoreError as EnrollStoreError
from hostkeeper_enrollment_store.store import Claims
from hostkeeper_proto.agent import Claims as AgentClaims
from hostkeeper_proto.enrollment import InventoryMatch as ProtoMatch, PendingEnrollment, RecordState


def group(record: InventoryRecord) -> String:
    """The host group the record names: its `host_group`, or else its role, read as a group's name (a record added before
    groups names one only so); empty when it names neither."""
    if record.host_group == "":
        return record.role.copy()
    return record.host_group.copy()


def macs(record: InventoryRecord) -> List[String]:
    """Every MAC the record holds: its data MACs and its BMC MAC."""
    var out = record.data_macs.copy()
    if record.bmc_mac != "":
        out.append(record.bmc_mac.copy())
    return out^


def _ascii_lower(text: String) -> String:
    """`text` with the ASCII capitals written small, as `eq_ignore_ascii_case` reads it."""
    var out = String()
    for c in text.codepoints():
        var cp = Int(c.to_u32())
        if cp >= 65 and cp <= 90:
            out += chr(cp + 32)
        else:
            out += chr(cp)
    return out^


def _spelled(text: String) -> Optional[String]:
    """`text` as a MAC in its one spelling, none when it is no MAC."""
    try:
        return Optional[String](String(MacAddress.parse(text)))
    except:
        return Optional[String]()


struct _Claimed(Movable):
    """What a request claims, read for the match: its data MACs in their one spelling, without repeats, and its BMC MAC when
    it reads as a MAC."""

    var data: List[String]
    var bmc: Optional[String]

    def __init__(out self, claims: Claims):
        self.data = List[String]()
        for i in range(len(claims.addresses)):
            var spelled = _spelled(claims.addresses[i])
            if spelled:
                var one = spelled.take()
                if not (one in self.data):
                    self.data.append(one^)
        self.bmc = _spelled(claims.bmc_mac)


def _matches(record: InventoryRecord, claims: Claims, claimed: _Claimed) -> Bool:
    if claims.mac_serial != "":
        return record.serial != "" and _ascii_lower(record.serial) == _ascii_lower(claims.mac_serial)
    var shares_data_mac = False
    for i in range(len(record.data_macs)):
        if record.data_macs[i] in claimed.data:
            shares_data_mac = True
            break
    # A field the record leaves out does not constrain the match.
    var bmc_agrees = record.bmc_mac == "" or (not claimed.bmc) or claimed.bmc.value() == record.bmc_mac
    return shares_data_mac and bmc_agrees


def matches(record: InventoryRecord, claims: Claims) -> Bool:
    """Whether the record matches a request that claims `claims`: by serial for a Mac (the claimed Mac serial, letters
    compared without case); otherwise by one of its data MACs among the claimed addresses, with no claimed BMC MAC other
    than its own (a record with no BMC MAC accepts any)."""
    return _matches(record, claims, _Claimed(claims))


def matches_exactly(record: InventoryRecord, claims: Claims) -> Bool:
    """Whether the record matches a request that claims `claims` exactly, which is what the coordinator approves by: a Mac by
    its serial (`matches`); otherwise by one of the data MACs (`matches`) and, when the record holds a BMC MAC, the claim of
    that BMC MAC (a request that claims none does not match a record that holds one, which `matches` accepts)."""
    var claimed = _Claimed(claims)
    var bmc_claimed = record.bmc_mac == "" or (Bool(claimed.bmc) and claimed.bmc.value() == record.bmc_mac)
    return _matches(record, claims, claimed) and (claims.mac_serial != "" or bmc_claimed)


def describe(record: InventoryRecord) -> String:
    """A line for the audit: what the record holds, the notes left out."""
    var parts = List[String]()
    if record.host_group != "":
        parts.append(String("group ") + record.host_group)
    elif record.role != "":
        parts.append(String("role ") + record.role)
    if len(record.data_macs) > 0:
        parts.append(String("data ") + String(" ").join(record.data_macs))
    if record.bmc_mac != "":
        parts.append(String("bmc ") + record.bmc_mac)
    if record.serial != "":
        parts.append(String("serial ") + record.serial)
    if record.approve_until_unix > 0:
        parts.append(String("approve until ") + String(record.approve_until_unix))
    if record.platform:
        parts.append(String("platform ") + record.platform.value().as_str())
    return String("; ").join(parts)


def state_at(record: InventoryRecord, now: UInt64) -> RecordState:
    """Where the record's window stands at `now`: used, else open while `now` is before its end, else closed."""
    if record.used:
        return RecordState(RecordState.RECORD_STATE_USED)
    if now < record.approve_until_unix:
        return RecordState(RecordState.RECORD_STATE_OPEN)
    return RecordState(RecordState.RECORD_STATE_CLOSED)


def mark_used(mut records: List[InventoryRecord], host_id: String, request_id: String, at_unix: UInt64) -> Bool:
    """Marks the record of `host_id` used by the approval of `request_id` at `at_unix`; a record that is gone or already used
    is left as it is. Whether a record was marked."""
    for i in range(len(records)):
        if records[i].host_id == host_id and not records[i].used:
            records[i].used = Optional[RecordUse](RecordUse(request_id, at_unix))
            return True
    return False


def _sorted(mut items: List[String]):
    """Puts `items` in byte order."""
    for i in range(1, len(items)):
        var j = i
        while j > 0 and items[j] < items[j - 1]:
            var held = items[j].copy()
            items[j] = items[j - 1].copy()
            items[j - 1] = held^
            j -= 1


struct InventoryMatch(Copyable, Movable):
    """How a pending request matches the records."""

    comptime NONE: UInt8 = 0
    """No record matches."""
    comptime MATCHED: UInt8 = 1
    """Exactly one record matches: `records` holds it."""
    comptime AMBIGUOUS: UInt8 = 2
    """More than one record matches: `records` holds them in the order of the inventory; none is chosen."""

    var kind: UInt8
    var records: List[InventoryRecord]
    var exact: Bool
    """For `MATCHED`: whether the record matches exactly (`matches_exactly`)."""

    def __init__(out self, kind: UInt8, var records: List[InventoryRecord], exact: Bool):
        self.kind = kind
        self.records = records^
        self.exact = exact

    def host_ids(self) -> List[String]:
        """The host ids of the records found, sorted (the Rust `Ambiguous(ids)`)."""
        var ids = List[String]()
        for i in range(len(self.records)):
            ids.append(self.records[i].host_id.copy())
        _sorted(ids)
        return ids^


def match_claims(records: List[InventoryRecord], claims: Claims) -> InventoryMatch:
    """The match of a request claiming `claims` against `records` (design 5.7, **The match**)."""
    var claimed = _Claimed(claims)
    var found = List[InventoryRecord]()
    for i in range(len(records)):
        if _matches(records[i], claims, claimed):
            found.append(records[i].copy())
    if len(found) == 0:
        return InventoryMatch(InventoryMatch.NONE, found^, False)
    if len(found) == 1:
        var exact = matches_exactly(found[0], claims)
        return InventoryMatch(InventoryMatch.MATCHED, found^, exact)
    return InventoryMatch(InventoryMatch.AMBIGUOUS, found^, False)


def _mac_key(mac: String) -> String:
    return String("mac ") + mac


def _serial_key(serial: String) -> String:
    return String("serial ") + _ascii_lower(serial)


struct RecordIndex(Movable):
    """The records, by the data MACs and the serials that pick them out."""

    var _records: List[InventoryRecord]
    var _by_key: Dict[String, List[Int]]
    """`mac <MAC>` and `serial <serial, lower case>`: the places of the records that hold it."""

    def __init__(out self, records: List[InventoryRecord]):
        self._records = records.copy()
        self._by_key = Dict[String, List[Int]]()
        for at in range(len(records)):
            var keys = List[String]()
            for i in range(len(records[at].data_macs)):
                keys.append(_mac_key(records[at].data_macs[i]))
            if records[at].serial != "":
                keys.append(_serial_key(records[at].serial))
            for i in range(len(keys)):
                var held = self._by_key.get(keys[i])
                var places = List[Int]()
                if held:
                    places = held.take()
                places.append(at)
                self._by_key[keys[i]] = places^

    def matching(self, claims: Claims) -> List[Int]:
        """Every record a request claiming `claims` matches, as `match_claims` matches them, as their places in the records,
        in order. A record that matches holds the claimed Mac serial or one of the claimed data MACs, so only those records
        are compared."""
        var claimed = _Claimed(claims)
        var keys = List[String]()
        if claims.mac_serial == "":
            for i in range(len(claimed.data)):
                keys.append(_mac_key(claimed.data[i]))
        else:
            keys.append(_serial_key(claims.mac_serial))
        var candidates = List[Int]()
        for i in range(len(keys)):
            var held = self._by_key.get(keys[i])
            if held:
                var places = held.take()
                for j in range(len(places)):
                    if not (places[j] in candidates):
                        candidates.append(places[j])
        for i in range(1, len(candidates)):
            var j = i
            while j > 0 and candidates[j] < candidates[j - 1]:
                var held_place = candidates[j]
                candidates[j] = candidates[j - 1]
                candidates[j - 1] = held_place
                j -= 1
        var out = List[Int]()
        for i in range(len(candidates)):
            if _matches(self._records[candidates[i]], claims, claimed):
                out.append(candidates[i])
        return out^

    def matched(self, claims: Claims) -> Optional[InventoryRecord]:
        """The one record a request claiming `claims` matches, as `match_claims` matches it; none when none or several do."""
        var places = self.matching(claims)
        if len(places) == 1:
            return Optional[InventoryRecord](self._records[places[0]].copy())
        return Optional[InventoryRecord]()


struct Contested(Copyable, Movable):
    """A pending request that matches a record another pending request matches, with the others."""

    var request_id: String
    """The request, as 64 hex digits."""
    var others: List[String]
    """The requests that contest it, as 64 hex digits, sorted."""

    def __init__(out self, var request_id: String, var others: List[String]):
        self.request_id = request_id^
        self.others = others^


def contests(pending: List[RequestView], records: List[InventoryRecord]) -> List[Contested]:
    """The contested requests among `pending` (network-install design section 7): for each request that matches a record
    another of them matches, the ids of those others, sorted. A request that shares no matching record with another is left
    out. Records are matched as `match_claims` matches them, so a request that matches several records contests the requests
    of each. In the order of the request ids."""
    var index = RecordIndex(records)
    var touched = List[Int]()
    var by_record = Dict[Int, List[String]]()
    for v in range(len(pending)):
        var places = index.matching(pending[v].claims)
        for p in range(len(places)):
            var at = places[p]
            var held = by_record.get(at)
            var ids = List[String]()
            if held:
                ids = held.take()
            else:
                touched.append(at)
            ids.append(pending[v].request_id.to_hex())
            by_record[at] = ids^
    var ids_of = List[String]()
    var others_of = Dict[String, List[String]]()
    for t in range(len(touched)):
        var held = by_record.get(touched[t])
        if not held:
            continue
        var ids = held.take()
        if len(ids) <= 1:
            continue
        for i in range(len(ids)):
            var current = others_of.get(ids[i])
            var others = List[String]()
            if current:
                others = current.take()
            else:
                ids_of.append(ids[i].copy())
            for j in range(len(ids)):
                if ids[j] != ids[i] and not (ids[j] in others):
                    others.append(ids[j].copy())
            others_of[ids[i]] = others^
    _sorted(ids_of)
    var out = List[Contested]()
    for i in range(len(ids_of)):
        var held_others = others_of.get(ids_of[i])
        var others = held_others.take()
        _sorted(others)
        out.append(Contested(ids_of[i].copy(), others^))
    return out^


def contests_in[R: Records](mut store: EnrollmentStore[R], records: List[InventoryRecord], now: UInt64) raises EnrollStoreError -> List[Contested]:
    """The contested pending requests of `store` by `records` (`Enrollment::contests`): every pending request is read, whatever
    page a list shows; with no record, none is read and none is contested."""
    if len(records) == 0:
        return List[Contested]()
    var pending = store.pending(now)
    return contests(pending, records)


def is_contested(contested: List[Contested], request_id: String) -> Bool:
    """Whether `request_id` (64 hex digits) is one of the contested requests."""
    for i in range(len(contested)):
        if contested[i].request_id == request_id:
            return True
    return False


def _claims_of(claims: AgentClaims) -> Claims:
    """What the request claimed, as the store spells it."""
    return Claims(
        claims.machine_id.copy(),
        claims.dmi_serial.copy(),
        claims.product_uuid.copy(),
        claims.addresses.copy(),
        claims.mac_serial.copy(),
        claims.platform_uuid.copy(),
        claims.bmc_mac.copy(),
    )


def show_match(mut pending: PendingEnrollment, records: List[InventoryRecord], now: UInt64, by_group: Bool):
    """Fills in how the pending request `pending` matches `records`: the one record's host id, role, serial, BMC MAC and where
    its window stands at `now`, every candidate of an ambiguous match, or unmatched. `by_group` from a coordinator that holds
    host groups: the record's group is its `record_host_group` and its `record_role`."""
    var claims = Claims(String(), String(), String(), List[String](), String(), String(), String())
    if pending.claims:
        claims = _claims_of(pending.claims.value())
    var found = match_claims(records, claims)
    if found.kind == InventoryMatch.MATCHED:
        var record = found.records[0].copy()
        pending.inventory_match = ProtoMatch(ProtoMatch.INVENTORY_MATCH_MATCHED)
        pending.record_host_id = record.host_id.copy()
        if by_group:
            pending.record_role = group(record)
            pending.record_host_group = group(record)
        else:
            pending.record_role = record.role.copy()
        pending.record_serial = record.serial.copy()
        pending.record_bmc_mac = record.bmc_mac.copy()
        pending.record_state = state_at(record, now)
        pending.record_approve_until_unix = record.approve_until_unix
    elif found.kind == InventoryMatch.NONE:
        pending.inventory_match = ProtoMatch(ProtoMatch.INVENTORY_MATCH_UNMATCHED)
    else:
        pending.inventory_match = ProtoMatch(ProtoMatch.INVENTORY_MATCH_AMBIGUOUS)
        pending.candidate_host_ids = found.host_ids()
