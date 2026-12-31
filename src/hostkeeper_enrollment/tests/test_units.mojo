# =============================================================================
# test_units.mojo -- the small parts the store's own tests do not reach: the DER readers, the rows of a record that holds
# less than the store writes, the order of the bound MACs, the spellings of an IP address, the words of the refusals, how two
# records are told apart, and the in-memory records' handling of a record or a hook that fails.
# =============================================================================
#
# Port of the Rust crate's small private helpers' behaviour (`der` readers of `profile`, the row accessors of `enroll`, the
# `Display` of `IpAddr`), tested here directly because the Mojo port holds them as functions of their own.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_enrollment._der import ecdsa_signature_rs, request_spki
from hostkeeper_enrollment.issue import SignError
from hostkeeper_enrollment.memory_records import Interleave, Interleaving, MemoryRecords
from hostkeeper_enrollment.names import KeyHash, MacAddress
from hostkeeper_enrollment.record_key import MacNonceHash, Record, Seen
from hostkeeper_enrollment.records import SCHEMA
from hostkeeper_enrollment.rows import RequestRow, STATE_PENDING, view_of_request, view_of_request_at
from hostkeeper_enrollment.store_core import EnrollmentStore, canonical_ip, sorted_unique_macs
from hostkeeper_enrollment.store_errors import (
    IssueError,
    PollError,
    REASON_KEY_NOT_ID,
    RejectError,
    StoreError,
)
from hostkeeper_enrollment.store_nonce import issue_mac_nonce
from hostkeeper_enrollment.store_post import renewal_serial
from hostkeeper_enrollment.testing import NOW, HostKey, host_id
from hostkeeper_enrollment_store.store import (
    Approval,
    Claims,
    Host,
    Request,
    RequestState,
    Running,
    SerialCounter,
)

comptime Store = EnrollmentStore[MemoryRecords]


# =============================================================================
# The DER readers.
# =============================================================================


def _der(values: List[Int]) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _rs(values: List[Int]) -> Optional[List[UInt8]]:
    var der = _der(values)
    return ecdsa_signature_rs(Span(der))


# Proves: an ECDSA signature of two short integers reads as r and s each padded with zeros to 32 bytes, and one whose r holds
# 32 bytes with the top bit set (so DER writes a zero in front of it) reads as those 32 bytes.
# Catches: an integer not padded to 32 bytes, or the sign byte of DER kept as a byte of the value.
def test_a_signature_reads_as_its_two_integers_of_32_bytes_each() raises:
    var short = _rs([0x30, 6, 2, 1, 1, 2, 1, 2])
    assert_true(Bool(short))
    assert_equal(len(short.value()), 64)
    for i in range(64):
        var expected = 0
        if i == 31:
            expected = 1
        if i == 63:
            expected = 2
        assert_equal(Int(short.value()[i]), expected, String(i))

    var wide = List[Int]()
    wide.append(0x30)
    wide.append(38)
    wide.append(2)
    wide.append(33)
    wide.append(0)
    wide.append(0x80)
    for _ in range(31):
        wide.append(0x11)
    wide.append(2)
    wide.append(1)
    wide.append(5)
    var read = _rs(wide)
    assert_true(Bool(read))
    assert_equal(len(read.value()), 64)
    assert_equal(Int(read.value()[0]), 0x80)
    assert_equal(Int(read.value()[1]), 0x11)
    assert_equal(Int(read.value()[31]), 0x11)
    assert_equal(Int(read.value()[32]), 0)
    assert_equal(Int(read.value()[63]), 5)


# Proves: a signature that is not `SEQUENCE { INTEGER r, INTEGER s }` of minimal, non-negative integers of at most 32 bytes,
# with nothing after it, reads as none: a set instead of a sequence, a byte after the sequence, a third integer, an r that is not
# an integer, an empty integer, a negative one, one with a needless leading zero, one of 33 bytes, and bytes that are no DER.
# Catches: a signature read that a verifier would take for another one (a padded or negative integer, a trailing member).
def test_a_signature_that_is_not_two_minimal_integers_reads_as_none() raises:
    assert_false(Bool(_rs([0x31, 6, 2, 1, 1, 2, 1, 2])))
    assert_false(Bool(_rs([0x30, 6, 2, 1, 1, 2, 1, 2, 0])))
    assert_false(Bool(_rs([0x30, 9, 2, 1, 1, 2, 1, 2, 2, 1, 3])))
    assert_false(Bool(_rs([0x30, 6, 4, 1, 1, 2, 1, 2])))
    assert_false(Bool(_rs([0x30, 5, 2, 0, 2, 1, 2])))
    assert_false(Bool(_rs([0x30, 6, 2, 1, 0x80, 2, 1, 2])))
    assert_false(Bool(_rs([0x30, 7, 2, 2, 0, 1, 2, 1, 2])))
    var over = List[Int]()
    over.append(0x30)
    over.append(38)
    over.append(2)
    over.append(33)
    over.append(1)
    for _ in range(32):
        over.append(0x22)
    over.append(2)
    over.append(1)
    over.append(5)
    assert_false(Bool(_rs(over)))
    assert_false(Bool(_rs([0x01])))


