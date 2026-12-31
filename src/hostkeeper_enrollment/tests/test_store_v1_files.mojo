# =============================================================================
# test_store_v1_files.mojo -- the store's records across releases: the checked-in
# schema-1 files, a field a later release adds, a newer schema, a record with no
# schema or in a state this release does not know, the numbers of the states, and
# the exact text of every error.
# =============================================================================
#
# The port of crates/hostkeeper-enrollment/tests/files.rs (`a_store_file_written_by_
# this_release_reads_in_the_next`, `the_store_refuses_a_newer_schema_and_ignores_
# unknown_fields`, `a_file_without_schema_or_with_an_unknown_deny_state_is_refused`),
# the one test of src/enroll/rows.rs (`the_states_carry_the_proto_numbers`), tests/units.rs
# (`every_error_says_what_failed`, the store, post, approve, issue, poll and sign half) and
# tests/store.rs (`every_refusal_names_its_token`). The five files under
# `fixtures/v1/` (one message each, encoded by prost at schema 1 and checked in) are
# decoded with komira's `decode_proto`, re-encoded (they must come back with every field and value, komira's encoder adding only
# fields at their defaults, which prost leaves out),
# written into `MemoryRecords` as the records the next release finds, and read through
# `EnrollmentStore`; the CSR they were made for gives the request id. A "file" is a
# record: "a file with an extra field" is the same bytes with a field appended, which
# the decoder skips; "newer schema" and "no schema" are the first byte after the tag
# changed to 2 and to 0, as in the Rust test.
#
# Not ported, by reason:
# - files.rs `a_file_without_schema...`: the Rust test appends `0xff 0xff` to `serial.pb`
#   and expects a `Corrupt` store failure from the read. A record is decoded before the
#   store sees it (in the Postgres store by `PgRecords`, whose test is `test_pg_records_
#   errors.mojo`), so the store over `MemoryRecords` cannot hold an undecodable one; the
#   test asserts that the bytes do not decode, which is what the Postgres test relies on.
# - files.rs `an_inconsistent_store_file_is_refused`, `a_host_whose_request_is_missing_is_
#   refused_at_deny` and `a_host_file_of_the_release_before_takes_its_first_heartbeat` are
#   in test_store_approve_2.mojo (they need an approved request, not the fixtures).
# - units.rs `every_error_says_what_failed`: the `CaError` rows (H7's test_issue.mojo and
#   test_ca_key.mojo hold them), the `FileStat`, the `Raced` text (test_records_raced.mojo
#   holds it) and `IssueError::Sign(EmptyValidity).token() == None` (the Mojo `IssueError`
#   has no token for a signing failure; its text is asserted).
# - rows.rs: Rust `Debug` text of the states; the Mojo `state_name` is that text.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import decode_proto, encode_proto

from hostkeeper_enrollment.issue import Ca, SignError
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.names import HostId, KeyHash
from hostkeeper_enrollment.profile import ProfileError, check_request
from hostkeeper_enrollment.record_key import Record, Seen
from hostkeeper_enrollment.rows import is_waiting, view_of_request
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_enrollment.store_errors import (
    ApproveError,
    IssueError,
    MacNonceRefusal,
    PollError,
    PostError,
    RejectError,
    StoreError as EnrollStoreError,
)
from hostkeeper_enrollment.store_issue import issue
from hostkeeper_enrollment.store_post import allocate_serial
from hostkeeper_enrollment.testing import (
    NOW,
    SettableClock,
    claims,
    fixture_ca,
    host_id,
)
from hostkeeper_enrollment_store.store import (
    Claims,
    Deny,
    DenyState,
    Host,
    Issued,
    Request,
    RequestState,
    SerialCounter,
)

comptime Store = EnrollmentStore[MemoryRecords]

# A field number no message of schema 1 uses (99, varint, value 1).
comptime UNKNOWN_FIELD_0 = UInt8(0x98)
comptime UNKNOWN_FIELD_1 = UInt8(0x06)
comptime UNKNOWN_FIELD_2 = UInt8(0x01)

comptime PLAIN = 0
comptime EXTENDED = 1
comptime NEWER = 2
comptime NO_SCHEMA = 3


def _read(name: String) raises -> List[UInt8]:
    with open(String("fixtures/v1/") + name, "r") as f:
        return f.read_bytes()


