# =============================================================================
# inventory_match.mojo -- the host inventory's records and how a request or an enrolled host matches them.
# =============================================================================
#
# The port of the logic of crates/hostkeeper-coordinator/src/inventory.rs over `InventoryRecord` (the data and its serde form are
# the store's, inventory.mojo of hostkeeper_coordinator_store): the group a record names, the MACs it holds, whether it matches the
# claims of a request (`matches`) and exactly (`matches_exactly`), the line the audit says of it (`describe`), where its approval
# window stands (`state_at`, of inventory_window.rs), `match_claims` (the one record, none, or several), `RecordIndex` (the same
# match for an enrolled host, looking only at the records that share a data MAC or the serial with its claims), `refused_beside`
# (what keeps a record from joining the others), `is_serial`, `valid_notes` and `mark_used` (inventory_window.rs).
#
# Not here: `contests` and `show_match`, which read the pending requests of the enrollment store (step H10).
#
# Differences from the Rust: a record is named by its place in a list where the Rust holds a reference (`RecordIndex.matched`
# answers that place); the ordered maps and sets of the index are keyed lists.
# =============================================================================

from hostkeeper_coordinator_store.inventory import InventoryRecord, RecordUse
from hostkeeper_coordinator_store.ordered import OrderedMap, key_less

from hostkeeper_proto.enrollment import EnrollmentRefusal, RecordState

from hostkeeper_coordinator_groups.claims import Claims
from hostkeeper_coordinator_groups.seams import EnrolledHost

comptime MAX_RECORDS: Int = 10_000
"""The most records the ops file keeps."""

comptime MAX_DATA_MACS: Int = 16
"""The most data MACs one record holds."""

comptime MAX_PAGE: Int = 256
"""The most records one page answers: a `limit` of 0, or one above this, is this."""

comptime MAX_NOTES: Int = 256
"""The longest notes a record holds, in bytes."""

comptime MAX_SERIAL: Int = 64
"""The longest serial a record holds."""


def record_group(record: InventoryRecord) -> String:
    """The host group the record names: its `host_group`, or else its role, read as a group's name (a record added before groups
    names one only so); empty when it names neither."""
    if record.host_group == "":
        return record.role.copy()
    return record.host_group.copy()


def record_macs(record: InventoryRecord) -> List[String]:
    """Every MAC the record holds: its data MACs and its BMC MAC."""
    var out = record.data_macs.copy()
    if record.bmc_mac != "":
        out.append(record.bmc_mac.copy())
    return out^


def _equal_ignoring_case(a: String, b: String) -> Bool:
    return a.lower() == b.lower()


def record_matches(record: InventoryRecord, claims: Claims) -> Bool:
    """Whether the record matches a request that claims `claims`: by serial for a Mac (the claimed Mac serial, letters compared
    without case); otherwise by one of its data MACs among the claimed addresses, with no claimed BMC MAC other than its own (a
    record with no BMC MAC accepts any)."""
    if claims.mac_serial != "":
        return record.serial != "" and _equal_ignoring_case(record.serial, claims.mac_serial)
    var claimed = claims.data_macs()
    var shares = False
    for i in range(len(record.data_macs)):
        for j in range(len(claimed)):
            if claimed[j] == record.data_macs[i]:
                shares = True
    # A field the record leaves out does not constrain the match.
    var bmc = claims.bmc()
    var agrees = record.bmc_mac == "" or not bmc or bmc.value() == record.bmc_mac
    return shares and agrees


def matches_exactly(record: InventoryRecord, claims: Claims) -> Bool:
    """Whether the record matches a request that claims `claims` exactly, which is what the coordinator approves by: a Mac by its
    serial; otherwise by one of the data MACs and, when the record holds a BMC MAC, the claim of that BMC MAC (a request that
    claims none does not match a record that holds one, which `record_matches` accepts)."""
    var bmc = claims.bmc()
    var claimed = record.bmc_mac == "" or (Bool(bmc) and bmc.value() == record.bmc_mac)
    return record_matches(record, claims) and (claims.mac_serial != "" or claimed)


def describe(record: InventoryRecord) -> String:
    """A line for the audit: what the record holds, the notes left out."""
    var parts = List[String]()
    if record.host_group != "":
        parts.append(String("group ", record.host_group))
    elif record.role != "":
        parts.append(String("role ", record.role))
    if len(record.data_macs) > 0:
        var joined = String()
        for i in range(len(record.data_macs)):
            if i > 0:
                joined += " "
            joined += record.data_macs[i]
        parts.append(String("data ", joined))
    if record.bmc_mac != "":
        parts.append(String("bmc ", record.bmc_mac))
    if record.serial != "":
        parts.append(String("serial ", record.serial))
    if record.approve_until_unix > 0:
        parts.append(String("approve until ", record.approve_until_unix))
    if record.platform:
        parts.append(String("platform ", record.platform.value().as_str()))
    var out = String()
    for i in range(len(parts)):
        if i > 0:
            out += "; "
        out += parts[i]
    return out^


