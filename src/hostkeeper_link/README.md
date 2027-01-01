# hostkeeper_link

The heartbeat loop of the hostkeeper daemon and its links to the coordinator, in Mojo
(docs/design/mojo-hostkeeper.md, step H18). The port of `crates/hostkeeper-link`, module by module; the Rust crate stays
until the Mojo daemon replaces it. Every module is imported by its path: `from hostkeeper_link.order import Order`.

## Modules

- `names`: `OrderId`, `Reason`, `PackageDigest`, the typed words of an order, each refused with `WordError` and the grammar it
  has.
- `order`: `Reply`, `Order` and its `Verb` (update, force, force-rollback, install, uninstall, abort, clear-record), `Target`,
  `Entry`, `OrderResult` (the verdict, with its compact JSON), `DeferredReport`, `Outcome`.
- `order_job`: `OrderJob`, the job a worker runs for an order, and `ResultSlot`, the one place its verdict comes back in.
- `words`, `beat`, `beat_json`: `Feature` and the announced list, `Heartbeat` and the facts of each service, its JSON as the
  size is measured on it, and `fit`, which drops the optional facts in a fixed order until the heartbeat is within 16 KiB.
- `ports`, `port_traits`: the values the ports speak in (`LinkError`, `ClientIdentity`, `Observation`, `BeatOutcome`, ...) and
  the traits of the ports of the loop, with the bundle `LoopPorts` the loop takes.
- `repositories`, `host_facts`: what the coordinator pushes, as plain data.
- `deferral`, `book`, `heartbeater`, `heartbeater_take`, `heartbeater_features`: the loop.
- `wire_map`, `proto_map`: the heartbeat and the reply on the JSON route and on the gRPC route.
- `trust`, `stream_io`, `http_answer`, `mtls`, `grpc_call`, `grpc`, `negotiated`, `reach`, `dial`, `pki`: the links to the
  coordinator over mutual TLS and the certificate source.
- `probe`, `prerequisites`: the values of the Remote Login probe's report (`ProbeStep`, `RemoteLoginProbe`, the `RemoteLoginProbeSource` port) and of the host prerequisites' report and set (`PrerequisiteStatus`, `PrerequisiteState`, `PrerequisitesReport`, `PushedPrerequisites`, `PrerequisitesRefusal`, the `PrerequisitesSink` port). The code that fills them is in `hostkeeper_daemon_mac.remote_login_probe` and `hostkeeper_daemon.prerequisites`.
- `fakes`, `fakes_ports`, `fakes_dispatch`: a fake of each port, for tests.
- `_errors`, `_json_out`: private. The failure texts of komira's network and TLS layers in the vocabulary of the Rust crate,
  and compact JSON as serde_json writes it (keys in byte order).

## Not ported

- `fetch.rs`, and the ports of the BMC, the serial console, Full Disk Access, the operator keys, SSH,
  maintenance and the host's health, with their reports and sinks; the `maintain` order and the reply fields
  `operator_keys`, `ssh`, `prerequisites` and `maintain` go with them (design section 4, "What step H18 settled"). The features that name them are
  read from their names and never announced.
- `ThreadDispatch`: a port of the executor onto threads is step H20. `Dispatch` is a trait here, with a fake in `fakes_dispatch`.
- `BackgroundLookup`: the coordinator's name is looked up inline by komira's `net` (`reach.SystemLookup`, `getaddrinfo`), with no
  background thread, before the call's clock starts, and only IPv4 addresses are dialed (komira's connector has no IPv6 at the
  pin). The 5 second bound of a lookup (`LOOKUP_SECS`) is kept as a name only.
- The Rust test of a coordinator certificate for client authentication alone being refused as a server's (the case dropped from
  `test_mtls_link`): komira's TLS client does not check the server certificate's extended key usage, so such a certificate is
  not refused.
