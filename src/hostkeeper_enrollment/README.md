# hostkeeper_enrollment

The names enrollment deals in, the certificate authority and the enrollment store, in Mojo: the port of the `names`,
`validity`, `ca` and `enroll` modules of the Rust crate `crates/hostkeeper-enrollment`, as steps H7 and H10 of
[the design page](../../docs/design/mojo-hostkeeper.md). The file records (`fs`) are not ported. The
package reads no file and opens no socket: the CA's key file is read by the caller (its owner and mode check comes with
komira's trusted open, step K57), and the only clock is the one the caller gives. Every key, signature and certificate is
komira's `crypto` over aws-lc; no cryptographic code is written here.

What it holds, by module:

- `names`: `HostId`, `Role` and `ServiceName` (each `parse` raises `BadName`, whose text is the Rust crate's word for
  word), `KeyHash` (the SHA-256 of a SubjectPublicKeyInfo; one lower-case hex spelling, a constant-time comparison) and
  `MacAddress` (six octets read in every spelling, written lower-case and colon-separated).
- `validity`: the `UnixClock` trait, `SystemClock`, and `Window.from_now`, the seconds a certificate is valid for from
  now, `None` when its end does not fit a certificate (past the year 9999, or past `u64`).
- `profile`: what a certificate request must be (`check_request`: at most `MAX_CSR_BYTES`, one DER PKCS#10 request, an
  uncompressed P-256 key, its self-signature, one common name `host:<id>`) and the one key type the CA signs
  (`P256Key`). A refusal is a `ProfileError` with the refusal token the coordinator answers with.
- `issue`: `Ca`, which signs a host's client certificate (`issue_host`, at most `HOST_VALIDITY_SECS`) and the
  coordinator's server certificate (`issue_server`, at most `SERVER_VALIDITY_CAP_SECS`) under the profiles of design
  4.4, the clock read once per certificate; a refusal is a `SignError`. Nothing of a request is copied into a
  certificate but its key. The server certificate names the DNS names asked for and then the IP addresses asked for
  (hostkeeper_config's `IpAddr`: the addresses a daemon dials the coordinator by), each in the order given.
- `key`: `CaFiles` (the two paths, which only the refusal texts name) and `CaError`. The CA's key and certificate are
  bytes: `Ca.make` (in `issue`) makes a key and its self-signed certificate (serial 1, valid 20 years) and the caller
  writes `key_pkcs8_der()` (mode 0600) and the bundle's certificate (0644); `Ca.load` takes the bytes the caller read and
  the two paths.
- `bundle`: `CaBundle`, the CA certificate with its SHA-256 (the value a daemon config pins) and `host_certificate`, which
  reads a certificate back as a host's (`HostCertificate`) only when this CA signed it and its subject is exactly
  `host:<id>`; and `PollBundle`.

- `records`: the `Records` port the store keeps its state through, and the constants the store shares.
- `record_key`: the keys of the store's records, the records themselves, and what a decision saw of them.
- `memory_records`: the records in memory, with injected failures and interleaved writers, for tests that need no database.
- `conformance`: the contract of `Records` as a suite every implementation's tests run; `conformance_flawed`: the fake, wrong
  in one way each, for the suite's own test.
- `rows`: the store's checked rows and the views the store answers with; `running_report`: what a host's daemon said it runs,
  and its comparison.
- `store_core`: the store itself, the decision that retries over a raced write, the checked loaders and the readers;
  `store_errors`: its errors, with the Rust text word for word.
- The operations, each over `store_core`: `store_post` (post a request, hand out serials), `store_approve`, `store_issue`
  (a certificate and the signed poll nonce), `store_nonce` (Mac nonces), `store_reject` (reject, expire, deny, retire) and
  `store_running` (what the heartbeat path tells of a host).
- `testing`: what the tests of the store, and of the packages over it, share.

Every refusal is a struct with a `kind` (a `comptime` constant per Rust variant) and a text word for word the Rust
`#[error]` text, but where the text carries komira's message (a key or certificate that is not DER: `CaError`'s
reason); a quoted input is written as Rust's `{:?}` writes it. It is raised with a typed `raises`. The public functions
take and return owned values only; no pointers.

The Rust crate's tests that need no more than this package are ported (`tests/`); `tests/test_rust_ca.mojo` loads the
CA key and certificates the Rust crate wrote and holds what this package issues to what the Rust CA issued, field by
field.

## Not ported, and why

- The file records (`fs`, `FileRecords`): the Mojo coordinator serves Postgres only (Decision D5); the in-memory records take
  the failures the Rust tests inject through a file system.