def state_at(record: InventoryRecord, now: UInt64) -> RecordState:
    """Where the record's window stands at `now`: used, else open while `now` is before its end, else closed."""
    if record.used:
        return RecordState(RecordState.RECORD_STATE_USED)
    if now < record.approve_until_unix:
        return RecordState(RecordState.RECORD_STATE_OPEN)
    return RecordState(RecordState.RECORD_STATE_CLOSED)


struct InventoryMatch(Copyable, Movable):
    """How a pending request matches the records."""

    comptime MATCHED: Int = 0
    """Exactly one record matches: `at` is its place."""
    comptime UNMATCHED: Int = 1
    """No record matches."""
    comptime AMBIGUOUS: Int = 2
    """More than one record matches: their host ids, sorted, are `ids`. None is chosen."""

    var kind: Int
    var at: Int
    var ids: List[String]

    def __init__(out self, kind: Int, at: Int, var ids: List[String]):
        self.kind = kind
        self.at = at
        self.ids = ids^


def match_claims(claims: Claims, records: List[InventoryRecord]) -> InventoryMatch:
    """The match of a request claiming `claims` against `records` (design 5.7, **The match**)."""
    var found = List[Int]()
    for i in range(len(records)):
        if record_matches(records[i], claims):
            found.append(i)
    if len(found) == 0:
        return InventoryMatch(InventoryMatch.UNMATCHED, -1, List[String]())
    if len(found) == 1:
        return InventoryMatch(InventoryMatch.MATCHED, found[0], List[String]())
    var ids = List[String]()
    for i in range(len(found)):
        ids.append(records[found[i]].host_id.copy())
    return InventoryMatch(InventoryMatch.AMBIGUOUS, -1, sorted_texts(ids^))


def sorted_texts(var texts: List[String]) -> List[String]:
    """`texts` in the order of their bytes, repeats kept."""
    for i in range(1, len(texts)):
        var held = texts[i].copy()
        var j = i
        while j > 0 and texts[j - 1] > held:
            texts[j] = texts[j - 1].copy()
            j -= 1
        texts[j] = held^
    return texts^


def _mac_key(mac: String) -> String:
    return String("mac ", mac)


def _serial_key(serial: String) -> String:
    return String("serial ", serial.lower())


struct RecordIndex(Copyable, Movable):
    """The records, by the data MACs and the serials that pick them out."""

    var records: List[InventoryRecord]
    var by_key: OrderedMap[List[Int]]
    """`mac <MAC>` and `serial <serial, lower case>`: the places of the records that hold it."""

    def __init__(out self, records: List[InventoryRecord]):
        """The index of `records`."""
        self.records = records.copy()
        self.by_key = OrderedMap[List[Int]]()
        for at in range(len(records)):
            var keys = List[String]()
            for i in range(len(records[at].data_macs)):
                keys.append(_mac_key(records[at].data_macs[i]))
            if records[at].serial != "":
                keys.append(_serial_key(records[at].serial))
            for i in range(len(keys)):
                var places = self.by_key.get(keys[i]).or_else(List[Int]())
                places.append(at)
                _ = self.by_key.insert(keys[i], places^)

    def matching(self, claims: Claims) -> List[Int]:
        """Every record a request claiming `claims` matches, as `match_claims` matches them, as their places in the records, in
        order. A record that matches holds the claimed Mac serial or one of the claimed data MACs, so only those are compared."""
        var keys = List[String]()
        if claims.mac_serial == "":
            var macs = claims.data_macs()
            for i in range(len(macs)):
                keys.append(_mac_key(macs[i]))
        else:
            keys.append(_serial_key(claims.mac_serial))
        var candidates = List[Int]()
        for i in range(len(keys)):
            var places = self.by_key.get(keys[i])
            if places:
                for j in range(len(places.value())):
                    var at = places.value()[j]
                    var seen = False
                    for k in range(len(candidates)):
                        if candidates[k] == at:
                            seen = True
                    if not seen:
                        candidates.append(at)
        for i in range(1, len(candidates)):
            var held = candidates[i]
            var j = i
            while j > 0 and candidates[j - 1] > held:
                candidates[j] = candidates[j - 1]
                j -= 1
            candidates[j] = held
        var out = List[Int]()
        for i in range(len(candidates)):
            if record_matches(self.records[candidates[i]], claims):
                out.append(candidates[i])
        return out^

    def matched(self, claims: Claims) -> Optional[Int]:
        """The place of the one record a request claiming `claims` matches, as `match_claims` matches it; none when none or
        several do."""
        var found = self.matching(claims)
        if len(found) == 1:
            return Optional[Int](found[0])
        return Optional[Int]()

    def enrolled(self, hosts: List[EnrolledHost]) -> List[String]:
        """The host ids of the records one of `hosts` is enrolled against, in order."""
        var found = self.enrolled_as(hosts)
        return found.keys()

    def enrolled_as(self, hosts: List[EnrolledHost]) -> OrderedMap[String]:
        """The records one of `hosts` is enrolled against, each by its host id with the host id of the host enrolled against it
        (the first by host id when several are)."""
        var ids = List[String]()
        for i in range(len(hosts)):
            ids.append(hosts[i].node_id.copy())
        ids = sorted_texts(ids^)
        var found = OrderedMap[String]()
        for i in range(len(ids)):
            for j in range(len(hosts)):
                if hosts[j].node_id != ids[i]:
                    continue
                var at = self.matched(hosts[j].claims)
                if at and not found.contains(self.records[at.value()].host_id):
                    _ = found.insert(self.records[at.value()].host_id, ids[i].copy())
        return found^