def _edited(bytes: List[UInt8], mode: Int) raises -> List[UInt8]:
    """`bytes` as the next release finds them: a field it adds appended, or the schema (field 1, `08 01`) changed."""
    var out = bytes.copy()
    if mode == EXTENDED:
        out.append(UNKNOWN_FIELD_0)
        out.append(UNKNOWN_FIELD_1)
        out.append(UNKNOWN_FIELD_2)
    elif mode == NEWER or mode == NO_SCHEMA:
        if out[0] != 0x08 or out[1] != 0x01:
            raise Error("a fixture does not begin with schema 1")
        out[1] = UInt8(2) if mode == NEWER else UInt8(0)
    return out^


def _fixture_id() raises -> KeyHash:
    """The request id of the fixtures: the SHA-256 of the fixture CSR's key."""
    var csr = _read("p256-csr.der")
    return check_request(Span(csr)).key().key_hash()


def _fixture_records(mode: Int, skip_issued: Bool = False) raises -> MemoryRecords:
    """Records holding each fixture, passed through `mode`."""
    var records = MemoryRecords()
    var writes = List[Record]()
    writes.append(Record.of_request(decode_proto[Request](_edited(_read("request.pb"), mode))))
    if not skip_issued:
        writes.append(Record.of_issued(decode_proto[Issued](_edited(_read("issued.pb"), mode))))
    writes.append(
        Record.of_host(host_id("web-1"), decode_proto[Host](_edited(_read("host.pb"), mode)))
    )
    writes.append(
        Record.of_deny(host_id("old-1"), decode_proto[Deny](_edited(_read("deny.pb"), mode)))
    )
    writes.append(Record.of_serial(decode_proto[SerialCounter](_edited(_read("serial.pb"), mode))))
    records.commit(List[Seen](), writes)
    return records^


def _store(records: MemoryRecords) -> Store:
    return Store(records.copy())


def _expected_claims() -> Claims:
    var out = claims("fixture-machine")
    out.dmi_serial = "SN-1"
    out.dmi_product_uuid = "00000000-0000-4000-8000-000000000001"
    out.addresses.append("192.0.2.10")
    # The release that wrote the fixtures had no BMC claim: it reads as none.
    return out^


def _is_host(held: Optional[HostId], text: String) -> Bool:
    if not held:
        return False
    return held.value().as_str() == text


# What each fixture holds, read through the store.
def _assert_fixtures_read(mut store: Store, ca: Ca[SettableClock]) raises:
    var id = _fixture_id()
    var held = store.request(id, NOW)
    assert_true(Bool(held))
    var view = held.take()
    assert_equal(view.state, "issued")
    assert_equal(encode_proto(view.claims), encode_proto(_expected_claims()))
    assert_equal(view.image, "hostkeeper-image-1")
    assert_equal(view.posted_unix, UInt64(1_800_000_000))
    assert_equal(view.round, UInt32(0))
    assert_false(view.renewal_of)
    assert_true(_is_host(view.host_id, "web-1"))
    var issued = issue(store, ca, id)
    assert_equal(issued.certificate_der, List[UInt8](String("fixture certificate bytes").as_bytes()))
    assert_equal(issued.serial, UInt64(2))
    assert_equal(issued.not_after, UInt64(1_800_604_800))
    assert_equal(issued.round, UInt32(0))
    assert_equal(issued.host_id.as_str(), "web-1")
    var web = host_id("web-1")
    assert_true(store.is_duplicate(web, NOW))
    assert_true(store.renewal_allowed(web, id))
    var old = host_id("old-1")
    assert_true(store.is_denied(old))
    assert_true(store.is_retiring(old))
    assert_equal(allocate_serial(store), UInt64(3))
    assert_equal(len(store.pending(NOW)), 0)


def _varint(bytes: List[UInt8], mut at: Int) -> Optional[UInt64]:
    """The varint at `at` (advanced past it), or none when the bytes end inside it or it runs past ten bytes."""
    var value: UInt64 = 0
    var shift: UInt64 = 0
    while at < len(bytes) and shift < 70:
        var byte = bytes[at]
        at += 1
        value |= UInt64(byte & 0x7F) << shift
        if byte < 0x80:
            return value
        shift += 7
    return None