# Proves: the key of a request is read out of the request as it arrived, and a request that is no DER of that shape has none.
# Catches: a key read from the wrong member of the request, or bytes of garbage taken for a key.
def test_the_key_of_a_request_is_read_out_of_it_and_garbage_has_none() raises:
    var key = HostKey.new()
    var csr = key.pending_csr()
    assert_equal(len(request_spki(Span(csr))), len(key.spki()))
    assert_true(request_spki(Span(csr)) == key.spki())
    var garbage = _der([0x01])
    assert_equal(len(request_spki(Span(garbage))), 0)


# =============================================================================
# The rows of a record that holds less than the store writes.
# =============================================================================


def _request(id: List[UInt8], spki: List[UInt8]) -> Request:
    """A pending request with no claims, no approval and no renewal."""
    return Request(
        schema=UInt32(1),
        request_id=id.copy(),
        csr_der=List[UInt8](),
        claims=Optional[Claims](),
        image=String("image-1"),
        posted_unix=UInt64(1_800_000_000),
        renewal_of=String(),
        state=RequestState(STATE_PENDING),
        approved=Optional[Approval](),
        spki_der=spki.copy(),
        round=UInt32(1),
        serial=UInt64(0),
        mac_nonce_presented=False,
        expired_unix=UInt64(0),
        expired_after_secs=UInt64(0),
    )


# Proves: a request kept with no claims and no approval reads as one that claims nothing (empty machine id and Mac serial,
# empty claims in its view) and was approved as no host.
# Catches: a request record that carries no claims refused or read as claiming something.
def test_a_request_with_no_claims_and_no_approval_claims_nothing() raises:
    var key = HostKey.new()
    var id = key.key_hash()
    var pb = _request(id.as_bytes(), key.spki())
    var row = RequestRow.check(String("memory/requests/x"), pb.copy(), id)
    assert_equal(row.machine_id(), "")
    assert_equal(row.mac_serial(), "")
    assert_false(Bool(row.host_id()))
    assert_false(Bool(row.renewal_of()))
    var view = view_of_request_at(String("memory/requests/x"), pb)
    assert_equal(view.claims.machine_id, "")
    assert_equal(view.claims.mac_serial, "")
    assert_equal(len(view.claims.addresses), 0)
    assert_equal(view.state, "pending")


# Proves: the view of a request whose id is not 32 bytes is refused as corrupt at the place it is kept (the reason names the
# key not being the id's), and as an unkeyed request when the fake reads it.
# Catches: a request with a short id made into a view of an id that names nothing.
def test_the_view_of_a_request_whose_id_is_not_a_key_hash_is_refused() raises:
    var key = HostKey.new()
    var short = List[UInt8]()
    short.append(1)
    short.append(2)
    short.append(3)
    var pb = _request(short, key.spki())
    var corrupt = Optional[StoreError]()
    try:
        _ = view_of_request_at(String("memory/requests/short"), pb)
    except e:
        corrupt = Optional[StoreError](e.copy())
    assert_true(Bool(corrupt))
    assert_equal(
        String(corrupt.value()),
        String("memory/requests/short is not a store file this release reads: ") + String(REASON_KEY_NOT_ID),
    )
    var unkeyed = Optional[StoreError]()
    try:
        _ = view_of_request(pb, NOW)
    except e:
        unkeyed = Optional[StoreError](e.copy())
    assert_true(Bool(unkeyed))
    assert_equal(String(unkeyed.value()), "a request record whose key does not parse is not kept")


# =============================================================================
# The store's small parts.
# =============================================================================


def _mac(text: String) raises -> MacAddress:
    return MacAddress.parse(text)