def is_serial(text: String) -> Bool:
    """Whether `text` is a serial a record may hold: 1 to 64 of `A-Za-z0-9._-`."""
    var bytes = text.as_bytes()
    if len(bytes) < 1 or len(bytes) > MAX_SERIAL:
        return False
    for i in range(len(bytes)):
        var b = Int(bytes[i])
        var alnum = (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122)
        if not (alnum or b == 46 or b == 95 or b == 45):
            return False
    return True


def _is_control_at(text: String, at: Int) -> Bool:
    """Whether the byte of `text` at `at` starts a control character (Unicode category Cc)."""
    var bytes = text.as_bytes()
    var c = Int(bytes[at])
    if c < 0x20 or c == 0x7F:
        return True
    return c == 0xC2 and at + 1 < len(bytes) and Int(bytes[at + 1]) >= 0x80 and Int(bytes[at + 1]) <= 0x9F


def valid_notes(text: String) -> Optional[String]:
    """The notes `text` trimmed, if they are notes: 1 to 256 bytes, line breaks (a new line) allowed and no other control
    character. A caller passes text that is not empty once trimmed."""
    var trimmed = String(text.strip())
    var count = len(trimmed.as_bytes())
    if count > MAX_NOTES:
        return Optional[String]()
    for i in range(count):
        if Int(trimmed.as_bytes()[i]) != 10 and _is_control_at(trimmed, i):
            return Optional[String]()
    return Optional[String](trimmed^)


def refused_beside(records: List[InventoryRecord], record: InventoryRecord) -> Int:
    """Why `record` may not join `records`, if it may not, as the number of the refusal: `record_exists` when one holds its host
    id, `record_conflict` when one holds one of its MACs or its serial (letters compared without case), `capacity` when they are
    `MAX_RECORDS`; 0 when it may."""
    for i in range(len(records)):
        if records[i].host_id == record.host_id:
            return EnrollmentRefusal.ENROLLMENT_REFUSAL_RECORD_EXISTS
    var new_macs = record_macs(record)
    for i in range(len(records)):
        var held = record_macs(records[i])
        for j in range(len(held)):
            for k in range(len(new_macs)):
                if held[j] == new_macs[k]:
                    return EnrollmentRefusal.ENROLLMENT_REFUSAL_RECORD_CONFLICT
    if record.serial != "":
        for i in range(len(records)):
            if _equal_ignoring_case(records[i].serial, record.serial):
                return EnrollmentRefusal.ENROLLMENT_REFUSAL_RECORD_CONFLICT
    if len(records) >= MAX_RECORDS:
        return EnrollmentRefusal.ENROLLMENT_REFUSAL_CAPACITY
    return 0


def insert_sorted(mut records: List[InventoryRecord], var record: InventoryRecord):
    """Puts `record` among `records`, kept by host id, after the records whose host id sorts before its own."""
    var at = 0
    while at < len(records) and key_less(records[at].host_id, record.host_id):
        at += 1
    records.insert(at, record^)


def mark_used(mut records: List[InventoryRecord], host_id: String, request_id: String, at_unix: UInt64):
    """Marks the record of `host_id` used by the approval of `request_id` at `at_unix`; a record that is gone or already used is
    left as it is."""
    for i in range(len(records)):
        if records[i].host_id == host_id and not records[i].used:
            records[i].used = Optional[RecordUse](RecordUse(request_id.copy(), at_unix))
            return
