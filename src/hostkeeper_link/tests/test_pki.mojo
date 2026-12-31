# =============================================================================
# test_pki.mojo -- the host's client certificate and key, read from the pki directory.
# =============================================================================
#
# The port of crates/hostkeeper-link/tests/heartbeat/pki.rs. The Rust drove a `Heartbeater`; these tests call
# `PkiCertSource.current()` directly, which is what the loop asks at every heartbeat (the loop's own use of it is
# test_loop_features). The directory is laid out as the enrollment writes it: `current` is a link to a generation directory holding
# `cert.pem` and `key` (PKCS#8 DER); certificates come from the testkit's `TestPki`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_steps._sys import join, mkdir_p, remove_tree, symlink, unlink_if_there, write_private
from hostkeeper_steps.fakes import scratch
from hostkeeper_testkit.tls_pki import HostPair, TestPki

from hostkeeper_link.fakes import RecordingLog
from hostkeeper_link.pki import PkiCertSource
from hostkeeper_link.ports import CertState, ClientIdentity


def _generation(root: String, number: Int, cert: Optional[List[UInt8]], key: Optional[List[UInt8]]) raises -> String:
    var dir = join(root, "gen-" + String(number))
    mkdir_p(dir)
    if cert:
        write_private(join(dir, "cert.pem"), Span(cert.value()))
    if key:
        write_private(join(dir, "key"), Span(key.value()))
    return dir^


def _point(root: String, number: Int) raises:
    """Makes `current` a link to the generation `number`."""
    _ = unlink_if_there(join(root, "current"))
    symlink("gen-" + String(number), join(root, "current"))


def _install(root: String, number: Int, pair: HostPair) raises:
    _ = _generation(root, number, Optional[List[UInt8]](List[UInt8](pair.cert_pem.as_bytes())), Optional[List[UInt8]](pair.key_pkcs8_der.copy()))
    _point(root, number)


def _bytes(text: String) -> List[UInt8]:
    return List[UInt8](text.as_bytes())


def _kept_line(fault: String) -> String:
    return "error: the client certificate and key are not used: " + fault + "; the last good pair is kept"


def _none_line(fault: String) -> String:
    return "error: the client certificate and key are not used: " + fault + "; no pair is used"


# Proves the pair is read at every call: a certificate and key replaced in the same generation, and a new generation `current`
# points to, are the pair of the next call. Catches a pair read once and kept.
def test_a_replaced_certificate_file_is_used_at_the_next_heartbeat() raises:
    var root = scratch(test_tmpdir(), "pki_replaced")
    var pki = TestPki()
    var log = RecordingLog()
    var source = PkiCertSource[RecordingLog](root, log.copy())
    var first = pki.host_pair("web-1")
    _install(root, 1, first)
    var one = source.current()
    assert_true(one.kind == CertState.ENROLLED)
    assert_true(one.identity.value().certificate() == _bytes(first.cert_pem))
    var second = pki.host_pair("web-1")
    _install(root, 1, second)
    var two = source.current()
    assert_true(two.identity.value().certificate() == _bytes(second.cert_pem))
    var third = pki.host_pair("web-1")
    _install(root, 2, third)
    var three = source.current()
    assert_true(three.identity.value().certificate() == _bytes(third.cert_pem))
    assert_equal(len(log.lines()), 0)
    remove_tree(root)


# Proves the key given to the link is the PKCS#8 PEM of the key file and the certificate is the file as read. Catches a key sent
# as DER, or a certificate rewritten.
def test_the_identity_key_is_pkcs8_pem_and_the_certificate_bytes_as_read() raises:
    var root = scratch(test_tmpdir(), "pki_shapes")
    var pki = TestPki()
    var pair = pki.host_pair("web-1")
    _install(root, 1, pair)
    var source = PkiCertSource[RecordingLog](root, RecordingLog())
    var state = source.current()
    var key = String(unsafe_from_utf8=Span(state.identity.value().key()))
    assert_true(key.startswith("-----BEGIN PRIVATE KEY-----"))
    assert_true(state.identity.value().certificate() == _bytes(pair.cert_pem))
    remove_tree(root)