- The CA's file handling (`Ca::init` and `Ca::open` over the `Fs` port, with the key file's owner, mode and symbolic-link
  check; the `Io`, `KeyNotPrivate`, `Missing`, `Exists` and `BadPath` errors): it comes with komira's trusted open
  (step K57).
- `ServerNames`, the Rust struct of the server certificate's DNS names and IP addresses: `issue_server` takes the two
  lists as two arguments, so there is no struct with no other use.
- The `Signer` trait (one implementation, rule R9), and the `subjectKeyIdentifier` and `authorityKeyIdentifier`
  extensions rcgen adds on its own (nothing of this repository reads either; `tests/test_rust_ca.mojo` names them).
- The Rust `Debug` forms (`KeyHash(..)`, `MacAddress(..)`): a value writes as itself.

## Examples

Names are read by their grammars, and refused with the text the Rust crate gives:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_enrollment.names import BadName, HostId, MacAddress

assert_equal(HostId.parse("web-1").as_str(), "web-1")
assert_equal(String(MacAddress.parse("0C-C4-7A-1F-AB-02")), "0c:c4:7a:1f:ab:02")
assert_true(MacAddress.parse("0c:c4:7a:00:00:01").is_universal_unicast())
assert_false(MacAddress.parse("02:42:ac:11:00:02").is_universal_unicast())

var text = String()
try:
    _ = HostId.parse("Web_1")
except e:
    text = String(e)
assert_equal(
    text,
    'host id "Web_1" does not match its grammar (1 to 63 of a-z, 0-9 and -, not starting or ending with -)',
)
```

Roles, service names and key hashes are read the same way; a key hash is the SHA-256 of a public key's DER, spelled as
64 lower-case hex digits and compared in constant time, and a MAC address is read in every spelling:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from crypto.cert import P256PrivateKey

from hostkeeper_enrollment.names import HostId, KeyHash, MacAddress, Role, ServiceName
from hostkeeper_enrollment.profile import P256Key

assert_equal(Role.parse("web-frontend").as_str(), "web-frontend")
assert_true(Role.parse("api") < Role.parse("web"))
assert_true(HostId.parse("web-1") < HostId.parse("web-2"))
assert_equal(ServiceName.parse("hostkeeper.web_1-a").as_str(), "hostkeeper.web_1-a")
assert_equal(String(ServiceName.parse("nginx")), "nginx")

var role_text = String()
try:
    _ = Role.parse("-web")
except e:
    role_text = String(e)
assert_equal(
    role_text,
    'role "-web" does not match its grammar (1 to 32 of a-z, 0-9 and -, not starting or ending with -)',
)

var service_text = String()
try:
    _ = ServiceName.parse(".hidden")
except e:
    service_text = String(e)
assert_equal(
    service_text,
    'service name ".hidden" does not match its grammar (1 to 255 of A-Z, a-z, 0-9, ., _ and -, not beginning with - or .)',
)

var spki = P256PrivateKey.generate().public_key_der()
var digest = KeyHash.of_spki(Span(spki))
var digest_hex = digest.to_hex()
assert_equal(len(digest_hex.as_bytes()), 64)
assert_true(P256Key.from_spki(Span(spki)).key_hash() == digest)

var parsed = KeyHash.from_hex(digest_hex)
assert_true(parsed.value() == digest)
assert_true(digest.equals_in_constant_time(parsed.value()))
# Only the lower-case spelling is a hash.
assert_false(Bool(KeyHash.from_hex(String("A") * 64)))

var bytes = digest.as_bytes()
assert_equal(len(bytes), 32)
assert_true(KeyHash.from_bytes(Span(bytes)).value() == digest)
_ = bytes.pop()
assert_false(Bool(KeyHash.from_bytes(Span(bytes))))

var octets = MacAddress.parse("0c:c4:7a:1f:ab:02").octets()
assert_equal(len(octets), 6)
assert_equal(octets[0], UInt8(0x0C))
assert_equal(octets[5], UInt8(0x02))
assert_true(MacAddress.parse("0cc47a1fab02") == MacAddress.parse("0C-C4-7A-1F-AB-02"))
```

A window of the time asked from now, and none where a certificate cannot hold it:

<!-- mojo-hidden from std.testing import assert_equal, assert_false -->
```mojo
from hostkeeper_enrollment.validity import Window

var window = Window.from_now(1_800_000_000, 604_800)
assert_equal(window.value().not_before, UInt64(1_800_000_000))
assert_equal(window.value().not_after, UInt64(1_800_604_800))
# The year 10000 does not fit a certificate's time.
assert_false(Bool(Window.from_now(253_402_300_799, 1)))
```

