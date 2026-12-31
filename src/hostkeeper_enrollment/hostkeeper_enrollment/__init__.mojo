"""`hostkeeper_enrollment`: the names enrollment deals in, certificate validity and the certificate authority, in Mojo
(docs/design/mojo-hostkeeper.md, steps H7 and H10), and the enrollment store. The port of the `names`, `validity`, `ca` and
`enroll` modules of the Rust crate `hostkeeper-enrollment`, module by module:

- `names`: `HostId`, `Role`, `ServiceName`, `KeyHash`, `MacAddress` and `BadName`.
- `validity`: `UnixClock`, `SystemClock` and `Window`.
- `profile`: the profile a certificate request is held to: `check_request`, `P256Key`, `VerifiedRequest`, `ProfileError`.
- `issue`: the CA and the certificates it signs: `Ca` (`make`, `load`, `issue_host`, `issue_server`), `Certificate`,
  `SignError` and the constants of the profiles.
- `key`: the CA's two files as far as this package names them: `CaFiles` and `CaError`.
- `bundle`: the CA certificate with its SHA-256, and a host certificate read back: `CaBundle`, `HostCertificate`,
  `PollBundle`.
- `records`, `record_key`, `memory_records`: the `Records` port of the store, its keys and records, and the records in memory.
- `conformance`, `conformance_flawed`: the suite every `Records` implementation runs, and the fake wrong in one way each.
- `rows`, `running_report`: the store's checked rows and views, and what a host's daemon said it runs.
- `store_core`, `store_errors`: the store, its decision loop and readers, and its errors.
- `store_post`, `store_approve`, `store_issue`, `store_nonce`, `store_reject`, `store_running`: the store's operations.
- `testing`: what the tests of the store and of the packages over it share.

The package reads no file: the caller reads the CA's two files (the owner and mode check of the key file comes with
komira's trusted open, step K57) and writes what `Ca.make` returns. The file records (`fs`) are not ported (Decision D5).
"""

from hostkeeper_enrollment.names import BadName, HostId, KeyHash, MacAddress, Role, ServiceName
from hostkeeper_enrollment.validity import SystemClock, UnixClock, Window
from hostkeeper_enrollment.profile import (
    CsrDefect,
    MAX_CSR_BYTES,
    P256Key,
    ProfileError,
    VerifiedRequest,
    check_request,
)
from hostkeeper_enrollment.key import CaError, CaFiles
from hostkeeper_enrollment.bundle import CaBundle, HostCertificate, PollBundle
from hostkeeper_enrollment.issue import (
    CA_COMMON_NAME,
    CA_SERIAL,
    CA_VALIDITY_SECS,
    Ca,
    Certificate,
    DEFAULT_HOST_ROLE_URI_PREFIX,
    HOST_ROLE,
    HOST_VALIDITY_SECS,
    SERVER_COMMON_NAME,
    SERVER_VALIDITY_CAP_SECS,
    SignError,
)