# Proves: the bound MACs are listed in the order of their octets, each once: a MAC that arrives after a greater one is put
# before it, one that arrives twice is listed once, and MACs that differ in the first or in the last octet only are told
# apart.
# Catches: MACs listed in the order they arrived, a MAC listed twice, and a comparison that stops before the last octet.
def test_the_bound_macs_are_in_octet_order_each_once() raises:
    var macs = List[MacAddress]()
    macs.append(_mac("0c:c4:7a:00:00:30"))
    macs.append(_mac("0c:c4:7a:00:00:10"))
    macs.append(_mac("0c:c4:7a:00:00:30"))
    macs.append(_mac("0c:c4:7a:00:01:00"))
    macs.append(_mac("0b:c4:7a:00:00:ff"))
    macs.append(_mac("0c:c4:7a:00:00:20"))
    var ordered = sorted_unique_macs(macs^)
    assert_equal(len(ordered), 5)
    assert_equal(String(ordered[0]), "0b:c4:7a:00:00:ff")
    assert_equal(String(ordered[1]), "0c:c4:7a:00:00:10")
    assert_equal(String(ordered[2]), "0c:c4:7a:00:00:20")
    assert_equal(String(ordered[3]), "0c:c4:7a:00:00:30")
    assert_equal(String(ordered[4]), "0c:c4:7a:00:01:00")


# Proves: an address is spelled as Rust's `IpAddr` displays it (IPv6 in lower case with the longest run of zero groups written
# `::`, an IPv4-mapped address in dotted form), and a text that is no address (a leading zero, brackets, an empty text, nine
# groups) is none.
# Catches: two spellings of one BMC address compared as two, and a text that is no address taken for one.
def test_an_address_is_spelled_as_rust_displays_it_and_a_non_address_is_none() raises:
    assert_equal(canonical_ip(String("192.0.2.1")).value(), "192.0.2.1")
    assert_equal(canonical_ip(String("2001:DB8:0:0:0:0:0:1")).value(), "2001:db8::1")
    assert_equal(canonical_ip(String("::ffff:192.0.2.1")).value(), "::ffff:192.0.2.1")
    assert_equal(canonical_ip(String("0:0:0:0:0:0:0:0")).value(), "::")
    assert_false(Bool(canonical_ip(String("192.0.02.1"))))
    assert_false(Bool(canonical_ip(String("[::1]"))))
    assert_false(Bool(canonical_ip(String(""))))
    assert_false(Bool(canonical_ip(String("1:2:3:4:5:6:7:8:9"))))


# Proves: a refusal to issue because the CA failed has the token `sign_failed`, one because the store failed `store_failed`, and
# a rejection refused because the store failed has the token `store_failed`.
# Catches: a refusal that names the wrong token to the daemon's operator.
def test_the_tokens_of_a_signing_failure_and_of_a_store_failure() raises:
    var io = StoreError.io(String("memory/lock"), String("gone"))
    assert_equal(IssueError.of_sign(SignError.signing(String("no key"))).token(), "sign_failed")
    assert_equal(IssueError.of_store(io).token(), "store_failed")
    assert_equal(RejectError.of_store(io).token(), "store_failed")


# Proves: a nonce issued, and a serial taken for a renewal, over records that fail are failures of the store naming the
# operation that failed, and write nothing.
# Catches: a failure of the records answered as a nonce issued or as a renewal with no serial.
def test_a_nonce_or_a_renewal_serial_over_records_that_fail_is_a_store_failure() raises:
    var records = MemoryRecords()
    var store = Store(records.copy())
    var nonce = String("records-nonce-0123456789abcdef01")
    var hash = MacNonceHash.of(nonce.as_bytes())
    var refused = Optional[StoreError]()
    records.fail_at(records.count() + 1)
    try:
        _ = issue_mac_nonce(store, hash, String("C02XK1ABJG5J"), Optional[KeyHash](), NOW)
    except e:
        refused = Optional[StoreError](e.copy())
    records.fail_at(0)
    assert_true(Bool(refused))
    assert_equal(String(refused.value()), "cannot use memory/lock: injected failure at operation 1")

    var renewed = String()
    records.fail_at(records.count() + 1)
    try:
        _ = renewal_serial(store, host_id("web-1"), HostKey.new().key_hash())
    except e:
        renewed = String(e)
    records.fail_at(0)
    assert_equal(renewed, "cannot use memory/lock: injected failure at operation 2")


