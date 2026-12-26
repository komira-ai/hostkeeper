"""`hostkeeper_enrollment`: the names enrollment deals in, certificate validity and the certificate authority, in Mojo
(docs/design/mojo-hostkeeper.md, step H7). The port of the `names`, `validity` and `ca` modules of the Rust crate
`hostkeeper-enrollment`, module by module:

- `names`: `HostId`, `Role`, `ServiceName`, `KeyHash`, `MacAddress` and `BadName`.
- `validity`: `UnixClock`, `SystemClock` and `Window`.
- `profile`: the profile a certificate request is held to: `check_request`, `P256Key`, `VerifiedRequest`, `ProfileError`.
- `issue`: the CA and the certificates it signs: `Ca` (`make`, `load`, `issue_host`, `issue_server`), `Certificate`,
  `SignError` and the constants of the profiles.
- `key`: the CA's two files as far as this package names them: `CaFiles` and `CaError`.
- `bundle`: the CA certificate with its SHA-256, and a host certificate read back: `CaBundle`, `HostCertificate`,
  `PollBundle`.

The package reads no file: the caller reads the CA's two files (the owner and mode check of the key file comes with
komira's trusted open, step K57) and writes what `Ca.make` returns. The enrollment store (`enroll`, `fs`) is step H10.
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
