# =============================================================================
# test_tls_roots.mojo -- the client's TLS roots: it verifies a server that
# chains to `--ca-bundle`, and refuses one that does not.
# =============================================================================
#
# `roots_config` (web.mojo) is the TLS configuration `https_web` builds the
# client on: it wipes the system's roots and trusts only the PEM it is given.
# Each test runs a real TLS handshake between a client made from it and a
# server holding komira's test leaf certificate (issued by komira's test root,
# with the name `localhost`), over a socketpair, the way komira's own TLS tests
# drive one (src/http_client/tests/test_L2_https_verify_pass.mojo): no network
# and no port. The fixtures are komira's, staged by the BUCK's `test_data`.
# =============================================================================

from std.pathlib import Path
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from http_core.tls import TLS_OUTCOME_DONE, TLS_OUTCOME_ERROR, TlsConfig, TlsConnection

from hostkeeper_coordinator_update._posix import close_fd, socket_pair
from hostkeeper_coordinator_update.ports import PortError
from hostkeeper_coordinator_update.web import https_web, roots_config


def _fixture(name: String) raises -> String:
    return Path("golden/" + name).read_text()


def _server_config() raises -> TlsConfig:
    var config = TlsConfig()
    config.load_cert(_fixture("leaf_cert.pem"), _fixture("leaf_key.pem"))
    var alpn = List[String]()
    alpn.append(String("http/1.1"))
    config.set_alpn_protocols(alpn^)
    return config^


def _handshake(roots_pem: String) raises -> Bool:
    """Whether a client made by `roots_config(roots_pem)` completes a TLS
    handshake with the leaf-certificate server; False when either side ends
    in an error."""
    var server_config = _server_config()
    var client_config = roots_config(roots_pem)
    var fds = socket_pair()
    var done = False
    try:
        var server = TlsConnection(server_config)
        server.bind_fd(fds[0])
        var client = TlsConnection.new_client(client_config)
        client.bind_fd(fds[1])
        client.set_server_name(String("localhost"))
        var server_done = False
        var client_done = False
        var failed = False
        # A handshake takes a few round trips; the bound only ends a test
        # that would otherwise never end.
        for _ in range(64):
            if not server_done:
                var o = server.handshake()
                if o == TLS_OUTCOME_ERROR:
                    failed = True
                    break
                server_done = o == TLS_OUTCOME_DONE
            if not client_done:
                var o = client.handshake()
                if o == TLS_OUTCOME_ERROR:
                    failed = True
                    break
                client_done = o == TLS_OUTCOME_DONE
            if server_done and client_done:
                break
        done = server_done and client_done and not failed
        _ = server^
        _ = client^
    finally:
        close_fd(fds[0])
        close_fd(fds[1])
    _ = server_config^
    _ = client_config^
    return done


# Proves: a client whose roots are the CA that issued the server's
# certificate completes the handshake: the configuration `https_web` uses
# verifies a server that chains to `--ca-bundle`. Catches: roots that are not
# added, or a configuration that cannot verify any server.
def test_a_client_verifies_a_server_that_chains_to_its_roots() raises:
    assert_true(_handshake(_fixture("root_ca.pem")))


# Proves: a client whose roots are another certificate refuses the same
# server: the system's roots are wiped and nothing but `--ca-bundle` is
# trusted. Catches: a client that keeps the system's roots, or that does not
# verify the server at all.
def test_a_client_refuses_a_server_that_does_not_chain_to_its_roots() raises:
    assert_false(_handshake(_fixture("smoke_cert.pem")))


# Proves: `https_web` builds its client over `roots_config` from a CA bundle
# (its refusal of a bundle with no certificate is in tests/test_https.mojo).
# Catches: a client that cannot be made from a good bundle.
def test_https_web_is_made_from_a_ca_bundle() raises:
    _ = https_web(_fixture("root_ca.pem"))


def test_roots_config_refuses_a_certificate_that_cannot_be_read() raises:
    """A PEM text that has the certificate markers but no readable certificate
    inside is refused by name, so the client never trusts nothing."""
    var got = PortError(String(), String())
    try:
        _ = roots_config("-----BEGIN CERTIFICATE-----\n!!not base64!!\n-----END CERTIFICATE-----\n")
    except e:
        got = e.copy()
    assert_equal(got.what, "TLS roots")
    assert_true(got.why.byte_length() > 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
