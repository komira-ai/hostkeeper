# =============================================================================
# test_renew.mojo -- Renew: a new certificate for the host a current certificate of this CA names and the key it certifies, and every
# way a renewal is refused; and the coordinator's own server certificate, kept or made again.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/enrollment/tests/renew.rs, test by test:
#
#   renew_returns_a_new_certificate_for_the_same_host_id                    -> test_renew_returns_a_new_certificate_for_the_same_host_id
#   a_replaced_key_and_a_duplicate_host_cannot_renew                        -> test_a_replaced_key_and_a_duplicate_host_cannot_renew
#   a_short_validity_reaches_the_issued_and_the_renewed_certificate         -> test_a_short_validity_reaches_the_issued_and_the_renewed_certificate
#
# and of the server certificate's tests, through `ServerFile.keep` (bytes in, bytes out: PLAN S6):
#
#   server_renewal.rs the_tick_renews_the_server_certificate_at_two_thirds_of_its_life
#                                                                           -> test_the_server_certificate_is_renewed_at_two_thirds_of_its_life
#   server_renewal.rs a_file_the_tick_cannot_read_is_an_error_and_a_missing_one_is_made_again
#                                                                           -> test_a_missing_or_unreadable_file_is_made_again
#   server_names.rs a_start_makes_the_certificate_again_when_its_names_differ_from_the_flags
#                                                                           -> test_a_certificate_is_made_again_when_its_names_differ_from_the_flags (DNS names only)
#
# Not ported, and why:
#
# - server_renewal.rs a_renewal_that_cannot_be_written_keeps_the_certificate_in_use_and_says_why and one_look_of_the_tick_renews_a_due_
#   certificate_and_the_listener_serves_it: the file write, its mode, its temporary file, the status and the TLS listener's reload are
#   the file system's and the listener's (PLAN S6, step H11); `keep` writes nothing. The failure a `keep` can have is its serial: it is
#   tested (a serial that cannot be taken is an error and changes nothing).
# - server_names.rs the_tick_makes_again_a_file_whose_names_differ_from_the_flags and a_server_file_shows_its_path_and_its_names: the
#   tick's log and status, the file's path and Debug text; and every address row of server_names.rs (IP subjectAltNames, which
#   komira's certificate template lacks: PLAN S2/E7).
# - The Rust "a path that is a directory" case (an unreadable file) is a file-system error; the Mojo `keep` is given the bytes, so
#   what is left to test of "a file the tick cannot make sense of" is a file with no certificate in it.
#
# Where the contract and Rust differ and this file follows Rust: a server certificate is due at `not_after - (not_after - not_before)
# / 3`; the lives tested here are multiples of three seconds, for which that is `not_before + 2 * life / 3`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto.cert import (
    DnAttribute,
    DerTime,
    X509Certificate,
    der_parse_tlv,
    match_hostname,
    x509_find_extension,
    x509_parse_certificate,
)
from encoding import pem_decode
from proto_codec import decode_proto, encode_proto

from hostkeeper_coordinator_enrollment.enrollment import Enrollment, Method
from hostkeeper_coordinator_enrollment.errors import RpcError
from hostkeeper_coordinator_enrollment.ops import MemoryOps
from hostkeeper_coordinator_enrollment.random import FixedRandom
from hostkeeper_coordinator_enrollment.server_file import ServerFile, server_due
from hostkeeper_coordinator_enrollment.testing import (
    Rig,
    SERVER_NAME,
    enroll_request,
    enrolled,
)
from hostkeeper_enrollment.issue import (
    Ca,
    HOST_VALIDITY_SECS,
    SERVER_VALIDITY_CAP_SECS,
)
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.profile import check_request
from hostkeeper_enrollment.store_approve import approve as store_approve
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_enrollment.store_running import report_live
from hostkeeper_enrollment.testing import (
    HostKey,
    NOW,
    SettableClock,
    decision,
    fixture_ca,
    host_id,
)
from hostkeeper_proto.agent import (
    CoordinatorRefusal,
    PollRequest,
    RenewRequest,
    RenewResponse,
)

