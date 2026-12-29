# hostkeeper_coordinator_enrollment

The coordinator's enrollment in Mojo: the port of the `enrollment` module of the Rust crate `hostkeeper-coordinator`
(`crates/hostkeeper-coordinator/src/enrollment`), step H10 of [the design page](../../docs/design/mojo-hostkeeper.md). The Rust
crate stays the one a release ships; this package is built and tested beside it. Each name is imported from the module that
defines it (`from hostkeeper_coordinator_enrollment.rpc import Method`).

- The core: `enrollment` (`Enrollment`: the store, the CA, the clock, the ops port, the random source and the poll nonces; the
  calls `enroll`, `poll`, `renew` and `call`; the heartbeat path's marks), `rpc` (`Method`, `MAX_MESSAGE_BYTES`, the decoding),
  `groups` (the host group an approval or an inventory record names), `identity` (who a client certificate names and whether the host is admitted), `host_names` (a host id as the store and as the
  wire spell it), `posted` (a pending request tried against the host inventory), `errors` (`RpcError`, its gRPC code and the
  refusal each store error is told as), `random` (the source of the poll nonces and the nonces given), `server_file` (the
  decision on the server certificate file and its PEM).
- The operator's side: `ops` (the port the audit and the inventory go through, and its fake), `inventory_match`, `approve`,
  `approve_parts` (what an approval and an approval by record share), `by_record`, `by_record_parts` (approval by the inventory, over the store and the ops port), `pending_list`, `reject`, `expiry`.
- For tests: `testing` (a `Rig` over the fakes, the requests of a host, a host enrolled in one call).

The differences from the Rust a user of the package meets:

- The server certificate file is the listener's: `ServerFile.keep` decides over its bytes and gives the bytes to write
  (`server_file`). Its names are DNS names alone: komira's certificates carry no IP address names.
- A call that changes something takes `mut self`: there are no threads in this step.
- The host groups an approval places by are given to each call that approves, not held by the enrollment.

Examples run as tests, over the fakes.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_coordinator_enrollment.errors import RpcError
from hostkeeper_coordinator_enrollment.rpc import MAX_MESSAGE_BYTES, Method, all_methods
from hostkeeper_proto.agent import CoordinatorRefusal

assert_equal(len(all_methods()), 3)
assert_true(all_methods()[0] == Method(Method.ENROLL) and all_methods()[2] == Method(Method.RENEW))

assert_equal(Method(Method.POLL).path(), "/hostkeeper.agent.v1.Coordinator/Poll")
assert_true(Method(Method.RENEW).needs_certificate())
assert_true(not Method(Method.ENROLL).needs_certificate())
assert_equal(MAX_MESSAGE_BYTES, 8192)

var refused = RpcError.refused(CoordinatorRefusal(CoordinatorRefusal.COORDINATOR_REFUSAL_FORBIDDEN))
assert_equal(refused.code(), 7)
assert_equal(RpcError.malformed().code(), 3)
assert_equal(RpcError.internal().code(), 13)
```

A server certificate is renewed when a third of its life is left:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_coordinator_enrollment.server_file import server_due

assert_equal(server_due(0, 300), 200)
```

A poll nonce is taken once:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_coordinator_enrollment.random import FixedRandom, Nonces
from hostkeeper_enrollment.names import KeyHash

var random = FixedRandom()
var nonces = Nonces()
var id = KeyHash.from_hex(String("ab") * 32).value().copy()
var nonce = nonces.take(random, id).value().copy()
assert_equal(len(nonce), 32)
assert_true(nonces.accept(id, Span(nonce)))
assert_true(not nonces.accept(id, Span(nonce)))
```

An `Enrollment` over the store, a CA, a clock, the ops port and a random source answers a host's `Enroll` and `Poll`; once an
operator approves the request (`approve`, audited through the ops port), a signed poll takes the certificate, and the certificate names the host:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_coordinator_enrollment.approve import approve
from hostkeeper_coordinator_enrollment.enrollment import Enrollment
from hostkeeper_coordinator_enrollment.identity import Admission, identity_of
from hostkeeper_coordinator_enrollment.ops import MemoryOps
from hostkeeper_coordinator_enrollment.random import FixedRandom
from hostkeeper_coordinator_enrollment.testing import approval, enroll_request
from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_enrollment.issue import Ca
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_enrollment.testing import NOW, HostKey, SettableClock
from hostkeeper_proto.agent import EnrollState, PollRequest

var clock = SettableClock(NOW)
var enrollment = Enrollment[MemoryRecords, SettableClock, MemoryOps, FixedRandom](
    EnrollmentStore[MemoryRecords](MemoryRecords()),
    Ca[SettableClock].make(clock.copy()),
    clock.copy(),
    MemoryOps(),
    FixedRandom(),
)
var key = HostKey.new()
var answer = enrollment.enroll(enroll_request(key, "machine-1"))
assert_equal(answer.state.number(), EnrollState.ENROLL_STATE_PENDING)

var id = key.key_hash()
_ = approve(enrollment, approval(key, "web-1"), Optional[HostGroups](), "operator")
var challenge = enrollment.poll(PollRequest(id.to_hex(), List[UInt8](), List[UInt8]()))
var issued = enrollment.poll(PollRequest(id.to_hex(), challenge.nonce.copy(), key.sign_poll(id, Span(challenge.nonce))))
var admitted = identity_of(enrollment, Span(issued.certificate_der))
assert_true(admitted.kind == Admission.ADMITTED)
assert_equal(admitted.identity.value().host_id.as_str(), "web-1")
```
