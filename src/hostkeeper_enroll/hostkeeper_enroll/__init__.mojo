"""`hostkeeper_enroll`: how a host gets and renews its certificate, in Mojo (docs/design/mojo-hostkeeper.md, step H18).
The port of the Rust crate `hostkeeper-enroll`, module by module. Every module is imported by its path
(`from hostkeeper_enroll.wire import RequestId`); this file names the ones a program reaches first.

- `wire`: the requests and answers of enrollment, the ids, the claims, the port to the coordinator (`CoordinatorEnroll`)
  and `poll_message`. `key`: the host's P-256 key and its entropy. `validity`: the wall clock and the three questions the
  package asks it. `verify`: every check an issued certificate must pass.
- `store_types`, `store`, `_files`: the pki directory (`PkiDir`), its lock, its generations, its faults. `trust`: the
  trusted open. `managed`: a Mac's managed preferences. `claims`, `bmc`: what a Linux host or a Mac says about itself.
- `renewal`: what the loop last said of the certificate, for the heartbeat. `enroller_types`, `enroller`: the settings,
  the ports, the outcome of a step, the error, and the `Enroller` with its loop.
- `convert`, `probe`, `grpc`: the gRPC client of enrollment (`GrpcEnroll`) over komira's `grpc`, and where it gets the
  coordinator's CA (`CaProbe`): in production `handshake_client`, whose `HandshakeProbe` reads it from the coordinator's
  TLS handshake, as the Rust probe does.
- `fakes`, `fakes_coordinator`: what the tests of the enroller stand on, a world of one test with an in-memory coordinator.

Not ported: the dial of the heartbeat's `SecureDial` (the endpoint is dialed by komira's own connector), IPv6 endpoints
(komira resolves IPv4 only at the pin), the Tokio runtime and `GrpcError::Runtime`, and the error `describe` of causes
(a Mojo error is its text, which already holds its cause).
"""

from hostkeeper_enroll.enroller import Enroller, RunHooks, describe, read_held
from hostkeeper_enroll.enroller_types import (
    EnrollError,
    Enrollment,
    Identity,
    NOT_ENROLLED,
    Outcome,
    Ports,
    ProtocolError,
    RETRY_SECS,
    Settings,
    StepResult,
)
from hostkeeper_enroll.renewal import Renewal, RenewalState