comptime TestRig = Rig[MemoryRecords]
comptime Built = Enrollment[MemoryRecords, SettableClock, MemoryOps, FixedRandom]
comptime DAY: UInt64 = 24 * 60 * 60
comptime DUE: UInt64 = SERVER_VALIDITY_CAP_SECS - SERVER_VALIDITY_CAP_SECS // 3


def _read(path: String) raises -> List[UInt8]:
    with open(path, "r") as f:
        return f.read_bytes()


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _refusal(value: Int) -> RpcError:
    return RpcError.refused(CoordinatorRefusal(value))


def _built(clock: SettableClock) raises -> Built:
    return Built(
        EnrollmentStore[MemoryRecords](MemoryRecords()),
        fixture_ca(clock),
        clock.copy(),
        MemoryOps(),
        FixedRandom(),
    )


def _parse(der: List[UInt8]) raises -> X509Certificate:
    return x509_parse_certificate(Span(der))


def _common_names(name: List[DnAttribute]) -> List[String]:
    var common_name: List[UInt32] = [2, 5, 4, 3]
    var out = List[String]()
    for i in range(len(name)):
        if name[i].oid == common_name:
            out.append(name[i].value)
    return out^


def _subject(der: List[UInt8]) raises -> String:
    var names = _common_names(_parse(der).subject)
    assert_equal(len(names), 1)
    return names[0]


def _serial(cert: X509Certificate) -> UInt64:
    """The serial number as an integer (the certificates here have serials of a few bytes)."""
    var out = UInt64(0)
    for i in range(len(cert.serial_number)):
        out = out * 256 + UInt64(cert.serial_number[i])
    return out


def _unix(t: DerTime) -> UInt64:
    """The unix seconds of a certificate's time (days from civil, Howard Hinnant)."""
    var y = Int(t.year)
    var m = Int(t.month)
    var d = Int(t.day)
    if m <= 2:
        y -= 1
    var era = y // 400
    var yoe = y - era * 400
    var doy = (153 * ((m + 9) % 12) + 2) // 5 + d - 1
    var doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    var days = era * 146097 + doe - 719468
    return UInt64(
        days * 86400 + Int(t.hour) * 3600 + Int(t.minute) * 60 + Int(t.second)
    )


def _unsigned(key: HostKey) raises -> PollRequest:
    return PollRequest(key.key_hash().to_hex(), List[UInt8](), List[UInt8]())


def _issue(mut enrollment: Built, key: HostKey, machine_id: String, host: String, now: UInt64) raises -> List[UInt8]:
    """`key` enrolled from `machine_id`, approved as `host` and its certificate taken by a poll: the certificate, DER."""
    _ = enrollment.enroll(enroll_request(key, machine_id))
    store_approve(
        enrollment.store, key.key_hash(), key.key_hash(), decision(host, False), now
    )
    var nonce = enrollment.poll(_unsigned(key)).nonce.copy()
    var id = key.key_hash()
    var issued = enrollment.poll(
        PollRequest(id.to_hex(), nonce.copy(), key.sign_poll(id, Span(nonce)))
    )
    return issued.certificate_der.copy()


def _renew_refusal(mut rig: TestRig, peer: List[UInt8], csr: List[UInt8]) raises -> RpcError:
    var caught = Optional[RpcError]()
    try:
        _ = rig.enrollment.renew(Span(peer), RenewRequest(csr.copy()))
    except e:
        caught = Optional[RpcError](e)
    if not caught:
        raise Error("the Renew was answered")
    return caught.take()


def _call_refusal(
    mut rig: TestRig, method: UInt8, body: List[UInt8], peer: Optional[List[UInt8]]
) raises -> RpcError:
    var caught = Optional[RpcError]()
    try:
        _ = rig.enrollment.call(Method(method), Span(body), peer.copy())
    except e:
        caught = Optional[RpcError](e)
    if not caught:
        raise Error("the call was answered")
    return caught.take()


