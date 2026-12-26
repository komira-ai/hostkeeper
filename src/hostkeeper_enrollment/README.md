# hostkeeper_enrollment

The names enrollment deals in and the certificate authority, in Mojo: the port of the `names`, `validity` and `ca`
modules of the Rust crate `crates/hostkeeper-enrollment`, as step H7 of
[the design page](../../docs/design/mojo-hostkeeper.md). The store (`enroll`, `fs`) is step H10 and is not here. The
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
  certificate but its key. The server certificate names DNS names only: komira's certificate template has no IP
  subjectAltName yet.
- `key`: `CaFiles` (the two paths, which only the refusal texts name) and `CaError`. The CA's key and certificate are
  bytes: `Ca.make` (in `issue`) makes a key and its self-signed certificate (serial 1, valid 20 years) and the caller
  writes `key_pkcs8_der()` (mode 0600) and the bundle's certificate (0644); `Ca.load` takes the bytes the caller read and
  the two paths.
- `bundle`: `CaBundle`, the CA certificate with its SHA-256 (the value a daemon config pins) and `host_certificate`, which
  reads a certificate back as a host's (`HostCertificate`) only when this CA signed it and its subject is exactly
  `host:<id>`; and `PollBundle`.

Every refusal is a struct with a `kind` (a `comptime` constant per Rust variant) and a text word for word the Rust
`#[error]` text, but where the text carries komira's message (a key or certificate that is not DER: `CaError`'s
reason); a quoted input is written as Rust's `{:?}` writes it. It is raised with a typed `raises`. The public functions
take and return owned values only; no pointers.

The Rust crate's tests that need no more than this package are ported (`tests/`); `tests/test_rust_ca.mojo` loads the
CA key and certificates the Rust crate wrote and holds what this package issues to what the Rust CA issued, field by
field.

## Not ported, and why

- The store (`enroll`, `fs`) and the CA's file handling (`Ca::init` and `Ca::open` over the `Fs` port, with the key file's
  owner, mode and symbolic-link check; the `Io`, `KeyNotPrivate`, `Missing`, `Exists` and `BadPath` errors): they come with
  komira's trusted open (step K57) and the store (step H10), whose tests are their cases.
- IP addresses in the server certificate (`ServerNames.ips`): komira's `CertificateTemplate` has no IP subjectAltName
  yet, so `issue_server` takes DNS names alone. The Rust tests of the address half are not ported.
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

## Build files

`BUCK` builds the package with komira's `mojo_library`. `buck2 build //src/hostkeeper_enrollment:hostkeeper_enrollment`
runs every test of `tests/` and the examples above, and makes the package only once they all pass. The fixtures the
tests read are exported by `crates/hostkeeper-enrollment/BUCK` and named in `test_data`. `coverage_held` holds the
package's line coverage at komira's 99%.
