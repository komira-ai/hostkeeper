# hostkeeper_enroll

How a host gets and renews its certificate, in Mojo (docs/design/mojo-hostkeeper.md, step H18). The port of
`crates/hostkeeper-enroll`, module by module; the Rust crate stays until the Mojo daemon replaces it. Every module is imported
by its path: `from hostkeeper_enroll.wire import RequestId`.

## Modules

- `wire`: the requests and answers of enrollment, `RequestId`, `HostId`, `Reason`, the claims, `MacNonce`, the port to the
  coordinator (`CoordinatorEnroll`) and `poll_message`, the bytes a poll signs.
- `key`: the host's P-256 key (`HostKey`) and its entropy port. `validity`: the wall clock and the three questions the package
  asks it. `verify`: every check an issued certificate must pass (`Refusal`, `verify`, `certifies`).
- `store_types`, `store`, `_files`, `trust`: the pki directory (`PkiDir`), its lock, its generations, its injected faults and
  the trusted open. `managed`: a Mac's managed preferences and the nonce they hold. `claims`, `bmc`: what a Linux host or a Mac
  says about itself.
- `renewal`: what the loop last said of the certificate, for the heartbeat. `enroller_types`, `enroller`: the settings, the
  ports, the outcome of a step, `EnrollError`, and the `Enroller` with its loop.
- `convert`, `probe`, `grpc`: the gRPC client of enrollment (`GrpcEnroll`) and where it gets the coordinator's CA (`CaProbe`):
  in production `handshake_client`, whose `HandshakeProbe` reads the CA from the chain the coordinator presents in a TLS
  handshake that sends nothing, as the Rust probe does.
- `date`, `_certs`, `_der`: private helpers (a civil date, the certificates of a PEM text, a small DER reader; `_der_write`, the DER elements `testcerts` writes).
- `fakes`, `fakes_coordinator`: what the tests stand on: a `World` (a scratch directory, an in-memory coordinator, the fake
  clocks), the entropy, claims and managed-preferences fakes, and `ScriptedHooks` for the loop. They are part of the library;
  `test_fakes` holds them to their own contract.
- `testcerts`: certificates written by hand, each wrong in one way (`CertSpec`, `TestCa`), signed with the enroller's own
  P-256 signing and DER wrap. It is a test-support module of the library like the fakes.

## Not ported

- The heartbeat's `SecureDial` and the Tokio runtime (`GrpcError::Runtime`): the endpoint is dialed by komira's own connector,
  which resolves IPv4 only, and so is the probe: it dials that one address, where the Rust probe went on to the next
  address of the coordinator's reach when an address presented a chain it refused.
- The Rust test `a_mac_that_presents_a_nonce_still_waits_for_an_operator_at_the_coordinators_own_enrollment`: it runs the
  coordinator's `Enrollment`, step H10. The enroller's side of the nonce is proven in `test_nonce`.
- The error `describe` of causes: a Mojo error is its text, which holds its cause.

## Decisions

- Mojo has no closures over test state and no `Arc`: the Rust closures of the fakes are data (`IssueSpec`, `Action`) and the
  hooks of the loop are the trait `RunHooks`; shared state is an `ArcPointer` behind komira's `SpinMutex`.
- The Rust `Error` is `EnrollError`. Its constructors are `from_store`, `from_key`, `from_claims`, `from_transport`,
  `from_protocol` and `from_refusal`, because `store`, `key`, `claims`, `transport`, `protocol` and `refusal` are its fields.
- `testcerts` (and its private `_der_write`) ships in the library, as a test-support module like the fakes, because the
  fakes issue their certificates through it; a library cannot reach a `test_deps` package from its own modules, and the
  stand-in servers of `hostkeeper_testkit` stay in `test_deps` (the tests alone use them).
- `Enroller.open()` takes the whole `Ports` bundle, so one call names every port a test may replace.

## Examples

A request id is 64 lower-case hex digits and nothing else:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_enroll.wire import RequestId

assert_true(Bool(RequestId.parse(String("a") * 64)))
assert_true(not Bool(RequestId.parse(String("A") * 64)))
assert_true(not Bool(RequestId.parse(String("a") * 63)))
```

A host id has its grammar:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_enroll.wire import HostId

assert_equal(HostId.new("web-1").value().as_str(), "web-1")
assert_true(not Bool(HostId.new("../web")))
```

An enroller posts its request, waits for the coordinator's approval, and stores the certificate it is issued. Here it runs
against the package's fakes: a coordinator in memory, and a pki directory in a scratch directory:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_enroll.enroller_types import Outcome
from hostkeeper_enroll.fakes import World
from hostkeeper_enroll.fakes_coordinator import HOST

var world = World.new("readme-enroll")
var enroller = world.open()
assert_true(enroller.run_once() == Outcome.pending())
assert_equal(len(world.coordinator.enrolls()), 1)
world.coordinator.approve(String(HOST))
assert_equal(enroller.run_once().kind, Outcome.ENROLLED)
assert_true(world.current_is("gen-1"))
```

The real client of the contract, `GrpcEnroll`, needs a coordinator to dial. Its tests run it against the stand-in coordinator
of `hostkeeper_testkit` on loopback (`tests/test_grpc_calls.mojo`, `tests/test_stand_in_coordinator.mojo`).