- The wiring of the probe and the prerequisites into the heartbeat (`Heartbeat` fields, `fit`'s drop order, `proto_map`, the announced features and the `Heartbeater` sink) is not done: `probe` and `prerequisites` hold the values and ports only, and `proto_map` still carries `None` for both. The Mojo daemon has no Links row yet to hand them to.
- The tests of the ports above, except those of the probe and prerequisites values (`test_probe_values`, `test_prerequisite_values`).
- The destructuring that makes the Rust test of an order fail to compile when it gains a free-text field has no Mojo
  counterpart.

## Decisions

- Mojo has no cyclic imports, and the Rust crate is cyclic. `words` holds `Feature`, `Features`, `Health` and `Liveness`
  (re-exported by `beat`); `ports` holds `Oversize`, the two limits, `BeatOutcome`, `Log` and `OrderSink`.
- `fit` lives with `Heartbeat` in `beat`, and raises `Oversize` where Rust returns an `Err`.
- Heartbeat JSON is text with keys in byte order, which is what `serde_json::Value::to_string` writes; the bound is measured
  on its length, an escaped quote counting 2 bytes and an `e` with an acute accent 2.
- The port with Rust's `present` has two names, `repositories_present` and `facts_present`, because one bundle holds both.
- komira's gRPC client does not say when the TLS handshake ended, so `grpc_call` tells the reach the address after any failure
  that is not a dial or handshake failure (a status, a reply over the bound, a reset), as the Rust tells it once the handshake is
  done. The bound of a reply is the HTTP client's `max_response_body_bytes`, set from `GRPC_REPLY_MAX`.
- The link's tests depend on `hostkeeper_testkit` only; `hostkeeper_enroll` depends on this package, so it is never a
  dependency of it.

## Examples

A word of an order that a command, a path or a URL would need is refused, and the refusal names the grammar:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_link.names import OrderId

var refused = String()
try:
    _ = OrderId.new("../up")
except e:
    refused = String(e)
assert_equal(
    refused,
    '"../up" is not an order id: 1 to 64 bytes of A-Z, a-z, 0-9, `.`, `_` and `-`, not beginning with `.`',
)
assert_equal(OrderId.new("ord-1.2_x").as_str(), "ord-1.2_x")
```

A verdict is compact JSON with the wire's names, and the answer to an order is told for the log:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_config import Version
from hostkeeper_link.names import OrderId
from hostkeeper_link.order import OrderRef, OrderResult, Outcome, answered

var result = OrderResult(OrderRef(OrderId.new("o-1"), 3), Version.parse("2.0"), Outcome.succeeded())
assert_equal(
    result.to_json(),
    '{"class":null,"detail":null,"forced":false,"order_id":"o-1","order_try":3,"outcome":"succeeded","phase":null,'
    '"reason":null,"retry_after_secs":null,"target":"2.0"}',
)
assert_equal(answered(result), "succeeded")
```

A heartbeat over the service limit is refused, not cut:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_config import ServiceName, Version
from hostkeeper_link.beat import Heartbeat, Platform, ServiceFacts, fit
from hostkeeper_link.words import ANNOUNCED, Health

var services = List[ServiceFacts]()
for n in range(17):
    services.append(ServiceFacts(ServiceName.parse("s" + String(n)), Version.parse("1.0"), Health.HEALTHY))
var beat = Heartbeat(Platform.LINUX_X86_64, Version.parse("0.9.0"), ANNOUNCED(), services^, 0)
var refused = String()
try:
    _ = fit(beat^)
except e:
    refused = String(e)
assert_equal(refused, "it lists 17 services, more than 16")
```

The loop sends one heartbeat per `beat_once()`. Here it runs over the package's fakes: a link that records each call, and the
step records of a scratch state directory:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from runtime_paths import test_tmpdir
from hostkeeper_link.fakes_dispatch import Rig
from hostkeeper_link.ports import BeatOutcome

var rig = Rig.new(test_tmpdir(), "readme-loop")
var heartbeater = rig.heartbeater()
assert_true(heartbeater.beat_once() == BeatOutcome.sent())
assert_equal(len(rig.world.link.calls()), 1)
```

The negotiated link sends its first heartbeat by the JSON route, and by gRPC once a reply has advertised `grpc-v1`:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_config import Version
from hostkeeper_link.beat import Heartbeat, Platform, ServiceFacts
from hostkeeper_link.fakes import FakeLink, identity
from hostkeeper_link.negotiated import NegotiatedLink
from hostkeeper_link.order import Reply
from hostkeeper_link.words import Feature

var json = FakeLink()
var grpc = FakeLink()
var advertising = Reply()
advertising.features.append(Feature.GRPC_V1)
json.answer(advertising^)
grpc.answer(Reply())
var link = NegotiatedLink[FakeLink, FakeLink](json.copy(), grpc.copy())
assert_true(not link.uses_grpc())
_ = link.heartbeat(identity("a"), Heartbeat(Platform.LINUX_X86_64, Version.parse("0.9.0"), List[Feature](), List[ServiceFacts](), 1))
assert_true(link.uses_grpc())
_ = link.heartbeat(identity("a"), Heartbeat(Platform.LINUX_X86_64, Version.parse("0.9.0"), List[Feature](), List[ServiceFacts](), 2))
assert_equal(len(json.calls()), 1)
assert_equal(len(grpc.calls()), 1)
```

The real routes, `JsonMtlsLink` and `GrpcMtlsLink`, need a coordinator to dial. Their tests run them against the stand-ins of
`hostkeeper_testkit` on loopback (`tests/test_mtls_link.mojo`, `tests/test_grpc_link.mojo`, `tests/test_json_fallback.mojo`).
