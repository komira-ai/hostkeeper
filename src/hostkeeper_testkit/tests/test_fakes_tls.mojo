# =============================================================================
# test_fakes_tls.mojo -- the TLS peek of the enroll tests, held to what it records.
# =============================================================================
#
# The peek handshakes (offering h2), records the certificate chain and the SNI of each client and closes, so a client's
# call fails after the handshake. A client here is komira's `HttpClient` over its `ClientTlsConnector`, offering h2. The
# hang-up takes a connection and closes it, so a client's handshake fails.
# =============================================================================

from std.os import makedirs
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from http_client.client_tls import ClientIdentity

from hostkeeper_testkit.fakes_tls import start_hang_up, start_peek
from hostkeeper_testkit.loopback import lane
from hostkeeper_testkit.tls_client import TlsClient
from hostkeeper_testkit.tls_pki import TestPki
from runtime_paths import test_tmpdir


def _localhost() -> List[String]:
    var out = List[String]()
    out.append("localhost")
    return out^


def _scratch(name: String) raises -> String:
    var dir = test_tmpdir() + "/fakes_tls_" + name
    makedirs(dir, exist_ok=True)
    return dir^


def _fails(trust_pem: String, identity: Optional[ClientIdentity], url: String) raises -> Bool:
    """Whether a call of a new client to `url` fails (the peek answers nothing)."""
    var client = TlsClient(trust_pem, identity, True)
    try:
        _ = client.get(url)
    except:
        return True
    return False


# Proves the peek records the chain of a client that presents a certificate (leaf first, byte for byte) and the SNI,
# and of a client that presents none (an empty chain), one connection each in order, and that each call fails because
# the peek answers nothing. Catches a chain attributed to the wrong connection, or a peek that answers.
def test_the_peek_records_each_clients_chain_and_name() raises:
    var dir = _scratch("chains")
    var pki = TestPki()
    var identity = pki.server_identity(_localhost())
    var pair = pki.host_pair("web-1")
    var files = pki.write_pair(pair, dir, "host")
    var ca_file = pki.write_ca(dir, "ca.pem")
    var rt = lane()
    var peek = start_peek(rt, identity.cert_pem, identity.key_pem, Optional[String](ca_file.copy()), 2)
    var url = peek.endpoint() + "/"
    var plain_failed = _fails(pki.ca_pem(), Optional[ClientIdentity](), url)
    var with_pair = Optional[ClientIdentity](ClientIdentity(files.cert_path.copy(), files.key_path.copy()))
    var pair_failed = _fails(pki.ca_pem(), with_pair, url)
    var peeked = peek.finish()
    rt.shutdown()
    assert_true(plain_failed)
    assert_true(pair_failed)
    assert_equal(len(peeked), 2)
    assert_true(peeked[0].handshook)
    assert_equal(len(peeked[0].chain), 0)
    assert_equal(peeked[0].sni, "localhost")
    assert_true(peeked[1].handshook)
    assert_equal(len(peeked[1].chain), 1)
    assert_true(peeked[1].chain[0] == pair.cert_der)


# Proves a client that does not trust the certificate is recorded as not having shaken hands, and a peek that is
# cancelled before anyone dials gives nothing. Catches a refused handshake recorded as a connection that completed.
def test_a_refused_handshake_is_recorded_and_a_cancelled_peek_gives_nothing() raises:
    var pki = TestPki()
    var other = TestPki()
    var identity = pki.server_identity(_localhost())
    var rt = lane()
    var peek = start_peek(rt, identity.cert_pem, identity.key_pem, Optional[String](), 1)
    var failed = _fails(other.ca_pem(), Optional[ClientIdentity](), peek.endpoint() + "/")
    var peeked = peek.finish()
    assert_true(failed)
    assert_equal(len(peeked), 1)
    assert_false(peeked[0].handshook)
    assert_equal(len(peeked[0].chain), 0)

    var idle = start_peek(rt, identity.cert_pem, identity.key_pem, Optional[String](), 1)
    var nothing = idle.cancel()
    rt.shutdown()
    assert_equal(len(nothing), 0)


# Proves the hang-up takes the connection of a client and closes it, so the client's call fails, and counts it; and that a
# hang-up cancelled before anyone dials took nothing. Catches a hang-up that answers, or that counts a connection it never took.
def test_the_hang_up_takes_a_connection_and_closes_it() raises:
    var pki = TestPki()
    var rt = lane()
    var hang_up = start_hang_up(rt, 1)
    var failed = _fails(pki.ca_pem(), Optional[ClientIdentity](), hang_up.endpoint() + "/")
    var taken = hang_up.finish()
    assert_true(failed)
    assert_equal(taken, 1)

    var idle = start_hang_up(rt, 1)
    var nothing = idle.cancel()
    rt.shutdown()
    assert_equal(nothing, 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