A request is held to the profile, and its key and the id its subject names are read from it:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from crypto.cert import P256PrivateKey, csr_build

from hostkeeper_enrollment.profile import ProfileError, check_request

var key = P256PrivateKey.generate()
var request = csr_build(key, "host:pending")
var verified = check_request(Span(request))
assert_equal(verified.subject_id().as_str(), "pending")
assert_true(verified.key().spki_der() == key.public_key_der())

var other = csr_build(key, "pending")
var token = String()
try:
    _ = check_request(Span(other))
except e:
    token = e.token()
assert_equal(token, "bad_csr")
```

A key that is not an uncompressed P-256 key is refused with its own token, and a key checks a signature of a message
(a signature that is not one is not accepted):

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from crypto.cert import P256PrivateKey

from hostkeeper_enrollment.profile import MAX_CSR_BYTES, P256Key

assert_equal(MAX_CSR_BYTES, 4096)

var not_a_key: List[UInt8] = [1, 2, 3]
var token = String()
try:
    _ = P256Key.from_spki(Span(not_a_key))
except e:
    token = e.token()
assert_equal(token, "key_not_p256")

var spki = P256PrivateKey.generate().public_key_der()
var key = P256Key.from_spki(Span(spki))
var point = key.point()
assert_equal(len(point), 65)
assert_equal(point[0], UInt8(4))
assert_true(key.spki_der() == spki)

var message = String("hostkeeper")
var not_a_signature: List[UInt8] = [1, 2, 3]
assert_false(key.verify(message.as_bytes(), Span(not_a_signature)))
```

A CA makes its key and certificate, and signs a host's client certificate for the approved id; the certificate's bytes and
the fingerprint a daemon config pins come from the bundle:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from crypto.cert import P256PrivateKey

from hostkeeper_enrollment.issue import Ca, HOST_VALIDITY_SECS
from hostkeeper_enrollment.names import HostId
from hostkeeper_enrollment.profile import P256Key
from hostkeeper_enrollment.validity import SystemClock

var ca = Ca[SystemClock].make(SystemClock())
var spki = P256PrivateKey.generate().public_key_der()
var host_key = P256Key.from_spki(Span(spki))
var certificate = ca.issue_host(HostId.parse("web-1"), host_key, HOST_VALIDITY_SECS, 2)
assert_equal(certificate.not_after - certificate.not_before, HOST_VALIDITY_SECS)
assert_equal(len(ca.bundle().sha256_hex().as_bytes()), 64)

var read = ca.bundle().host_certificate(Span(certificate.der))
assert_equal(read.value().host_id.as_str(), "web-1")
assert_true(read.value().key == host_key)
```

A CA that starts from the bytes its caller read (`Ca.load`), and signs the coordinator's server certificate for DNS names
and an IP address under the cap; the clock is the caller's (`UnixClock`), here a fixed one. A refusal names the file it is about, and the
CA's constants are the ones the Rust crate holds:

```mojo module
from std.testing import assert_equal, assert_false, assert_true

from crypto.cert import P256PrivateKey, match_hostname, x509_parse_certificate

from hostkeeper_config.ip import IpAddr
from hostkeeper_enrollment import (
    CA_COMMON_NAME,
    CA_SERIAL,
    CA_VALIDITY_SECS,
    Ca,
    CaBundle,
    CaFiles,
    DEFAULT_HOST_ROLE_URI_PREFIX,
    HOST_ROLE,
    HOST_VALIDITY_SECS,
    HostId,
    P256Key,
    PollBundle,
    SERVER_COMMON_NAME,
    SERVER_VALIDITY_CAP_SECS,
    UnixClock,
)


struct FixedClock(Copyable, Movable, UnixClock):
    var unix_secs: UInt64

    def __init__(out self, now: UInt64):
        self.unix_secs = now

    def now_unix(self) -> UInt64:
        return self.unix_secs


