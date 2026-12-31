# =============================================================================
# test_serve_inventory.mojo -- the read of the coordinator: the snapshot of its lists, every page of each, with the token, over
# TLS that trusts the coordinator's CA alone; and every way a read fails.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve/tests/inventory.rs (a_snapshot_keeps_what_the_answer_set_needs,
# a_record_that_does_not_parse_fails_the_read, the_endpoint_is_an_https_authority_and_nothing_more,
# every_page_of_each_list_is_read_with_the_token, a_refused_call_or_an_unparsable_answer_fails_the_read,
# a_list_that_never_ends_is_refused, no_answer_or_another_ca_fails_the_read,
# a_records_platform_is_read_and_one_that_is_not_installable_is_kept_by_host_id), and the Mojo-only checks of the error texts
# and of the endpoint reader, and of a CA that is not UTF-8.
#
# Where this differs from the Rust: komira's gRPC server hands a handler no request header, so the fake coordinator counts
# the calls and records the page tokens, and the bearer token is asserted on what the client sends each call with
# (`Coordinator.authorization` and `call_options`). The TLS fixtures are staged under tls/ from komira's http_core.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from async_rt.reactor.socket_setup import bind_inet, close_fd, getsockname_port, inet_loopback_be, socket_tcp_nonblocking

from hostkeeper_enrollment.names import MacAddress
from hostkeeper_proto.agent import Platform as ProtoPlatform
from hostkeeper_proto.enrollment import InventoryRecord, PendingEnrollment
from hostkeeper_proto.enrollment import HostHeld, RecordState
from hostkeeper_pxe_seed.inputs import LinuxPlatform
from hostkeeper_wire import HostId, RoleName

from hostkeeper_pxe.serve_fake import (
    Coordinator as FakeCoordinator,
    Fake,
    inventory_record as record,
    other_pki,
    pending_request as pending,
    pki,
)
from hostkeeper_pxe.serve_inventory import (
    ConnectError,
    Coordinator,
    MAX_PAGES,
    Pending,
    ReadError,
    Record,
    Snapshot,
    code_name,
    parse_endpoint,
)

comptime TOKEN = "operator-token-0123456789abcdef-0123456789"
comptime LIST_RECORDS = "Enrollment.ListRecords"


def no_macs() -> List[String]:
    return List[String]()


def macs(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item)
    return out^


def reading_client(endpoint: String, ca: String) raises ReadError -> Coordinator:
    """The client of `endpoint` for a test of a read: a refusal to make it is the read's `Unavailable`."""
    try:
        return Coordinator.new(endpoint, List[UInt8](ca.as_bytes()), TOKEN)
    except e:
        raise ReadError.call(String("a client"), 0, String(e))


def read(endpoint: String, ca: String) raises ReadError -> Snapshot:
    """The snapshot `endpoint` answers, read with the CA `ca`."""
    return reading_client(endpoint, ca).snapshot()


def new_client(endpoint: String, ca: String) raises ConnectError -> Coordinator:
    return Coordinator.new(endpoint, List[UInt8](ca.as_bytes()), TOKEN)


def test_a_snapshot_keeps_what_the_answer_set_needs() raises:
    """Proves that a snapshot keeps each record's host id, role (none when empty), MACs, enrolled mark, `host_held` and window
    state (a value this release does not know reads as `UNSPECIFIED`), with no platform (the fixture states none); and, for
    each pending request, the host ids of the records it matches: the candidates of AMBIGUOUS, then the one of MATCHED.
    Catches a pending request whose candidate records are forgotten, and a role read as `""`."""
    var with_role = record("r-1", macs("02:00:00:00:00:01"), True)
    with_role.role = "storage"
    var ambiguous = pending("req-2", "")
    ambiguous.candidate_host_ids = macs("a-1", "b-1")
    var future = record("f-1", no_macs(), False)
    future.host_held = HostHeld(99)
    # A state this release does not know reads as not said.
    future.state = RecordState(99)
    var records = List[InventoryRecord]()
    records.append(with_role^)
    records.append(record("m-1", no_macs(), False))
    records.append(future^)
    var requests = List[PendingEnrollment]()
    requests.append(pending("req-1", "r-1"))
    requests.append(ambiguous^)
    var snapshot = Snapshot.of(records, requests)
    assert_equal(len(snapshot.records), 3)
    var first = snapshot.records[0].copy()
    assert_true(first.host_id == HostId.parse("r-1"))
    assert_true(Bool(first.role) and first.role.value() == RoleName.parse("storage"))
    assert_equal(len(first.data_macs), 1)
    assert_true(first.data_macs[0] == MacAddress.parse("02:00:00:00:00:01"))
    assert_true(first.enrolled)
    assert_equal(first.host_held, HostHeld.HOST_HELD_APPROVED)
    assert_equal(first.state, RecordState.RECORD_STATE_OPEN)
    assert_false(Bool(first.platform))
    var second = snapshot.records[1].copy()
    assert_true(second.host_id == HostId.parse("m-1"))
    assert_false(Bool(second.role))
    assert_equal(len(second.data_macs), 0)
    assert_false(second.enrolled)
    assert_equal(second.host_held, HostHeld.HOST_HELD_NONE)
    assert_equal(second.state, RecordState.RECORD_STATE_OPEN)
    # A `host_held` this release does not know says nothing: the record is left out.
    var third = snapshot.records[2].copy()
    assert_true(third.host_id == HostId.parse("f-1"))
    assert_equal(third.host_held, HostHeld.HOST_HELD_UNSPECIFIED)
    assert_equal(third.state, RecordState.RECORD_STATE_UNSPECIFIED)
    assert_equal(len(snapshot.not_installable), 0)
    assert_equal(len(snapshot.pending), 2)
    assert_true(snapshot.pending[0] == Pending("req-1", macs("r-1")))
    assert_true(snapshot.pending[1] == Pending("req-2", macs("a-1", "b-1")))