def _put_varint(mut out: List[UInt8], value: UInt64):
    var rest = value
    while rest >= 0x80:
        out.append(UInt8(rest & 0x7F) | 0x80)
        rest >>= 7
    out.append(UInt8(rest))


def _without_defaults(bytes: List[UInt8]) -> Optional[List[UInt8]]:
    """`bytes` read as protobuf wire records and written again without the records that hold a default (a varint 0, a
    fixed field of zeros, an empty length-delimited field); a length-delimited payload that itself reads as records is
    treated the same way, so a nested message compares like the outer one. None when `bytes` is not a sequence of wire
    records (a string or a byte field's contents, kept as they are by the caller)."""
    var out = List[UInt8]()
    var at = 0
    while at < len(bytes):
        var key = _varint(bytes, at)
        if not key or key.value() >> 3 == 0:
            return None
        var wire = key.value() & 7
        var start = at
        if wire == 0:
            var value = _varint(bytes, at)
            if not value:
                return None
            if value.value() != 0:
                _put_varint(out, key.value())
                out.extend(bytes[start:at])
        elif wire == 1 or wire == 5:
            var width = 8 if wire == 1 else 4
            if at + width > len(bytes):
                return None
            at += width
            var zero = True
            for k in range(start, at):
                if bytes[k] != 0:
                    zero = False
            if not zero:
                _put_varint(out, key.value())
                out.extend(bytes[start:at])
        elif wire == 2:
            var length = _varint(bytes, at)
            if not length or UInt64(len(bytes) - at) < length.value():
                return None
            var end = at + Int(length.value())
            var payload = List[UInt8](bytes[at:end])
            at = end
            if len(payload) == 0:
                continue
            var nested = _without_defaults(payload)
            if nested and len(nested.value()) > 0:
                payload = nested.value().copy()
            _put_varint(out, key.value())
            _put_varint(out, UInt64(len(payload)))
            out.extend(payload^)
        else:
            return None
    return out^


def _assert_same_fields(bytes: List[UInt8], once: List[UInt8], again: List[UInt8]) raises:
    """`once` is what `bytes` decodes to, encoded; `again` is `once` decoded and encoded. komira's binary encoder writes a
    field at its default (an empty string, a zero) that the Rust writer leaves out, so `once` is compared with `bytes`
    without those records: every field of the file is written back with its value, in its place, and nothing else is
    added; and the encoding is stable."""
    var written = _without_defaults(bytes)
    var read = _without_defaults(once)
    assert_true(Bool(written), "the file is protobuf wire records")
    assert_true(Bool(read), "the re-encoding is protobuf wire records")
    assert_equal(read.value(), written.value(), "every field comes back with its value")
    assert_equal(again, once)


def _request_error(mut store: Store, id: KeyHash) raises -> EnrollStoreError:
    var caught = Optional[EnrollStoreError]()
    try:
        _ = store.request(id, NOW)
    except e:
        caught = Optional[EnrollStoreError](e^)
    if not caught:
        raise Error("the request was read")
    return caught.take()


def _issue_error(mut store: Store, ca: Ca[SettableClock], id: KeyHash) raises -> EnrollStoreError:
    var caught = Optional[IssueError]()
    try:
        _ = issue(store, ca, id)
    except e:
        caught = Optional[IssueError](e^)
    if not caught:
        raise Error("a certificate was issued")
    var err = caught.take()
    if err.kind != IssueError.STORE:
        raise Error(String("not a store failure: ") + String(err))
    return err.store.take()


def _host_error(mut store: Store, host: String) raises -> EnrollStoreError:
    var caught = Optional[EnrollStoreError]()
    try:
        _ = store.is_duplicate(host_id(host), NOW)
    except e:
        caught = Optional[EnrollStoreError](e^)
    if not caught:
        raise Error("the host was read")
    return caught.take()


def _deny_error(mut store: Store, host: String) raises -> EnrollStoreError:
    var caught = Optional[EnrollStoreError]()
    try:
        _ = store.is_denied(host_id(host))
    except e:
        caught = Optional[EnrollStoreError](e^)
    if not caught:
        raise Error("the deny row was read")
    return caught.take()


def _serial_error(mut store: Store) raises -> EnrollStoreError:
    var caught = Optional[EnrollStoreError]()
    try:
        _ = allocate_serial(store)
    except e:
        caught = Optional[EnrollStoreError](e^)
    if not caught:
        raise Error("a serial was taken")
    return caught.take()