# Proves: a Renew by the holder of a current certificate gives a certificate for the same host (`host:s1`), with a new serial, valid
# from the renewal's time for 7 days, for the CA's bundle as PEM; a second renewal gets a serial of its own; the same through `call`
# with the certificate as the peer; and it is refused `key_not_p256` for a P-384 request, `bad_csr` for bytes that are no request,
# `renewal_not_allowed` for a request of another key, `forbidden` for no certificate, a certificate of another CA, or bytes that are
# no certificate, and `malformed` for a body that is no Renew message.
# Catches: a renewal that names another host, keeps the old serial, is not 7 days from the renewal, is not for the key the host holds,
# is signed for a P-384 key or a CSR that is no CSR, and a renewal without a certificate of this CA answered.
def test_renew_returns_a_new_certificate_for_the_same_host_id() raises:
    var rig = TestRig.memory()
    var key = HostKey.new()
    var current = enrolled(rig, key, "machine-1", "s1")
    var later = NOW + 3_600
    rig.clock.set(later)

    var renewed = rig.enrollment.renew(Span(current), RenewRequest(key.pending_csr()))
    var certificate = _parse(renewed.certificate_der)
    assert_equal(_subject(renewed.certificate_der), "host:s1")
    var before = _parse(current)
    assert_true(certificate.serial_number != before.serial_number)
    assert_equal(_unix(certificate.not_before), later)
    assert_equal(_unix(certificate.not_after), later + 7 * DAY)
    assert_equal(HOST_VALIDITY_SECS, 7 * DAY)
    assert_true(certificate.subject_pubkey == before.subject_pubkey)
    var ca_der = pem_decode(renewed.ca_bundle_pem, "CERTIFICATE")
    assert_true(ca_der == rig.enrollment.ca.bundle().certificate_der())

    var again = rig.enrollment.renew(Span(current), RenewRequest(key.pending_csr()))
    assert_true(_parse(again.certificate_der).serial_number != certificate.serial_number)

    var body = encode_proto(RenewRequest(key.pending_csr()))
    var answer = rig.enrollment.call(
        Method(Method.RENEW), Span(body), Optional[List[UInt8]](current.copy())
    )
    var decoded = decode_proto[RenewResponse](answer^)
    assert_equal(_subject(decoded.certificate_der), "host:s1")

    assert_equal(
        _renew_refusal(rig, current, _read("fixtures/ca/csr-p384.der")),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_KEY_NOT_P256),
    )
    assert_equal(
        _renew_refusal(rig, current, _bytes("not a CSR")),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_CSR),
    )
    assert_equal(
        _renew_refusal(rig, current, HostKey.new().pending_csr()),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_RENEWAL_NOT_ALLOWED),
    )

    # A certificate of another CA for the same host and key, bytes that are no certificate, and no bytes at all.
    var stranger = Ca[SettableClock].make(SettableClock(NOW))
    var csr = key.pending_csr()
    var verified = check_request(Span(csr))
    var foreign = stranger.issue_host(host_id("s1"), verified.key(), HOST_VALIDITY_SECS, 9)
    var peers = List[List[UInt8]]()
    peers.append(foreign.der.copy())
    peers.append(_bytes("not a certificate"))
    peers.append(List[UInt8]())
    for i in range(len(peers)):
        assert_equal(
            _renew_refusal(rig, peers[i], key.pending_csr()),
            _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_FORBIDDEN),
            String(i),
        )

    var garbage = List[UInt8]()
    garbage.append(0xFF)
    garbage.append(0xFF)
    assert_equal(
        _call_refusal(rig, Method.RENEW, garbage, Optional[List[UInt8]](current.copy())),
        RpcError.malformed(),
    )