def test_a_record_that_does_not_parse_fails_the_read() raises:
    """Proves that a record whose host id, role or a data MAC is not one fails the whole read, naming it. Catches a malformed
    answer read as a smaller inventory, which could leave an enrolled host's record out of the checks."""
    var bad_id = record("Not An Id!", no_macs(), False)
    var bad_role = record("r-1", no_macs(), False)
    bad_role.role = "Not A Role!"
    var bad_mac = record("r-2", macs("zz"), False)
    var cases = List[InventoryRecord]()
    cases.append(bad_id^)
    cases.append(bad_role^)
    cases.append(bad_mac^)
    var whats = macs(
        "the record host id \"Not An Id!\" is not a host id",
        "the record r-1 names the role \"Not A Role!\", which is not a role",
        "the record r-2 holds \"zz\", which is not a MAC",
    )
    for i in range(3):
        var records = List[InventoryRecord]()
        records.append(cases[i].copy())
        var failed = False
        try:
            _ = Snapshot.of(records, List[PendingEnrollment]())
        except refused:
            failed = True
            assert_true(refused == ReadError.unparsable(LIST_RECORDS, whats[i]))
            assert_equal(String(refused), String("Enrollment.ListRecords: ", whats[i]))
        assert_true(failed, whats[i])


def test_the_endpoint_is_an_https_authority_and_nothing_more() raises:
    """Proves that `--coordinator` must be `https://<host>[:<port>]` and nothing more, that a token that cannot be a header is
    refused, and that a well-formed endpoint (an IP address or a name, with or without a port) makes a client without
    connecting. Catches a plain-HTTP coordinator that would carry the operator token in clear, and a path or a user that
    would be silently dropped."""
    var ca = pki().ca
    for endpoint in macs(
        "http://127.0.0.1:1",
        "https://127.0.0.1:1/v1",
        "https://user@127.0.0.1:1",
        "https://127.0.0.1:1?x=1",
        "not a url",
        "127.0.0.1:1",
    ):
        var refused = False
        try:
            _ = new_client(endpoint, ca)
        except e:
            refused = e == ConnectError.bad_endpoint(endpoint)
        assert_true(refused, endpoint)
    assert_equal(
        String(ConnectError.bad_endpoint("http://c.example")),
        "--coordinator \"http://c.example\" is not https://<host>[:<port>]",
    )
    for endpoint in macs("https://127.0.0.1:8443", "https://coordinator.example", "https://[::1]:8443"):
        _ = new_client(endpoint, ca)
    var bad_token = False
    try:
        _ = Coordinator.new("https://127.0.0.1:1", List[UInt8](ca.as_bytes()), "a\ntoken")
    except e:
        bad_token = e == ConnectError.tls("https://127.0.0.1:1", "the token cannot be sent as a header")
    assert_true(bad_token)


def test_a_ca_that_is_not_utf8_is_refused_by_the_client() raises:
    """Proves that a client given a CA whose bytes are not UTF-8 is refused with the TLS error naming the endpoint, before any
    connection. Catches CA bytes taken as text without a check, which reach the TLS layer as a string that is not one."""
    var not_text: List[UInt8] = [UInt8(0x2D), UInt8(0x2D), UInt8(0xFF), UInt8(0xFE), UInt8(0x0A)]
    var why = String()
    try:
        _ = Coordinator.new("https://127.0.0.1:1", not_text, TOKEN)
    except e:
        why = String(e)
    assert_equal(why, "--coordinator https://127.0.0.1:1: the CA is not UTF-8")