# Proves a key that does not match its certificate is not used, the last good pair is kept, and the fault is said once with the
# path of each. Catches a mismatched pair sent, or a line at every heartbeat.
def test_a_key_that_does_not_match_its_certificate_keeps_the_last_good_pair() raises:
    var root = scratch(test_tmpdir(), "pki_mismatch")
    var pki = TestPki()
    var log = RecordingLog()
    var source = PkiCertSource[RecordingLog](root, log.copy())
    var good = pki.host_pair("web-1")
    _install(root, 1, good)
    var kept = source.current()
    var other = pki.host_pair("web-2")
    var generation = _generation(root, 2, Optional[List[UInt8]](_bytes(other.cert_pem)), Optional[List[UInt8]](good.key_pkcs8_der.copy()))
    _point(root, 2)
    var fault = "the key " + join(generation, "key") + " does not match the certificate " + join(generation, "cert.pem")
    for _ in range(3):
        var state = source.current()
        assert_true(state == kept)
    var lines = log.lines()
    assert_equal(len(lines), 1)
    assert_equal(lines[0], _kept_line(fault))
    remove_tree(root)


# Proves with no certificate there is no call: no `current` is not enrolled and says what it waits for, with nothing logged.
# Catches a call made with no identity.
def test_no_certificate_means_no_call() raises:
    var root = scratch(test_tmpdir(), "pki_none")
    var log = RecordingLog()
    var source = PkiCertSource[RecordingLog](root, log.copy())
    var state = source.current()
    assert_true(state.kind == CertState.NOT_ENROLLED)
    assert_equal(state.waiting_for, join(root, "current"))
    assert_equal(len(log.lines()), 0)
    remove_tree(root)


# Proves a removed `current` forgets the last good pair: the host is not enrolled again and a broken pair after it logs that no
# pair is used. Catches a pair kept for a host whose enrollment was removed.
def test_a_removed_current_link_forgets_the_last_good_pair() raises:
    var root = scratch(test_tmpdir(), "pki_removed")
    var pki = TestPki()
    var log = RecordingLog()
    var source = PkiCertSource[RecordingLog](root, log.copy())
    _install(root, 1, pki.host_pair("web-1"))
    assert_true(source.current().kind == CertState.ENROLLED)
    _ = unlink_if_there(join(root, "current"))
    assert_true(source.current().kind == CertState.NOT_ENROLLED)
    var generation = _generation(root, 2, Optional[List[UInt8]](_bytes("not a certificate")), Optional[List[UInt8]](_bytes("key")))
    _point(root, 2)
    var state = source.current()
    assert_true(state.kind == CertState.NOT_ENROLLED)
    var lines = log.lines()
    assert_equal(len(lines), 1)
    assert_equal(lines[0], _none_line(join(generation, "cert.pem") + " does not begin with a PEM certificate"))
    remove_tree(root)