# Proves: a file of each message written as schema 1 by the release before (checked in,
# encoded independently of this package's encoder) decodes and re-encodes with every field
# and value (and only defaults added), and is read back field by field through the store: the issued request with its
# claims (a release before the BMC claim reads it as none), image, post time, round and
# host id, the certificate bytes with serial 2 and its end, the duplicate mark of the
# host, its key allowed to renew, the retiring deny row, the next serial 3 and an empty
# pending list.
# Catches: a change to a store message that the next release cannot read.
def test_a_store_file_written_by_this_release_reads_in_the_next() raises:
    var bytes = _read("request.pb")
    var once_Request = encode_proto(decode_proto[Request](bytes.copy()))
    _assert_same_fields(bytes, once_Request, encode_proto(decode_proto[Request](once_Request.copy())))
    bytes = _read("issued.pb")
    var once_Issued = encode_proto(decode_proto[Issued](bytes.copy()))
    _assert_same_fields(bytes, once_Issued, encode_proto(decode_proto[Issued](once_Issued.copy())))
    bytes = _read("host.pb")
    var once_Host = encode_proto(decode_proto[Host](bytes.copy()))
    _assert_same_fields(bytes, once_Host, encode_proto(decode_proto[Host](once_Host.copy())))
    bytes = _read("deny.pb")
    var once_Deny = encode_proto(decode_proto[Deny](bytes.copy()))
    _assert_same_fields(bytes, once_Deny, encode_proto(decode_proto[Deny](once_Deny.copy())))
    bytes = _read("serial.pb")
    var once_SerialCounter = encode_proto(decode_proto[SerialCounter](bytes.copy()))
    _assert_same_fields(bytes, once_SerialCounter, encode_proto(decode_proto[SerialCounter](once_SerialCounter.copy())))
    # The request names the id of the fixture CSR's key.
    assert_equal(decode_proto[Request](_read("request.pb")).request_id, _fixture_id().as_bytes())
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var store = _store(_fixture_records(PLAIN))
    _assert_fixtures_read(store, ca)


# Proves: the same files with a field no message of schema 1 has appended are read as
# they were (the field is ignored); the same files at schema 2 are refused by every
# read of them with `{place} has schema 2; this release reads schema 1` naming the
# record read (the request, the host, the deny row, the serial counter, and the
# certificate record in an issuance), and a certificate record of schema 2 beside a
# request this release reads is refused too.
# Catches: a reader that reads a file of a newer schema as if it knew it, or that
# refuses a file only because it carries a field added later.
def test_the_store_refuses_a_newer_schema_and_ignores_unknown_fields() raises:
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var extended = _store(_fixture_records(EXTENDED))
    _assert_fixtures_read(extended, ca)

    var newer = _store(_fixture_records(NEWER))
    var id = _fixture_id()
    var refusals = List[EnrollStoreError]()
    var places = List[String]()
    refusals.append(_request_error(newer, id))
    places.append("memory/requests/" + id.to_hex())
    refusals.append(_issue_error(newer, ca, id))
    places.append("memory/requests/" + id.to_hex())
    refusals.append(_host_error(newer, "web-1"))
    places.append("memory/hosts/web-1")
    refusals.append(_deny_error(newer, "old-1"))
    places.append("memory/deny/old-1")
    refusals.append(_serial_error(newer))
    places.append("memory/serial")
    for i in range(len(refusals)):
        assert_equal(refusals[i].kind, EnrollStoreError.NEWER_SCHEMA, places[i])
        assert_equal(refusals[i].number, UInt64(2), places[i])
        assert_equal(
            String(refusals[i]),
            places[i] + " has schema 2; this release reads schema 1",
        )

    # An issued record of a newer schema, beside a request this release reads.
    var records = _fixture_records(PLAIN, skip_issued=True)
    var later = decode_proto[Issued](_edited(_read("issued.pb"), NEWER))
    var writes = List[Record]()
    writes.append(Record.of_issued(later^))
    records.commit(List[Seen](), writes)
    var issued_only = _store(records)
    var refused = _issue_error(issued_only, ca, id)
    assert_equal(refused.kind, EnrollStoreError.NEWER_SCHEMA)
    assert_equal(
        String(refused),
        "memory/issued/" + id.to_hex() + " has schema 2; this release reads schema 1",
    )


