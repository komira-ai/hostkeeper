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
# and of the server certificate's tests, through `ServerFile.keep` (bytes in, bytes out: the file is the listener's):
#
#   server_renewal.rs the_tick_renews_the_server_certificate_at_two_thirds_of_its_life
#                                                                           -> test_the_server_certificate_is_renewed_at_two_thirds_of_its_life
#   server_renewal.rs a_file_the_tick_cannot_read_is_an_error_and_a_missing_one_is_made_again
#                                                                           -> test_a_missing_or_unreadable_file_is_made_again
#   server_names.rs a_start_makes_the_certificate_again_when_its_names_differ_from_the_flags
#                                                                           -> test_a_certificate_is_made_again_when_its_names_differ_from_the_flags
#   server_names.rs the_tick_makes_again_a_file_whose_names_differ_from_the_flags
#                                                                           -> test_a_file_whose_names_differ_from_the_flags_is_made_again
#
# with one case more: test_a_certificate_whose_addresses_differ_from_the_flags_is_replaced (an address changed, its other form,
# and the same addresses in another order or twice, which are kept).
#
# Not ported, and why:
#
# - server_renewal.rs a_renewal_that_cannot_be_written_keeps_the_certificate_in_use_and_says_why and one_look_of_the_tick_renews_a_due_
#   certificate_and_the_listener_serves_it: the file write, its mode, its temporary file, the status and the TLS listener's reload are
#   the file system's and the listener's (step H11); `keep` writes nothing. The failure a `keep` can have is its serial: it is
#   tested (a serial that cannot be taken is an error and changes nothing).
# - The log lines and status of server_names.rs the_tick_makes_again_a_file_whose_names_differ_from_the_flags (the log has no capture
#   sink, and the status is the listener's), and a_server_file_shows_its_path_and_its_names: the file's path and Debug text are the
#   listener's; what is left of it, the DNS names and addresses a `ServerFile` is for, is asserted by the names tests.
# - The Rust "a path that is a directory" case (an unreadable file) is a file-system error; the Mojo `keep` is given the bytes, so
#   what is left to test of "a file the tick cannot make sense of" is a file with no certificate in it.
#
# Where the contract and Rust differ and this file follows Rust: a server certificate is due at `not_after - (not_after - not_before)
# / 3`; the lives tested here are multiples of three seconds, for which that is `not_before + 2 * life / 3`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto.cert import (
    CertificateTemplate,
    DnAttribute,
    DerTime,
    P256PrivateKey,
    X509Certificate,
    certificate_self_sign,
    der_parse_tlv,
    match_hostname,
    x509_find_extension,
    x509_parse_certificate,
)
from encoding import pem_decode, pem_encode
from proto_codec import decode_proto, encode_proto

from hostkeeper_config.ip import IpAddr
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
    return _keep_for(rig, current, names, List[IpAddr](), now)


def _keep_for(
    mut rig: TestRig, current: Optional[List[UInt8]], names: List[String], ips: List[IpAddr], now: UInt64
) raises -> ServerFile:
    rig.clock.set(now)
    return ServerFile.keep(current.copy(), names, ips, rig.enrollment.ca, rig.enrollment.store, now)


def _ips_of(*texts: String) raises -> List[IpAddr]:
    var out = List[IpAddr]()
    for text in texts:
        var ip = IpAddr.parse(text)
        if not ip:
            raise Error(String("not an address: ") + text)
        out.append(ip.value().copy())
    return out^