# Proves: a key whose host id an approval with `replace` gave to another key is refused a renewal (`renewal_not_allowed`), and so is a
# host that two live daemons speak for, while the new key's own renewal is allowed.
# Catches: a replaced key still renewing (the old machine would hold a certificate for a host id that is another machine's), and a
# duplicate host renewing at all.
def test_a_replaced_key_and_a_duplicate_host_cannot_renew() raises:
    var rig = TestRig.memory()
    var first = HostKey.new()
    var second = HostKey.new()
    var old = enrolled(rig, first, "machine-1", "s1")
    _ = rig.enrollment.enroll(enroll_request(second, "machine-2"))
    store_approve(
        rig.enrollment.store,
        second.key_hash(),
        second.key_hash(),
        decision("s1", True),
        rig.clock.now_unix(),
    )
    assert_equal(
        _renew_refusal(rig, old, first.pending_csr()),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_RENEWAL_NOT_ALLOWED),
    )

    var other = HostKey.new()
    var current = enrolled(rig, other, "machine-3", "s3")
    var host = host_id("s3")
    assert_false(report_live(rig.enrollment.store, host, "machine-3", rig.clock.now_unix()))
    assert_true(report_live(rig.enrollment.store, host, "machine-4", rig.clock.now_unix()))
    assert_equal(
        _renew_refusal(rig, current, other.pending_csr()),
        _refusal(CoordinatorRefusal.COORDINATOR_REFUSAL_RENEWAL_NOT_ALLOWED),
    )


# Proves: an enrollment given a host validity (`with_host_validity_secs`, --host-cert-validity-secs) issues and renews for that time:
# the certificate a poll issues is valid 60 seconds from its signing, the one a renewal signs at half that life is valid 60 seconds
# from the renewal, for the same host and key and with a new serial; and the store carries the validity.
# Catches: an enrollment that issues or renews for another time than the one it was given, and a renewal that is for another key.
def test_a_short_validity_reaches_the_issued_and_the_renewed_certificate() raises:
    var clock = SettableClock(NOW)
    var enrollment = _built(clock).with_host_validity_secs(60)
    assert_equal(enrollment.store.host_validity_secs, 60)
    var key = HostKey.new()
    var current = _issue(enrollment, key, "machine-1", "s1", NOW)
    var issued = _parse(current)
    assert_equal(_subject(current), "host:s1")
    assert_equal(_unix(issued.not_before), NOW)
    assert_equal(_unix(issued.not_after), NOW + 60)

    # Half life: the daemon renews.
    clock.set(NOW + 30)
    var renewed = enrollment.renew(Span(current), RenewRequest(key.pending_csr()))
    var certificate = _parse(renewed.certificate_der)
    assert_equal(_subject(renewed.certificate_der), "host:s1")
    assert_equal(_unix(certificate.not_before), NOW + 30)
    assert_equal(_unix(certificate.not_after), NOW + 90)
    assert_true(certificate.serial_number != issued.serial_number)
    assert_true(certificate.subject_pubkey == issued.subject_pubkey)


# Proves: a store that cannot take the renewal's serial refuses the Renew with `internal` and issues nothing, and the same Renew
# works once the store does.
# Catches: a renewal answered with a certificate whose serial was not recorded (a later certificate could carry the same serial), and
# a failure of the store told to the host as a refusal.
def test_a_renewal_whose_store_fails_is_internal_and_issues_nothing() raises:
    var rig = TestRig.memory()
    var key = HostKey.new()
    var current = enrolled(rig, key, "machine-1", "s1")
    rig.enrollment.store.records.reset_count()
    rig.enrollment.store.records.fail_at(1)
    assert_equal(
        _renew_refusal(rig, current, key.pending_csr()), RpcError.internal()
    )
    var renewed = rig.enrollment.renew(Span(current), RenewRequest(key.pending_csr()))
    assert_equal(_subject(renewed.certificate_der), "host:s1")


def _leaf(pem: List[UInt8]) raises -> X509Certificate:
    """The certificate a server certificate file starts with."""
    var der = pem_decode(Span(pem), "CERTIFICATE")
    return x509_parse_certificate(Span(der))