# Proves: a record with no schema (field 1 absent or 0) is refused by every read of it
# (`{place} is not a store file this release reads: the file has no schema`), a deny
# row in the state 0, 4 or 99 is refused `holds state N, which this release does not
# know` and never read as a state, and the fixture serial followed by two 0xff bytes is
# not a message at all.
# Catches: a reader that accepts a record with no schema, or a deny row in a state it
# does not know, instead of refusing it.
def test_a_file_without_schema_or_with_an_unknown_deny_state_is_refused() raises:
    var store = _store(_fixture_records(NO_SCHEMA))
    var id = _fixture_id()
    var refusals = List[EnrollStoreError]()
    var places = List[String]()
    refusals.append(_request_error(store, id))
    places.append("memory/requests/" + id.to_hex())
    refusals.append(_host_error(store, "web-1"))
    places.append("memory/hosts/web-1")
    refusals.append(_deny_error(store, "old-1"))
    places.append("memory/deny/old-1")
    refusals.append(_serial_error(store))
    places.append("memory/serial")
    for i in range(len(refusals)):
        assert_equal(refusals[i].kind, EnrollStoreError.CORRUPT, places[i])
        assert_equal(
            String(refusals[i]),
            places[i] + " is not a store file this release reads: the file has no schema",
        )

    var states = List[Int]()
    states.append(0)
    states.append(4)
    states.append(99)
    for i in range(len(states)):
        var row = decode_proto[Deny](_read("deny.pb"))
        row.state = DenyState(states[i])
        var writes = List[Record]()
        writes.append(Record.of_deny(host_id("old-1"), row^))
        var records = _fixture_records(PLAIN)
        records.commit(List[Seen](), writes)
        var held = _store(records)
        var refused = _deny_error(held, "old-1")
        assert_equal(refused.kind, EnrollStoreError.UNKNOWN_STATE, String(states[i]))
        assert_equal(
            String(refused),
            "memory/deny/old-1 holds state "
            + String(states[i])
            + ", which this release does not know",
        )

    var not_protobuf = _read("serial.pb")
    not_protobuf.append(0xFF)
    not_protobuf.append(0xFF)
    var undecoded = False
    try:
        _ = decode_proto[SerialCounter](not_protobuf^)
    except e:
        undecoded = True
    assert_true(undecoded)


# Proves: the request state numbers the store writes are the proto's (pending 1,
# duplicate claim 2, approved 3, issued 4, denied 5) and read back as the states
# `pending`, `duplicate_claim`, `approved`, `issued`, `denied` (named `Pending`,
# `DuplicateClaim`, `Approved`, `Issued`, `Denied` in a refusal's text); 0 and 6 and
# any other number are no state (`expired` is never a number: a waiting request that
# expired keeps its waiting state and sets `expired_unix`, and reads as `expired`);
# a request is waiting in the first two states and no other; the deny state numbers
# are retiring 1, retired 2, cleared 3.
# Catches: the states drifting from the proto's numbers, which would make a record
# written by one release read as another state by the next.
def test_the_states_carry_the_proto_numbers() raises:
    assert_equal(RequestState.REQUEST_STATE_UNSPECIFIED, 0)
    assert_equal(RequestState.REQUEST_STATE_PENDING, 1)
    assert_equal(RequestState.REQUEST_STATE_DUPLICATE_CLAIM, 2)
    assert_equal(RequestState.REQUEST_STATE_APPROVED, 3)
    assert_equal(RequestState.REQUEST_STATE_ISSUED, 4)
    assert_equal(RequestState.REQUEST_STATE_DENIED, 5)
    assert_equal(DenyState.DENY_STATE_UNSPECIFIED, 0)
    assert_equal(DenyState.DENY_STATE_RETIRING, 1)
    assert_equal(DenyState.DENY_STATE_RETIRED, 2)
    assert_equal(DenyState.DENY_STATE_CLEARED, 3)
    var names = List[String]()
    names.append("pending")
    names.append("duplicate_claim")
    names.append("approved")
    names.append("issued")
    names.append("denied")
    var debug = List[String]()
    debug.append("Pending")
    debug.append("DuplicateClaim")
    debug.append("Approved")
    debug.append("Issued")
    debug.append("Denied")
    for n in range(5):
        var request = decode_proto[Request](_read("request.pb"))
        request.state = RequestState(n + 1)
        var view = view_of_request(request, NOW)
        assert_equal(view.state, names[n], String(n + 1))
        assert_equal(view.state_name, debug[n], String(n + 1))
        assert_equal(is_waiting(request), n < 2, String(n + 1))
    var unknown = List[Int]()
    unknown.append(0)
    unknown.append(6)
    unknown.append(9)
    for i in range(len(unknown)):
        var request = decode_proto[Request](_read("request.pb"))
        request.state = RequestState(unknown[i])
        var caught = Optional[EnrollStoreError]()
        try:
            _ = view_of_request(request, NOW)
        except e:
            caught = Optional[EnrollStoreError](e^)
        assert_true(Bool(caught), String(unknown[i]))
        assert_equal(caught.value().kind, EnrollStoreError.UNKNOWN_STATE)
        assert_equal(caught.value().number, UInt64(unknown[i]))
    # Expired is held as a waiting state with `expired_unix` set, never as a number of its own.
    var expired = decode_proto[Request](_read("request.pb"))
    expired.state = RequestState(RequestState.REQUEST_STATE_PENDING)
    expired.expired_unix = 1_800_000_100
    var shown = view_of_request(expired, NOW)
    assert_equal(shown.state, "expired")
    assert_equal(shown.state_name, "Expired")
    var issued_but_marked = decode_proto[Request](_read("request.pb"))
    issued_but_marked.expired_unix = 1_800_000_100
    assert_equal(view_of_request(issued_but_marked, NOW).state, "issued")