def _names_of(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(name)
    return out^


def _alt_names(cert: X509Certificate) raises -> List[String]:
    """The subjectAltNames of the certificate, in its order, as `dns:<name>` and `ip:<address>` (the address as Rust's `IpAddr`
    displays it; anything else as `other:`)."""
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
        elif name.tag.tag_number == UInt32(7):
            var octets = List[UInt8]()
            for i in range(name.value_pos, name.value_pos + name.value_len):
                octets.append(value[i])
            out.append(String("ip:") + String(IpAddr(len(octets) == 4, octets^)))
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


def _assert_names(cert: X509Certificate, want: List[String], what: String) raises:
    var got = _alt_names(cert)
    assert_equal(len(got), len(want), what)
    for n in range(len(want)):
        assert_equal(got[n], want[n], what)


def _want(names: List[String], ips: List[IpAddr]) -> List[String]:
    """The subjectAltNames a certificate made for `names` and `ips` holds: the DNS names, then the addresses, in their order."""
    var out = List[String]()
    for i in range(len(names)):
        out.append(String("dns:") + names[i])
    for i in range(len(ips)):
        out.append(String("ip:") + String(ips[i]))
    return out^


# Proves: a file made for the same DNS names, in whatever order, is kept byte for byte even though its validity is far from due; a
# file whose names differ from the flags (the LAN listener's address added, changed to an IPv6 one or dropped; a DNS name added,
# changed or dropped) is made again whatever is left of its validity, and the new certificate names exactly the flags' DNS names and
# then their address, in their order (the Rust rows and expected values: `dns:a.example`, `dns:b.example`, `ip:192.0.2.7`); the
# certificate made is then kept, and the `ServerFile` answered is for the flags' names and addresses.
# Catches: a changed name list that takes effect only when someone deletes the file (the old certificate, without the LAN address,
# would be served to a host that dials the address and refuses it), an address named as a DNS name, and a certificate made again at
# every start because its names were compared in order.
def test_a_certificate_is_made_again_when_its_names_differ_from_the_flags() raises:
    var rig = TestRig.memory()
    var first = _keep(rig, Optional[List[UInt8]](), _names_of("a.example", "b.example"), NOW)
    _assert_names(_leaf(first.pem), _names_of("dns:a.example", "dns:b.example"), "first")

    var reordered = _keep(
        rig, Optional[List[UInt8]](first.pem.copy()), _names_of("b.example", "a.example"), NOW
    )
    assert_true(reordered.pem == first.pem, "the same names in another order")
    assert_false(reordered.renewed)

    var previous = first.pem.copy()
    var names = List[List[String]]()
    var ips = List[List[IpAddr]]()
    var wants = List[List[String]]()
    names.append(_names_of("a.example", "b.example"))
    ips.append(_ips_of("192.0.2.7"))
    wants.append(_names_of("dns:a.example", "dns:b.example", "ip:192.0.2.7"))
    names.append(_names_of("a.example", "b.example"))
    ips.append(_ips_of("2001:db8::7"))
    wants.append(_names_of("dns:a.example", "dns:b.example", "ip:2001:db8::7"))
    names.append(_names_of("a.example", "b.example"))
    ips.append(List[IpAddr]())
    wants.append(_names_of("dns:a.example", "dns:b.example"))
    names.append(_names_of("a.example", "c.example"))
    ips.append(List[IpAddr]())
    wants.append(_names_of("dns:a.example", "dns:c.example"))
    names.append(_names_of("a.example", "b.example", "c.example"))
    ips.append(List[IpAddr]())
    wants.append(_names_of("dns:a.example", "dns:b.example", "dns:c.example"))
    names.append(_names_of("a.example", "c.example"))
    ips.append(List[IpAddr]())
    wants.append(_names_of("dns:a.example", "dns:c.example"))
    names.append(_names_of("d.example"))
    ips.append(List[IpAddr]())
    wants.append(_names_of("dns:d.example"))
    for i in range(len(names)):
        var what = String("row ") + String(i)
        var made = _keep_for(rig, Optional[List[UInt8]](previous.copy()), names[i], ips[i], NOW)
        assert_true(made.pem != previous, "made again for " + what)
        assert_true(made.renewed, what)
        _assert_names(_leaf(made.pem), wants[i], what)
        assert_true(made.names == names[i], what)
        assert_true(made.ips == ips[i], what)
        var kept = _keep_for(rig, Optional[List[UInt8]](made.pem.copy()), names[i], ips[i], NOW)
        assert_true(kept.pem == made.pem, "kept for " + what)
        assert_false(kept.renewed, what)
        previous = made.pem.copy()


# Proves: a file made for a DNS name and an address is made again, whatever is left of its validity, when the address asked for is
# another (192.0.2.8 for 192.0.2.7), the same address in its other form (the IPv4-mapped IPv6 `::ffff:192.0.2.7`, 16 bytes against
# 4), or one address more; the new certificate names the addresses asked for; and a file made for two addresses is kept when they
# are asked for in the other order, or one of them twice beside the other (the names are compared as sets).
# Catches: a held certificate kept because its DNS names match while its address is not the one hosts dial, an address compared by
# its text or by its last four bytes, and a certificate made again at every look because its addresses were compared in order or
# as a list.
def test_a_certificate_whose_addresses_differ_from_the_flags_is_replaced() raises:
    var rig = TestRig.memory()
    var dns = _names_of(SERVER_NAME)
    var first = _keep_for(rig, Optional[List[UInt8]](), dns, _ips_of("192.0.2.7"), NOW)
    var held = first.pem.copy()

    var others = List[List[IpAddr]]()
    others.append(_ips_of("192.0.2.8"))
    others.append(_ips_of("::ffff:192.0.2.7"))
    others.append(_ips_of("192.0.2.7", "2001:db8::7"))
    for i in range(len(others)):
        var what = String("addresses ") + String(i)
        var made = _keep_for(rig, Optional[List[UInt8]](held.copy()), dns, others[i], NOW)
        assert_true(made.renewed, what)
        assert_true(made.pem != held, what)
        _assert_names(_leaf(made.pem), _want(dns, others[i]), what)

    var both = _keep_for(rig, Optional[List[UInt8]](), dns, _ips_of("192.0.2.7", "2001:db8::7"), NOW)
    var swapped = _keep_for(rig, Optional[List[UInt8]](both.pem.copy()), dns, _ips_of("2001:db8::7", "192.0.2.7"), NOW)
    assert_false(swapped.renewed, "the same addresses in another order")
    assert_true(swapped.pem == both.pem)
    var twice = _keep_for(
        rig, Optional[List[UInt8]](both.pem.copy()), dns, _ips_of("192.0.2.7", "2001:db8::7", "192.0.2.7"), NOW
    )
    assert_false(twice.renewed, "one address twice")
    assert_true(twice.pem == both.pem)


def _foreign_file(dns: List[String], ips: List[IpAddr], uris: List[String]) raises -> List[UInt8]:
    """A server certificate file whose certificate is valid for the whole of the tests' time, self-signed, naming the URIs
    `uris`, the DNS names `dns` and the addresses `ips` (none at all: no subjectAltName extension)."""
    var key = P256PrivateKey.generate()
    var template = CertificateTemplate(UInt64(2), Int64(NOW) - Int64(DAY), Int64(NOW) + Int64(3650 * DAY), String("foreign"))
    for i in range(len(uris)):
        template.uri_names.append(uris[i])
    for i in range(len(dns)):
        template.dns_names.append(dns[i])
    for i in range(len(ips)):
        template.ip_addresses.append(ips[i].octets())
    var certificate = certificate_self_sign(template, key)
    var pkcs8 = key.pkcs8_der()
    return _bytes(pem_encode("CERTIFICATE", Span(certificate)) + pem_encode("PRIVATE KEY", Span(pkcs8)))


# Proves: a look makes the file again when the certificate in it names other names than the flags, though its validity is far from
# due: one made for the DNS names alone (the LAN address left out), one that names a URI besides the right names, one with no
# subjectAltName at all, and one that names the address as a DNS name instead of an IP address. After each, the certificate names
# exactly the flags' DNS name and address (the Rust expected values: `dns:coordinator.example`, `ip:192.0.2.7`), and the next look
# keeps it; a self-signed file that names exactly those names is kept.
# Catches: a look that reads the validity alone, so that a file put back from before the LAN listener (a restore, a copy) is served
# until it is due, two months on; a URI or an address spelled as a DNS name passed over as names the flags allow.
def test_a_file_whose_names_differ_from_the_flags_is_made_again() raises:
    var rig = TestRig.memory()
    var dns = _names_of(SERVER_NAME)
    var ips = _ips_of("192.0.2.7")
    var want = _names_of(String("dns:") + SERVER_NAME, "ip:192.0.2.7")
    var started = _keep_for(rig, Optional[List[UInt8]](), dns, ips, NOW)
    _assert_names(_leaf(started.pem), want, "at the start")

    var files = List[List[UInt8]]()
    var whats = List[String]()
    whats.append("DNS names alone")
    files.append(_keep(rig, Optional[List[UInt8]](), dns, NOW).pem.copy())
    whats.append("a URI besides")
    files.append(_foreign_file(dns, ips, _names_of("spiffe://example/coordinator")))
    whats.append("no names")
    files.append(_foreign_file(List[String](), List[IpAddr](), List[String]()))
    whats.append("the address as a DNS name")
    files.append(_foreign_file(_names_of(SERVER_NAME, "192.0.2.7"), List[IpAddr](), List[String]()))
    for i in range(len(files)):
        var made = _keep_for(rig, Optional[List[UInt8]](files[i].copy()), dns, ips, NOW)
        assert_true(made.renewed, whats[i])
        assert_true(made.pem != files[i], whats[i])
        _assert_names(_leaf(made.pem), want, whats[i])
        var kept = _keep_for(rig, Optional[List[UInt8]](made.pem.copy()), dns, ips, NOW)
        assert_false(kept.renewed, whats[i] + ": kept at the next look")
        assert_true(kept.pem == made.pem, whats[i])

    # A foreign file that names exactly the flags' names is kept, as the Rust keeps it: the names and the validity decide, not
    # the issuer, so each file above was made again because of its names.
    var same = _foreign_file(dns, ips, List[String]())
    var kept_same = _keep_for(rig, Optional[List[UInt8]](same.copy()), dns, ips, NOW)
    assert_false(kept_same.renewed)
    assert_true(kept_same.pem == same)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