def _keep(
    mut rig: TestRig, current: Optional[List[UInt8]], names: List[String], now: UInt64
) raises -> ServerFile:
    rig.clock.set(now)
    return ServerFile.keep(current.copy(), names, rig.enrollment.ca, rig.enrollment.store, now)


def _names_of(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(name)
    return out^


def _dns_names(cert: X509Certificate) raises -> List[String]:
    """The subjectAltNames of the certificate, in its order, as `dns:<name>` (anything else as `other:`)."""
    var oid: List[UInt32] = [2, 5, 29, 17]
    var out = List[String]()
    var at = x509_find_extension(cert, oid)
    if at < 0:
        return out^
    var value = cert.extensions[at].value.copy()
    var sequence = der_parse_tlv(Span(value), 0)
    var pos = sequence.value_pos
    while pos < sequence.end_pos:
        var name = der_parse_tlv(Span(value), pos)
        var text = String()
        for i in range(name.value_pos, name.value_pos + name.value_len):
            text += chr(Int(value[i]))
        if name.tag.tag_number == UInt32(2):
            out.append(String("dns:") + text)
        else:
            out.append(String("other:") + text)
        pos = name.end_pos
    return out^


# Proves: a server certificate is due at two thirds of its life: a file made at NOW is kept one second before the due time and made
# again at it, the new certificate starts at that time and lasts the cap, takes the next serial, names the same name, comes in a file that holds a private key, and is not due again until two thirds of its own life; `server_due`
# is `not_after - life / 3`.
# Catches: a server certificate made only at the start, a look that renews before the threshold (every look a new serial), a renewal
# that reads another clock than the enrollment's, and a renewed certificate for other names.
def test_the_server_certificate_is_renewed_at_two_thirds_of_its_life() raises:
    var rig = TestRig.memory()
    var names = _names_of(SERVER_NAME)
    var first = _keep(rig, Optional[List[UInt8]](), names, NOW)
    var leaf = _leaf(first.pem)
    assert_equal(_unix(leaf.not_before), NOW)
    assert_equal(_unix(leaf.not_after), NOW + SERVER_VALIDITY_CAP_SECS)
    assert_equal(first.not_after, NOW + SERVER_VALIDITY_CAP_SECS)
    assert_true(match_hostname(leaf, SERVER_NAME))
    assert_false(match_hostname(leaf, "other.example"))
    assert_true("PRIVATE KEY" in String(unsafe_from_utf8=Span(first.pem)))

    var held = Optional[List[UInt8]](first.pem.copy())
    var early = _keep(rig, held.copy(), names, NOW + DUE - 1)
    assert_true(early.pem == first.pem, "a second before the threshold")
    assert_equal(early.not_after, NOW + SERVER_VALIDITY_CAP_SECS)

    var due = _keep(rig, held.copy(), names, NOW + DUE)
    assert_true(due.pem != first.pem)
    var renewed = _leaf(due.pem)
    assert_equal(_unix(renewed.not_before), NOW + DUE)
    assert_equal(_unix(renewed.not_after), NOW + DUE + SERVER_VALIDITY_CAP_SECS)
    assert_equal(due.not_after, NOW + DUE + SERVER_VALIDITY_CAP_SECS)
    assert_true(_serial(renewed) > _serial(leaf))
    assert_true(match_hostname(renewed, SERVER_NAME))

    # The renewed certificate is not due again until two thirds of its own life.
    var kept = _keep(rig, Optional[List[UInt8]](due.pem.copy()), names, NOW + DUE + DUE - 1)
    assert_true(kept.pem == due.pem)
    var again = _keep(rig, Optional[List[UInt8]](due.pem.copy()), names, NOW + DUE + DUE)
    assert_true(again.pem != due.pem)

    assert_equal(server_due(NOW, NOW + SERVER_VALIDITY_CAP_SECS), NOW + DUE)
    assert_equal(server_due(100, 190), 160)
    assert_equal(server_due(100, 100), 100)


# Proves: no file, an empty file and a file whose first block is no certificate are each made again at once, whatever the time, with
# a new certificate for the names; and a store that cannot take the serial makes `keep` fail and leaves the file as it was (a later
# look can make it).
# Catches: a missing file left missing until a restart, a file without a certificate taken for one that is not due, and a serial that
# is not taken from the store (two certificates of one serial).
def test_a_missing_or_unreadable_file_is_made_again() raises:
    var rig = TestRig.memory()
    var names = _names_of(SERVER_NAME)
    var first = _keep(rig, Optional[List[UInt8]](), names, NOW)

    var garbage = Optional[List[UInt8]](_bytes("this is not a PEM file\n"))
    var made = _keep(rig, garbage.copy(), names, NOW)
    assert_true(made.pem != first.pem)
    assert_equal(_unix(_leaf(made.pem).not_before), NOW)
    assert_true(_serial(_leaf(made.pem)) > _serial(_leaf(first.pem)))

    var empty = Optional[List[UInt8]](List[UInt8]())
    var from_empty = _keep(rig, empty.copy(), names, NOW)
    assert_equal(from_empty.not_after, NOW + SERVER_VALIDITY_CAP_SECS)
    assert_true(match_hostname(_leaf(from_empty.pem), SERVER_NAME))

    # The store cannot take the serial: `keep` fails, whatever was in the file is still the caller's, and the next look makes it.
    rig.enrollment.store.records.reset_count()
    rig.enrollment.store.records.fail_at(1)
    var failed = False
    try:
        _ = _keep(rig, Optional[List[UInt8]](), names, NOW)
    except:
        failed = True
    assert_true(failed)
    var after = _keep(rig, Optional[List[UInt8]](), names, NOW)
    assert_equal(after.not_after, NOW + SERVER_VALIDITY_CAP_SECS)


# Proves: a file made for the same DNS names, in whatever order, is kept byte for byte even though its validity is far from due; a
# file whose names differ from the flags (a name added, one changed, one dropped) is made again whatever is left of its validity, and
# the new certificate names exactly the flags' names in their order; and the certificate made is then kept.
# Catches: a changed name list that takes effect only when someone deletes the file (the old certificate would be served to a host
# that dials the new name and refuses it), and a certificate made again at every start because its names were compared in order.
def test_a_certificate_is_made_again_when_its_names_differ_from_the_flags() raises:
    var rig = TestRig.memory()
    var first = _keep(rig, Optional[List[UInt8]](), _names_of("a.example", "b.example"), NOW)
    var listed = _dns_names(_leaf(first.pem))
    assert_equal(len(listed), 2)
    assert_equal(listed[0], "dns:a.example")
    assert_equal(listed[1], "dns:b.example")

    var reordered = _keep(
        rig, Optional[List[UInt8]](first.pem.copy()), _names_of("b.example", "a.example"), NOW
    )
    assert_true(reordered.pem == first.pem, "the same names in another order")

    var previous = first.pem.copy()
    var wants = List[List[String]]()
    wants.append(_names_of("a.example", "b.example", "c.example"))
    wants.append(_names_of("a.example", "c.example"))
    wants.append(_names_of("d.example"))
    for i in range(len(wants)):
        var made = _keep(rig, Optional[List[UInt8]](previous.copy()), wants[i], NOW)
        assert_true(made.pem != previous, "made again for the names " + String(i))
        var got = _dns_names(_leaf(made.pem))
        assert_equal(len(got), len(wants[i]))
        for n in range(len(wants[i])):
            assert_equal(got[n], String("dns:") + wants[i][n])
        var kept = _keep(rig, Optional[List[UInt8]](made.pem.copy()), wants[i], NOW)
        assert_true(kept.pem == made.pem, "kept for the names " + String(i))
        previous = made.pem.copy()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