# Proves files that are not a pair are not used and each is said once with its own words: a `current` that is a file, a missing
# generation, a missing key, a certificate that is not PEM, a key that is not a key, and a PEM key where DER is read. Catches a
# layout read leniently, or a fault said twice.
def test_files_that_are_not_a_pair_are_not_used_and_said_once() raises:
    var pki = TestPki()
    var pair = pki.host_pair("web-1")
    var cert = _bytes(pair.cert_pem)
    for which in range(6):
        var root = scratch(test_tmpdir(), "pki_broken_" + String(which))
        var log = RecordingLog()
        var source = PkiCertSource[RecordingLog](root, log.copy())
        var fault = String()
        if which == 0:
            write_private(join(root, "current"), Span(_bytes("not a link")))
        elif which == 1:
            symlink("gen-9", join(root, "current"))
            fault = join(join(root, "gen-9"), "cert.pem") + " cannot be read: "
        elif which == 2:
            var dir = _generation(root, 1, Optional[List[UInt8]](cert.copy()), None)
            _point(root, 1)
            fault = join(dir, "key") + " cannot be read: "
        elif which == 3:
            var dir = _generation(root, 1, Optional[List[UInt8]](_bytes("plain text")), Optional[List[UInt8]](pair.key_pkcs8_der.copy()))
            _point(root, 1)
            fault = join(dir, "cert.pem") + " does not begin with a PEM certificate"
        elif which == 4:
            var dir = _generation(root, 1, Optional[List[UInt8]](cert.copy()), Optional[List[UInt8]](_bytes("not a key")))
            _point(root, 1)
            fault = join(dir, "key") + " is not a P-256 PKCS#8 key"
        else:
            var dir = _generation(root, 1, Optional[List[UInt8]](cert.copy()), Optional[List[UInt8]](_bytes(pair.key_pem)))
            _point(root, 1)
            fault = join(dir, "key") + " is not a P-256 PKCS#8 key"
        for _ in range(2):
            assert_true(source.current().kind == CertState.NOT_ENROLLED)
        var lines = log.lines()
        if which == 0:
            assert_equal(len(lines), 1)
            assert_true(" cannot be read: " in lines[0])
        elif which == 1 or which == 2:
            assert_equal(len(lines), 1)
            assert_true(lines[0].startswith("error: the client certificate and key are not used: " + fault))
            assert_true(lines[0].endswith("; no pair is used"))
        else:
            assert_equal(len(lines), 1)
            assert_equal(lines[0], _none_line(fault))
        remove_tree(root)


# Proves a certificate file whose bytes are not UTF-8 is a certificate that is not PEM, said once with the same words as any
# other, and no pair is used. Catches a text built from bytes that are not text, or a fault said in other words.
def test_a_certificate_file_that_is_not_utf8_is_not_pem() raises:
    var root = scratch(test_tmpdir(), "pki_not_utf8")
    var pki = TestPki()
    var pair = pki.host_pair("web-1")
    var bytes = List[UInt8]()
    bytes.append(UInt8(0xFF))
    bytes.append(UInt8(0xFE))
    bytes.append(UInt8(0x80))
    var dir = _generation(root, 1, Optional[List[UInt8]](bytes^), Optional[List[UInt8]](pair.key_pkcs8_der.copy()))
    _point(root, 1)
    var log = RecordingLog()
    var source = PkiCertSource[RecordingLog](root, log.copy())
    for _ in range(2):
        assert_true(source.current().kind == CertState.NOT_ENROLLED)
    var lines = log.lines()
    assert_equal(len(lines), 1)
    assert_equal(lines[0], _none_line(join(dir, "cert.pem") + " does not begin with a PEM certificate"))
    remove_tree(root)


# Proves a `current` that is a link to an absolute path is followed as it is, and a key that is another host's is not used.
# Catches an absolute link joined to the root, or a pair whose key is not the certificate's used.
def test_an_absolute_current_link_is_followed_and_a_key_of_another_pair_is_refused() raises:
    var root = scratch(test_tmpdir(), "pki_absolute")
    var pki = TestPki()
    var log = RecordingLog()
    var source = PkiCertSource[RecordingLog](root, log.copy())
    var pair = pki.host_pair("web-1")
    var dir = _generation(root, 1, Optional[List[UInt8]](List[UInt8](pair.cert_pem.as_bytes())), Optional[List[UInt8]](pair.key_pkcs8_der.copy()))
    _ = unlink_if_there(join(root, "current"))
    symlink(dir, join(root, "current"))
    var state = source.current()
    assert_true(state.kind == CertState.ENROLLED)
    assert_equal(len(log.lines()), 0)
    var other = pki.host_pair("web-2")
    _ = _generation(root, 1, Optional[List[UInt8]](List[UInt8](other.cert_pem.as_bytes())), Optional[List[UInt8]](pair.key_pkcs8_der.copy()))
    var again = source.current()
    assert_true(again.kind == CertState.ENROLLED)
    assert_equal(len(log.lines()), 1)
    remove_tree(root)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
