# hostkeeper_coordinator_api

The coordinator's listeners, agent service, JSON heartbeat route, gateway, operator services, login and accounts in Mojo: the port
of `grpc::route` of the Rust crate `hostkeeper-coordinator` and what it reaches, over the coordinator of
[`hostkeeper_coordinator_groups`](../hostkeeper_coordinator_groups), step H11 of [the design page](../../docs/design/mojo-hostkeeper.md); step H13
wires the SSH user CA and tunnels ([`hostkeeper_coordinator_ssh`](../hostkeeper_coordinator_ssh)) and the consoles
([`hostkeeper_coordinator_console`](../hostkeeper_coordinator_console)) into it.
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
  `PgLoginRows` are not ported). The alerts, the maintenance and Xcode calls and the hardware log (step H12) answer `UNIMPLEMENTED`
  (gRPC) and `501` (gateway) from one table that step shrinks. `Ssh/Tunnel`, a stream, is in no table and has no gateway method: it answers
  `UNIMPLEMENTED` on its gRPC path only, and its first half is `ssh_tunnel_open_call`.
- The two WebSockets are opened here: `GET /console/v1/stream/<session>` and `GET /v1/ssh/terminal?host=` answer their refusals or the
  `101`, and the listener, once it has written a `101` that carries an `Upgrade`, hands the connection (the TLS stream as a `PollStream`,
  with the bytes it read past the request) to `Handler.upgraded`, which runs the console stream or the terminal to its end
  (`run_upgrade`). The lanes that would run several at once are step H14's.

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
  `operator_table` and `operator_pending` (the method table and the methods of step H12), `operator_ssh` and `operator_console`
  (`Ssh` and `Console` over the signing, the tunnels and the console the `Api` holds), `operator_set_desired`,
  `operator_releases`, `operator_services`, `operator_rollouts`, `operator_trusted`, `operator_enrollment`, `operator_layout_rpc`,
  `operator_repositories_rpc`, `operator_host_groups_rpc`, `operator_audit`, `operator_hosts`, `operator_users`,
  `operator_api_tokens`, `operator_support`, `hosts_show`, `report_status`, `report_plan`, `report_host`, `report_enums`, `not_yet`.
- SSH, the terminal and the consoles: `credentials` (`ApiCredentials`: whether the credential an operator began under still holds, over the
  tokens, the accounts and the sessions), `ssh_tick` (the ticks of the tunnels and the terminal's step), `websocket_routes` (the openings of the
  console stream and of the terminal), `upgrades` (what a `101` hands the listener), `run_upgrade` (the connection after the `101`), `bmc_report` (the
  BMC a heartbeat reports).
- Login and accounts: `login`, `login_routes` (`POST /v1/login`, `POST /v1/logout`, `GET /v1/session`, `POST /v1/password`, the cookie
  and CSRF rules), `sessions`, `login_limiter`, `passwords` (komira's Argon2id over NFKC, behind `HashSlots`), `bearer`, `tokens`,
  `operator_keys`, `account_store`, `account_builders`, `account_change`, `initial_admin`.
- The listeners: `listen` (`Listener`, `ListenerConfig`: HTTP/1.1 over TLS, an optional client certificate, the trusted proxies, a cap of
  connections), `accept`, `serve_http`, `proxy_protocol` (the PROXY v1 and v2 reader and the trusted ranges), `graceful`, `deadline`,
  `tls_source`, `tls_digest`, `reload` (`reload_all`: the TLS files, then the tokens file, then the keys file, then the console files).
- For tests: `api` (`Api`, `ApiConfig`), `random` (`ApiRandom` and the counting and failing ones of a test), `testing` (`ApiRig`,
  `BareRig`, `FakeEnrolling`), `testing_attach` (a signing, tunnels and a console attached to a rig), `testing_upgrade` (a rig with users and a console, and the
  requests that open a stream), `login_testing`, `replay` and `testing_replay` (the recorded-sequence engine of the frozen routes).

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
- The hosts' view leaves out what the Mojo coordinator does not hold yet: the remote login probe, full disk access, the serial console
  report, maintenance, the counted-due and Xcode-due counts (step H12) and an installer's drift; it shows the SSH report.
- A `Console.Probe` is stepped to its end on the calling thread (and ends at a step cap with the close `coordinator_stopping` when the clock
  does not close its window), where the Rust's probe is dropped with its caller; the table of upgrades that wait for their connection holds
  at most 16 (a full table answers 503 `unavailable`, which the Rust has no counterpart for).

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


The tunnels and the consoles ask whether the credential an operator began under still holds; `ApiCredentials` answers over the tokens, the
accounts and the sessions as they were when it was made (`credentials_of` makes one from an `Api`). A token of the tokens file holds while
the file names the operator, and a session while its key is among the live ones; an API token also needs its stored record and an enabled
owner (`account_builders` builds the accounts):

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_coordinator_fleet.credential import Credential
from hostkeeper_coordinator_store.accounts import Accounts

from hostkeeper_coordinator_api.account_builders import with_user
from hostkeeper_coordinator_api.credentials import ApiCredentials
from hostkeeper_coordinator_api.login_testing import cheap_user
from hostkeeper_coordinator_api.tokens import OperatorTokens

var held = with_user(Accounts(), cheap_user("alice"))
var live = List[String]()
live.append("digest-1")
var view = ApiCredentials(OperatorTokens.single("a-token"), held^, live^)
assert_true(view.credential_holds("operator", Credential.token()))
assert_false(view.credential_holds("alice", Credential.token()))
assert_false(view.credential_holds("alice", Credential.api_token("gone")))
assert_true(view.credential_holds("alice", Credential.session("digest-1")))
assert_false(view.credential_holds("alice", Credential.session("digest-2")))
```