# =============================================================================
# Records.
# =============================================================================


def _host(name: String) -> Host:
    return Host(
        schema=UInt32(1),
        host_id=name.copy(),
        key_hash=List[UInt8](),
        machine_id=String("m-") + name,
        role=String("web"),
        services=List[String](),
        duplicate=False,
        first_heartbeat_unix=Optional[UInt64](),
        first_serving_unix=Optional[UInt64](),
        running=Optional[Running](),
        host_group=String(),
        moving_from=Optional[String](),
        facts_generation=Optional[UInt64](),
    )


# Proves: two records are the same when they are of one kind, under one host id and encode alike; a host record is not the same
# as another host's, as one of another kind, or as one whose host id does not parse (either way round), and a serial counter is
# the same as itself.
# Catches: a commit of a record taken for the one that is kept when it is another host's or another kind's.
def test_two_records_are_the_same_only_when_kind_key_and_encoding_agree() raises:
    var web = Record.of_host_message(_host(String("web-1")))
    assert_true(web.same_as(Record.of_host_message(_host(String("web-1")))))
    assert_false(web.same_as(Record.of_host_message(_host(String("web-2")))))
    assert_false(web.same_as(Record.of_serial(SerialCounter(SCHEMA, UInt64(3)))))
    var unkeyed = Record.of_host_message(_host(String("NOT A HOST ID!")))
    assert_false(web.same_as(unkeyed))
    assert_false(unkeyed.same_as(web))
    var serial = Record.of_serial(SerialCounter(SCHEMA, UInt64(3)))
    assert_true(serial.same_as(Record.of_serial(SerialCounter(SCHEMA, UInt64(3)))))
    assert_false(serial.same_as(Record.of_serial(SerialCounter(SCHEMA, UInt64(4)))))


# Proves: a host mark of a host record whose id does not parse is refused as an unkeyed host and writes nothing.
# Catches: a mark of a host that no record is kept under taken for a write.
def test_a_host_mark_of_a_record_with_no_host_id_is_refused_unkeyed() raises:
    var records = MemoryRecords()
    var refused = Optional[StoreError]()
    try:
        records.set_first_heartbeat(_host(String("NOT A HOST ID!")), UInt64(5))
    except e:
        refused = Optional[StoreError](e.copy())
    assert_true(Bool(refused))
    assert_true(refused.value() == StoreError.unkeyed(String("host")))
    assert_equal(len(records.host_ids()), 0)


struct FailingHook(Interleave, Copyable, Movable):
    """The other writer's write, which fails."""

    def __init__(out self):
        pass

    def run(mut self) raises StoreError:
        raise StoreError.io(String("the other coordinator"), String("failed"))


# Proves: a hook of the interleaving records that fails fails the write it was to run before, with the hook's failure, and is
# spent; the next hook queued runs again (the interleaving is not left running), and the records list their hosts as the records
# under them do.
# Catches: a failed hook that leaves the interleaving running, so that every later hook is skipped without a word.
def test_a_hook_that_fails_fails_the_write_and_leaves_the_interleaving_ready() raises:
    var raced = Interleaving[FailingHook, MemoryRecords](MemoryRecords())
    raced.push(FailingHook())
    raced.push(FailingHook())
    var first = Optional[StoreError]()
    try:
        raced.commit(List[Seen](), List[Record]())
    except e:
        first = Optional[StoreError](e.copy())
    assert_true(Bool(first))
    assert_equal(String(first.value()), "cannot use the other coordinator: failed")
    var second = Optional[StoreError]()
    try:
        raced.commit(List[Seen](), List[Record]())
    except e:
        second = Optional[StoreError](e.copy())
    assert_true(Bool(second))
    raced.commit(List[Seen](), List[Record]())
    assert_equal(len(raced.host_ids()), 0)


# Proves: a host key whose PKCS#8 holds no P-256 scalar cannot sign, and says so.
# Catches: a key with no scalar that signs with the bytes of whatever follows it.
def test_a_host_key_with_no_scalar_cannot_sign() raises:
    var key = HostKey(_pkcs8=List[UInt8]())
    var message = _der([1, 2, 3])
    var said = String()
    try:
        _ = key.sign(Span(message))
    except e:
        said = String(e)
    assert_equal(said, "the key's PKCS#8 holds no P-256 scalar")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