def test_every_page_of_each_list_is_read_with_the_token() raises:
    """Proves that every page of each of the two lists is read, in order, each call with the token as `Bearer <token>`: the
    records, then the pending requests. `Hosts.List` is not called (the fake serves no `Hosts`, so a call of it would fail
    the read). Catches an inventory read that stops at its first page (a record past it would escape the enrolled check) and
    calls sent without the operator token."""
    var keys = pki()
    var fake = Fake()
    var records = List[InventoryRecord]()
    records.append(record("a-1", macs("02:00:00:00:00:01"), False))
    records.append(record("b-1", macs("02:00:00:00:00:02"), False))
    records.append(record("c-1", macs("02:00:00:00:00:03"), False))
    fake.set_records(records^)
    var requests = List[PendingEnrollment]()
    requests.append(pending("req-1", "a-1"))
    requests.append(pending("req-2", "b-1"))
    fake.set_pending(requests^)
    fake.set_page(1)
    var coordinator = FakeCoordinator.start(keys, fake.copy())
    var snapshot = read(coordinator.endpoint(), keys.ca)
    assert_equal(len(snapshot.records), 3)
    assert_equal(String(snapshot.records[0].host_id), "a-1")
    assert_equal(String(snapshot.records[1].host_id), "b-1")
    assert_equal(String(snapshot.records[2].host_id), "c-1")
    assert_equal(len(snapshot.pending), 2)
    assert_equal(snapshot.pending[0].request_id, "req-1")
    assert_equal(snapshot.pending[1].request_id, "req-2")
    var tokens = fake.tokens()
    var expected = macs("", "1", "2", "", "1")
    assert_equal(len(tokens), len(expected))
    for i in range(len(expected)):
        assert_equal(tokens[i], expected[i])
    assert_equal(fake.calls(), 5)
    var client = new_client(coordinator.endpoint(), keys.ca)
    assert_equal(client.authorization(), String("Bearer ", TOKEN))
    var options = client.call_options()
    assert_true(options.has_deadline())
    assert_equal(options.raw_metadata.count(), 1)
    coordinator.alive()


def test_a_refused_call_or_an_unparsable_answer_fails_the_read() raises:
    """Proves that a call the coordinator refuses fails the read with the call's name, code and message, and nothing after it
    is called, and that an answer that does not parse fails it too. Catches a refused token read as an empty inventory that
    is then answered from."""
    var keys = pki()
    var fake = Fake()
    fake.set_refuse(16, "unauthorized")
    var coordinator = FakeCoordinator.start(keys, fake.copy())
    var failed = False
    try:
        _ = reading_client(coordinator.endpoint(), keys.ca).snapshot()
    except refused:
        failed = True
        assert_true(refused == ReadError.call(LIST_RECORDS, 16, "unauthorized"))
        assert_equal(String(refused), "Enrollment.ListRecords: Unauthenticated: unauthorized")
    assert_true(failed)
    assert_equal(len(fake.tokens()), 1)
    fake.set_refuse(-1, "")
    var records = List[InventoryRecord]()
    records.append(record("r-1", macs("not-a-mac"), False))
    fake.set_records(records^)
    var unparsable = False
    try:
        _ = reading_client(coordinator.endpoint(), keys.ca).snapshot()
    except refused:
        unparsable = refused == ReadError.unparsable(
            LIST_RECORDS, "the record r-1 holds \"not-a-mac\", which is not a MAC"
        )
    assert_true(unparsable)
    coordinator.alive()


def test_a_list_that_never_ends_is_refused() raises:
    """Proves that a list whose pages never end is refused after `MAX_PAGES` pages, naming it. Catches a read that loops for
    ever on a coordinator whose page tokens never end."""
    var keys = pki()
    var fake = Fake()
    fake.set_endless(True)
    var coordinator = FakeCoordinator.start(keys, fake.copy())
    var failed = False
    try:
        _ = reading_client(coordinator.endpoint(), keys.ca).snapshot()
    except refused:
        failed = True
        assert_true(refused == ReadError.too_many_pages(LIST_RECORDS))
        assert_equal(String(refused), String("Enrollment.ListRecords: no last page within ", MAX_PAGES, " pages"))
    assert_true(failed)
    assert_equal(len(fake.tokens()), MAX_PAGES)
    coordinator.alive()


def a_closed_port() raises -> Int:
    """A port of the loopback address that nothing listens on."""
    var fd = socket_tcp_nonblocking()
    bind_inet(fd, inet_loopback_be(), UInt16(0))
    var port = Int(getsockname_port(fd))
    close_fd(fd)
    return port