def main() raises:
    assert_equal(CA_COMMON_NAME, "hostkeeper CA")
    assert_equal(SERVER_COMMON_NAME, "hostkeeper coordinator")
    assert_equal(HOST_ROLE, "host")
    assert_equal(DEFAULT_HOST_ROLE_URI_PREFIX, "urn:hostkeeper:host-role:")
    assert_equal(CA_SERIAL, UInt64(1))
    assert_equal(CA_VALIDITY_SECS, UInt64(20 * 365 * 24 * 60 * 60))

    var ca = Ca[FixedClock].make(FixedClock(1_800_000_000))
    var key_der = ca.key_pkcs8_der()
    var certificate_der = ca.bundle().certificate_der()
    var files = CaFiles("ca.key", "ca.crt")

    var loaded = Ca[FixedClock].load(files, key_der, certificate_der, FixedClock(1_800_000_100))
    assert_true(loaded.bundle() == ca.bundle())
    assert_true(CaBundle.of(certificate_der.copy()) == ca.bundle())
    assert_equal(len(ca.bundle().sha256()), 32)
    assert_equal(loaded.bundle().sha256_hex(), ca.bundle().sha256_hex())

    # Another CA's key does not go with this certificate.
    var other = Ca[FixedClock].make(FixedClock(1_800_000_000))
    var text = String()
    try:
        _ = Ca[FixedClock].load(files, other.key_pkcs8_der(), certificate_der, FixedClock(1_800_000_100))
    except e:
        text = String(e)
    assert_equal(text, "the CA certificate ca.crt does not carry the CA key's public key")

    var spki = P256PrivateKey.generate().public_key_der()
    var server_key = P256Key.from_spki(Span(spki))
    var dns: List[String] = ["hostkeeper.example", "coordinator.test"]
    var ips = List[IpAddr]()
    ips.append(IpAddr.parse("192.0.2.7").value().copy())
    var server = loaded.issue_server(server_key, dns, ips, SERVER_VALIDITY_CAP_SECS, 3)
    assert_equal(server.serial, UInt64(3))
    var parsed = x509_parse_certificate(Span(server.der))
    assert_true(match_hostname(parsed, "coordinator.test"))
    assert_true(match_hostname(parsed, "192.0.2.7"))
    assert_false(match_hostname(parsed, "192.0.2.8"))
    assert_equal(server.not_before, UInt64(1_800_000_100))
    assert_equal(server.not_after - server.not_before, SERVER_VALIDITY_CAP_SECS)
    # A server certificate names no host.
    assert_false(Bool(loaded.bundle().host_certificate(Span(server.der))))

    var over = String()
    try:
        _ = loaded.issue_server(server_key, dns, ips, SERVER_VALIDITY_CAP_SECS + 1, 4)
    except e:
        over = e.token().value()
    assert_equal(over, "validity_over_cap")

    var empty = String()
    try:
        _ = loaded.issue_server(server_key, List[String](), ips, 3600, 4)
    except e:
        empty = String(e)
    assert_equal(empty, "a server certificate needs at least one DNS name")

    # A host certificate names its host role under the prefix the coordinator is given, and a poll carries it with the CA.
    var branded = loaded^.with_host_role_uri_prefix("urn:example.test:host-role:")
    var host_id = HostId.parse("web-1")
    var certificate = branded.issue_host(host_id, server_key, HOST_VALIDITY_SECS, 5)
    var poll = PollBundle(certificate.der.copy(), host_id, branded.bundle())
    assert_equal(poll.host_id.as_str(), "web-1")
    assert_true(poll.ca.copy() == ca.bundle())
    assert_true(poll.ca.host_certificate(Span(poll.certificate_der)).value().host_id == host_id)
```

The store keeps its state through a `Records` port; over `MemoryRecords` it needs no database. A request is posted, waits for an
operator, is approved as a host, and a denied host reads as denied:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.store_approve import approve
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_enrollment.store_post import post
from hostkeeper_enrollment.store_reject import deny
from hostkeeper_enrollment.testing import NOW, HostKey, decision, host_id, new_request

var store = EnrollmentStore[MemoryRecords](MemoryRecords())
var key = HostKey.new()
var posted = post(store, new_request(key, "machine-1"), NOW)
assert_equal(posted.view.state, "pending")
assert_equal(len(store.pending(NOW)), 1)

var id = key.key_hash()
_ = approve(store, id, id, decision("web-1", False), NOW)
assert_equal(store.request(id, NOW).value().state, "approved")
assert_equal(len(store.pending(NOW)), 0)

assert_true(not store.is_denied(host_id("web-1")))
assert_true(deny(store, host_id("web-1")))
assert_true(store.is_denied(host_id("web-1")))
```

## Build files

`BUCK` builds the package with komira's `mojo_library`. `buck2 build //src/hostkeeper_enrollment:hostkeeper_enrollment`
runs every test of `tests/` and the examples above, and makes the package only once they all pass. The fixtures the
tests read are exported by `crates/hostkeeper-enrollment/BUCK` and named in `test_data`. `coverage_held` holds the
package's line coverage at komira's 99%.
