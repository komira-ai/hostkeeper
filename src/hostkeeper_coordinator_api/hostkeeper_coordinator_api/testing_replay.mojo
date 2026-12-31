# =============================================================================
# testing_replay.mojo -- the certificates the tests of the routes present as peers.
# =============================================================================
#
# The port of `updater_der` of crates/hostkeeper-coordinator/tests/support/mod.rs and of the stranger of
# src/grpc/tests/repository_serve.rs (`peer(&["dns:d1"])`): self-signed certificates whose subjectAltName carries the namespaces of
# a farm updater. A public module, since a test file cannot import a sibling test file.
#
# Differences from the Rust: the namespaces are `SanPrefixes` given by the caller (`updater_der` reads the default namespaces),
# and the key is a fresh P-256 key per certificate.
# =============================================================================

"""What this file holds: the DER of self-signed certificates a test presents as a client certificate."""

from crypto.cert import CertificateTemplate, P256PrivateKey, certificate_self_sign
from hostkeeper_wire.identity import SanPrefixes, UPDATER_ROLE

comptime _NOT_BEFORE: Int64 = 1_700_000_000
comptime _NOT_AFTER: Int64 = 1_800_000_000


def _signed(var uri_names: List[String], var dns_names: List[String]) raises -> List[UInt8]:
    var template = CertificateTemplate(UInt64(1), _NOT_BEFORE, _NOT_AFTER, String("test"))
    template.uri_names = uri_names^
    template.dns_names = dns_names^
    template.client_auth = True
    return certificate_self_sign(template, P256PrivateKey.generate())


def updater_der_in(role: String, host: String, prefixes: SanPrefixes) raises -> List[UInt8]:
    """The DER of a self-signed certificate of the updater `host` whose host role is `role`, in the namespaces `prefixes`."""
    var uris = List[String]()
    uris.append(String(prefixes.role(), String(UPDATER_ROLE)))
    uris.append(String(prefixes.host_role(), role))
    var names = List[String]()
    names.append(host.copy())
    return _signed(uris^, names^)


def updater_der(role: String, host: String) raises -> List[UInt8]:
    """The DER of a self-signed certificate of the updater `host` whose host role is `role`, in the default namespaces."""
    return updater_der_in(role, host, SanPrefixes.default())


def nameless_der(host: String) raises -> List[UInt8]:
    """The DER of a self-signed certificate that names only the DNS name `host`: it names no updater and no role."""
    var names = List[String]()
    names.append(host.copy())
    return _signed(List[String](), names^)
