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

The modules, by what they serve:

- Requests and answers: `types` (`ApiRequest`, `ApiResponse`, `Header`, `Peer`, `Surface`), `grpc_status` (`GrpcStatus`, `GrpcAnswer`,
  the codes), `grpc_reply` (a `GrpcAnswer` as komira's `GrpcResponse` and back, the one-message framing), `refusal` (`Refusal`: a code
  and a token), `refusals` (the code and the token of every value of the refusal enums of `hostkeeper.operator.v1` and of the agent's
  `CoordinatorRefusal`), `limits` (the paths and the size limits), `answers` (the JSON answers the routes share), `utf8`.
- The router: `route` (`route`, `refresh_caches`, `ApiHandler`: the gRPC arm, the gateway, the repository route, the plain routes, in the
  Rust's order), `grpc_route` (the gRPC arm by path: the agent service on the heartbeat listener, the operator services on the control
  listener, every other path `UNIMPLEMENTED`), `plain_routes` (the JSON routes: the UI files, sign-in, heartbeat, desired, operator,
  status, version, convergence), `repository_route` (`GET /repositories/...` for the hosts of one group), `ui`, `health`,
  `version_route`, `status_types`, `status_build`, `status_json`, `convergence_json`.
- The agent service: `agent` (`agent_call`: Heartbeat, Enroll, Poll, Renew), `beat_map` (a gRPC `HeartbeatRequest` as the JSON heartbeat
  `hostkeeper_wire` reads, and as the typed heartbeat), `heartbeat_route` (`POST /v1/heartbeat`, the caller's admission, `beat` shared
  with gRPC, the final report of a retiring host), `enrolling` (`Enrolling`, `NoEnrolling`), `enrollment_port` (step H10's
  `Enrollment` as the `Enrolling` of an `Api`), `enrolled_seams` (the heartbeat's seams over an enrollment).
- The gateway: `gateway` (`gateway_answer`: one JSON call of an operator method), `gateway_methods` (the table of the unary methods of
  the services of `hostkeeper.operator.v1`, held to the `rpc` lines of the protos by a test), `gateway_request`, `gateway_response`
  (the body limit of each method and one typed decode and encode per method), `gateway_status` (the table of docs/gateway.md).
- The operator services: `operator_admit` (who may call a method: the operator token, a session with its CSRF header, CI's token),
  `operator_table` and `operator_pending` (the method table and the methods of later steps), `operator_set_desired`,
  `operator_releases`, `operator_services`, `operator_rollouts`, `operator_trusted`, `operator_enrollment`, `operator_layout_rpc`,
  `operator_repositories_rpc`, `operator_host_groups_rpc`, `operator_audit`, `operator_hosts`, `operator_users`,
  `operator_api_tokens`, `operator_support`, `hosts_show`, `report_status`, `report_plan`, `report_host`, `report_enums`, `not_yet`.
- Login and accounts: `login`, `login_routes` (`POST /v1/login`, `POST /v1/logout`, `GET /v1/session`, `POST /v1/password`, the cookie
  and CSRF rules), `sessions`, `login_limiter`, `passwords` (komira's Argon2id over NFKC, behind `HashSlots`), `bearer`, `tokens`,
  `operator_keys`, `account_store`, `account_builders`, `account_change`, `initial_admin`.
- The listeners: `listen` (`Listener`, `ListenerConfig`: HTTP/1.1 over TLS, an optional client certificate, the trusted proxies, a cap of
  connections), `accept`, `serve_http`, `proxy_protocol` (the PROXY v1 and v2 reader and the trusted ranges), `graceful`, `deadline`,
  `tls_source`, `tls_digest`, `reload` (`reload_all`: the TLS files, then the tokens file, then the keys file).
- For tests: `api` (`Api`, `ApiConfig`), `random` (`ApiRandom` and the counting and failing ones of a test), `testing` (`ApiRig`,
  `BareRig`, `FakeEnrolling`), `login_testing`, `replay` and `testing_replay` (the recorded-sequence engine of the frozen routes).

Differences from the Rust, each pinned by a test of this package:

- One lock: the listener serializes every call behind one `SpinMutex`, so a password hash (Argon2id, inside the lock) stalls the other
  calls for the hash time; the cap of `HashSlots` exists and is tested by taking slots in a test. The lanes of step H14 take the hashes
  out of the lock.
- `Releases.WaitConverged` answers at its first read and, when the wait is not over, with the outcome `DEADLINE` and the convergence
  read: it is never held, since the held call needs the h2 listener komira does not give.
- A stored Argon2i, Argon2d or `v=16` hash is read as a wrong password (komira reads only `$argon2id$v=19$`); `Passwords.new()` refuses
  m>262144, t>16 and p>16 (komira's caps); a password whose NFKC form is over 1024 bytes cannot be hashed.
- The authority of a sign-in request is its `Host` header alone (no HTTP/2 target); a call that changes a user ends that user's
  sessions in memory, so the Rust's `store_failed` after a change that was made has no counterpart.
- The gateway reads no descriptor pool: a field stated in both spellings is refused (the Rust takes the last), and an unknown refusal
  number is INTERNAL `unspecified`.
- The text of a tokens file that is not TOML is komira's parser's words, without the line and column frame of the Rust `toml` crate.
- `initial_admin` has no Postgres rows adapter (`PgAdmin`); the expired file is removed with `unlinkat`.
- The hosts' view leaves out what the Mojo coordinator does not hold yet: the remote login probe, full disk access, the ssh and
  console reports, maintenance, the counted-due and Xcode-due counts (steps H12 and H13) and an installer's drift.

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

