# hostkeeper_coordinator_api

The coordinator's listeners, agent service, JSON heartbeat route, gateway, operator services, login and accounts in Mojo: the port
of `grpc::route` of the Rust crate `hostkeeper-coordinator` and what it reaches, over the coordinator of
[`hostkeeper_coordinator_groups`](../hostkeeper_coordinator_groups), step H11 of [the design page](../../docs/design/mojo-hostkeeper.md).
The Rust crate stays the one a release ships; this package is built and tested beside it. Each name is imported from the module
that defines it (`from hostkeeper_coordinator_api.types import ApiRequest`).

What the package serves, and what it does not:

- The routed entry point, `route` of `route`, takes an `ApiRequest` (a request read whole, the listener it came in on and its peer) and
  answers an `ApiResponse`, in the order the Rust `grpc::route` tries: a gRPC call, the operator's gateway, the heartbeat listener's
  routes, the plain routes. The listener of `listen` reads HTTP/1.1 over TLS from a connection and feeds it.
- gRPC over HTTP/2 with the caller's certificate is **not** served on a socket by this package: komira's `HttpServer` hands a gRPC
  method no peer certificate and has no HTTP dispatch over TLS beside it (design page, "What step H11 settled"). The gRPC methods
  of the agent and the operator services exist as functions that take the peer, and their tests call them; step H14 serves them
  when komira does.
- Start, the lanes, drain, the flags and the binding of the ports are step H14's. The password hashes run behind a cap of hashes at
  once (`HashSlots`) sized at start; the lane they run on is H14's.
- The sessions and the failed logins are held in memory: a restart signs every operator out (the Rust's Postgres rows
  `PgLoginRows` are not ported). The alerts, the maintenance and Xcode calls (step H12) and the SSH and console calls (step H13)
  answer `UNIMPLEMENTED` (gRPC) and `501` (gateway) from one table that those steps shrink.

Differences from the Rust, each pinned by a test of this package (the owners of the modules add the rest under this list as they land,
none left out silently):

- One lock: the listener serializes every call behind one `SpinMutex`, so a password hash (Argon2id, inside the lock) stalls the other
  calls for the hash time, and `HashSlots` can never be found busy by a second call; the cap exists and is tested by taking slots in a
  test. The lanes of step H14 take the hashes out of the lock.
- `Releases.WaitConverged` answers at its first read and, when the wait is not over, with the outcome `DEADLINE` and the convergence read
  (it is never held: the held call, `ConnectionWaits`, `Hold` and `Patience` need the h2 listener, which komira does not give). The
  tests that need a held connection (`grpc/tests/waits.rs`) are listed in ARCH of the step as explicit differences, not dropped.
- The Postgres rows of the login (`PgLoginRows`: `sessions`, `login_failures`, `login_gate` of migration 0025) are not used; the tables exist in the store.

The module list below grows as the modules of the step land. The foundation:

- `types` (`ApiRequest`, `ApiResponse`, `Header`, `Peer`, `Surface`), `grpc_status` (`GrpcStatus`, `GrpcAnswer`, the codes),
  `refusal` (`Refusal`: a code and a token), `limits` (the paths and the size limits), `enrolling` (`Enrolling`, `NoEnrolling`),
  `random` (`ApiRandom`: the random bytes of sessions, tokens and temporary passwords, and the counting and failing ones of a test),
  `api` (`Api`, `ApiConfig`: the coordinator and what its routes read and change; `now` and `unix_now`), `testing` (`ApiRig` and `BareRig`,
  `TestApi` and `BareApi`, `FakeEnrolling`), and the shells the groups of the step fill in: `sessions`, `login_limiter`, `passwords`,
  `tokens`, `operator_keys`, `account_store`, `initial_admin`, `health`.

A request is built with the rig and carries its bearer and its body:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_coordinator_api.testing import ApiRig
from hostkeeper_coordinator_api.types import Surface

var rig = ApiRig()
var request = rig.request("POST", "/v1/operator", Surface(Surface.CONTROL), '{"action":"halt"}', Optional[String]("token"))
assert_equal(request.header("authorization").value(), "Bearer token")
assert_equal(rig.api.now(), UInt64(1000))
```

<!-- EXAMPLES: each group adds the examples of its modules below this line, one fenced block each; they run as tests. -->