def test_no_answer_or_another_ca_fails_the_read() raises:
    """Proves that a coordinator that does not listen, and one whose certificate another CA signed, fail the read at its first
    call, `Unavailable`, and that the second is never sent a call. Catches a read that trusts any certificate, which would
    hand the operator token to whoever answers on the address."""
    var keys = pki()
    var closed = False
    var unlistened = String("https://127.0.0.1:", a_closed_port())
    try:
        _ = reading_client(unlistened, keys.ca).snapshot()
    except refused:
        closed = refused.kind == ReadError.CALL and refused.rpc == LIST_RECORDS and refused.code == 14
    assert_true(closed)
    var fake = Fake()
    var coordinator = FakeCoordinator.start(keys, fake.copy())
    var other = other_pki()
    var wrong_ca = False
    try:
        _ = reading_client(coordinator.endpoint(), other.ca).snapshot()
    except refused:
        wrong_ca = refused.kind == ReadError.CALL and refused.rpc == LIST_RECORDS and refused.code == 14
    assert_true(wrong_ca)
    assert_equal(fake.calls(), 0)
    coordinator.alive()


def test_a_records_platform_is_read_and_one_that_is_not_installable_is_kept_by_host_id() raises:
    """Proves that a record's `platform` is read as the platform it names: unspecified as none recorded, the two Linux
    platforms as themselves; that Darwin and a number this release does not know are read as none recorded and kept, with
    the value, by host id, in `not_installable`; and that no record of the list is lost for it, and the read does not fail.
    Catches a Darwin or unknown platform read as a Linux one (installed), and one odd record that fails the read for every
    machine."""
    var values: List[Int] = [
        ProtoPlatform.PLATFORM_UNSPECIFIED,
        ProtoPlatform.PLATFORM_LINUX_X86_64,
        ProtoPlatform.PLATFORM_LINUX_ARM64,
        ProtoPlatform.PLATFORM_DARWIN_ARM64,
        99,
    ]
    var hosts = macs("none-1", "x86-1", "arm-1", "mac-1", "odd-1")
    var records = List[InventoryRecord]()
    for i in range(5):
        var stating = record(hosts[i], no_macs(), False)
        stating.platform = ProtoPlatform(values[i])
        records.append(stating^)
    var snapshot = Snapshot.of(records, List[PendingEnrollment]())
    assert_equal(len(snapshot.records), 5)
    for i in range(5):
        assert_equal(String(snapshot.records[i].host_id), hosts[i])
    assert_false(Bool(snapshot.records[0].platform))
    assert_true(snapshot.records[1].platform.value() == LinuxPlatform.X86_64)
    assert_true(snapshot.records[2].platform.value() == LinuxPlatform.ARM64)
    assert_false(Bool(snapshot.records[3].platform))
    assert_false(Bool(snapshot.records[4].platform))
    assert_equal(len(snapshot.not_installable), 2)
    assert_equal(String(snapshot.not_installable[0].host_id), "mac-1")
    assert_equal(snapshot.not_installable[0].value, 3)
    assert_equal(String(snapshot.not_installable[1].host_id), "odd-1")
    assert_equal(snapshot.not_installable[1].value, 99)


def test_the_endpoint_reader_takes_a_name_an_address_and_an_ipv6_address_in_brackets() raises:
    """Proves what `parse_endpoint` takes: the host and the port of `https://host[:port]` (443 when none), an IPv6 address in
    brackets, and nothing else. Catches an endpoint whose port or host is read from the wrong place."""
    var named = parse_endpoint("https://coordinator.example")
    assert_true(Bool(named))
    assert_equal(named.value().host, "coordinator.example")
    assert_equal(named.value().port, 443)
    var numbered = parse_endpoint("https://127.0.0.1:8443")
    assert_equal(numbered.value().host, "127.0.0.1")
    assert_equal(numbered.value().port, 8443)
    var bracketed = parse_endpoint("https://[::1]:8443")
    assert_equal(bracketed.value().host, "::1")
    assert_equal(bracketed.value().port, 8443)
    assert_false(Bool(parse_endpoint("https://")))
    assert_false(Bool(parse_endpoint("https://host.example:")))
    assert_false(Bool(parse_endpoint("https://host.example:99999")))
    assert_false(Bool(parse_endpoint("https://host.example:80:90")))


def test_each_status_code_is_named_as_tonic_names_it() raises:
    """Proves the name of every gRPC status code a read error writes. Catches a status named by another code."""
    var names = macs(
        "Ok",
        "Cancelled",
        "Unknown",
        "InvalidArgument",
        "DeadlineExceeded",
        "NotFound",
        "AlreadyExists",
        "PermissionDenied",
        "ResourceExhausted",
        "FailedPrecondition",
        "Aborted",
        "OutOfRange",
        "Unimplemented",
        "Internal",
        "Unavailable",
        "DataLoss",
        "Unauthenticated",
    )
    for code in range(len(names)):
        assert_equal(code_name(code), names[code])
    assert_equal(code_name(99), "Unknown")
    assert_equal(String(ReadError.call("Enrollment.List", 14, "gone")), "Enrollment.List: Unavailable: gone")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