# Proves: every error says what failed, word for word: the store's (cannot use, not a
# store file this release reads, has schema N, holds state N, no host was approved,
# a record whose key does not parse), posting's, approval's (each refusal), issuing's,
# polling's, rejecting's and the CA's signing refusal that issuing passes on; and a
# refusal's text begins with its token while a store failure's token is `store_failed`.
# Catches: an error message that does not say what failed, or that names the wrong
# token.
def test_every_error_says_what_failed() raises:
    var path = String("dir/x.pb")
    assert_equal(String(EnrollStoreError.io(path, "disk")), "cannot use dir/x.pb: disk")
    assert_equal(
        String(EnrollStoreError.corrupt(path, "r")),
        "dir/x.pb is not a store file this release reads: r",
    )
    assert_equal(
        String(EnrollStoreError.newer_schema(path, 3)),
        "dir/x.pb has schema 3; this release reads schema 1",
    )
    assert_equal(
        String(EnrollStoreError.unknown_state(path, 7)),
        "dir/x.pb holds state 7, which this release does not know",
    )
    assert_equal(
        String(EnrollStoreError.unkeyed("request")),
        "a request record whose key does not parse is not kept",
    )
    var unknown = EnrollStoreError.no_host("web-1")
    assert_equal(String(unknown), "no host web-1 was approved")
    assert_false(unknown.raced())
    assert_false(EnrollStoreError.io(path, "disk").raced())

    assert_equal(String(PostError.of_store(unknown.copy())), "no host web-1 was approved")
    assert_equal(
        String(PostError.of_profile(ProfileError.key_not_p256())),
        "key_not_p256: the key is not an uncompressed ECDSA P-256 key",
    )
    assert_equal(
        String(PostError.renewal_not_allowed()),
        "renewal_not_allowed: the host does not exist, is denied, or holds another key",
    )
    assert_equal(String(PostError.pending_full()), "pending_full: the pending queue is full")

    assert_equal(
        String(ApproveError.unknown_request()), "unknown_request: no request has this id"
    )
    assert_equal(
        String(ApproveError.key_mismatch()),
        "key_mismatch: the key hash is not the request's",
    )
    assert_equal(
        String(ApproveError.not_pending("Issued")), "not_pending: the request is Issued"
    )
    assert_equal(
        String(ApproveError.host_id_taken()), "host_id_taken: another key holds this host id"
    )
    assert_equal(String(ApproveError.denied()), "denied: the host id is denied")
    assert_equal(
        String(ApproveError.renewal_of_other_host()),
        "renewal_of_other_host: the request renews another host id",
    )
    assert_equal(
        String(ApproveError.duplicate_claim()),
        "duplicate_claim: the request is a duplicate claim and replace was not asked for",
    )
    assert_equal(
        String(ApproveError.host_group_differs("web", "db")),
        "host_group_differs: the host is in host group web, not db",
    )
    assert_equal(String(ApproveError.of_store(unknown.copy())), "no host web-1 was approved")
    assert_equal(
        String(ApproveError.of_nonce(MacNonceRefusal(MacNonceRefusal.UNKNOWN))),
        "nonce_unknown: no nonce of this hash was issued",
    )

    assert_equal(
        String(IssueError.unknown_request()), "unknown_request: no request has this id"
    )
    assert_equal(
        String(IssueError.not_approved("Pending")), "the request is Pending, not approved"
    )
    assert_equal(String(IssueError.denied()), "denied: the host is denied")
    assert_equal(
        String(IssueError.of_sign(SignError.signing("s"))), "signing failed: s"
    )
    assert_equal(String(IssueError.of_store(unknown.copy())), "no host web-1 was approved")

    assert_equal(
        String(PollError.unknown_request()), "unknown_request: no request has this id"
    )
    assert_equal(
        String(PollError.bad_signature()),
        "bad_signature: the signature does not verify under the request's key",
    )
    assert_equal(String(PollError.of_store(unknown.copy())), "no host web-1 was approved")

    assert_equal(
        String(RejectError.unknown_request()), "unknown_request: no request has this id"
    )
    assert_equal(
        String(RejectError.not_pending("Issued")), "not_pending: the request is Issued"
    )
    assert_equal(String(RejectError.of_store(unknown.copy())), "no host web-1 was approved")

    assert_equal(
        String(SignError.clock_out_of_range(1)),
        "the clock reads 1, whose validity window does not fit a certificate",
    )
    assert_equal(String(SignError.bad_dns_name("x")), '"x" is not a DNS name the CA signs')


# Proves: every refusal's text starts with its token (and a colon), the token of a
# store failure inside a post, approval or poll is `store_failed` (never one of the
# refusal tokens), and a refusal that raced is told by `raced()` alone.
# Catches: a refusal whose message does not start with its token, a failure of the
# store being given a refusal token, and a store failure that does not say it raced.
def test_every_refusal_names_its_token() raises:
    var refusals = List[ApproveError]()
    refusals.append(ApproveError.denied())
    refusals.append(ApproveError.host_id_taken())
    refusals.append(ApproveError.not_pending("Issued"))
    refusals.append(ApproveError.unknown_request())
    refusals.append(ApproveError.key_mismatch())
    refusals.append(ApproveError.renewal_of_other_host())
    refusals.append(ApproveError.duplicate_claim())
    refusals.append(ApproveError.host_group_differs("web", "db"))
    var tokens = List[String]()
    tokens.append("denied")
    tokens.append("host_id_taken")
    tokens.append("not_pending")
    tokens.append("unknown_request")
    tokens.append("key_mismatch")
    tokens.append("renewal_of_other_host")
    tokens.append("duplicate_claim")
    tokens.append("host_group_differs")
    for i in range(len(refusals)):
        assert_equal(refusals[i].token(), tokens[i])
        assert_true(String(refusals[i]).startswith(tokens[i] + ": "), tokens[i])
        assert_false(refusals[i].raced())
    assert_equal(String(refusals[0]), "denied: the host id is denied")
    assert_equal(String(refusals[1]), "host_id_taken: another key holds this host id")
    assert_equal(String(refusals[2]), "not_pending: the request is Issued")
    var held = EnrollStoreError.no_host("web-1")
    assert_equal(ApproveError.of_store(held.copy()).token(), "store_failed")
    assert_equal(PostError.of_store(held.copy()).token(), "store_failed")
    assert_equal(PollError.of_store(held.copy()).token(), "store_failed")
    assert_equal(
        String(PostError.renewal_not_allowed()),
        "renewal_not_allowed: the host does not exist, is denied, or holds another key",
    )
    assert_equal(PostError.renewal_not_allowed().token(), "renewal_not_allowed")
    assert_equal(PostError.pending_full().token(), "pending_full")
    assert_false(ApproveError.of_store(held.copy()).raced())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
