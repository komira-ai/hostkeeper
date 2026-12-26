# hostkeeper_wire

What the update agent and the update coordinator say to each other, in Mojo: the port of the Rust crate
`crates/hostkeeper-wire`, one module at a time, in the order of the steps of
[the design page](../../docs/design/mojo-hostkeeper.md) (section 6.2). It is a pure package: it reads no clock
and opens no socket.

It holds the whole crate, a module for each of its modules:

- `names.mojo` (`names.rs`): `RoleName`, `HostId`, `Platform`, described below.
- `version.mojo` (`version.rs`): `Version`, the one rule for a version string the update path holds: its order, its
  release numbers and its commit; and `host_order`, the order a host's daemon compares two versions by.
- `wire_report.mojo` (`wire_report.rs`): the optional facts a heartbeat reports (`StepRun`, `StepDeferrals`,
  `DeferredReport`, `LocalHalt`, `StepSecs`), the tokens, step names, order ids and package digests they carry, the
  feature and service names, and the cut of a text to its bound.
- `reply.mojo`, `answer.mojo` and `wire.mojo` (`wire.rs`): `Reply` and `ServiceReply`, the coordinator's answer as an
  older agent reads it; `Answer`, the reply with the fields a daemon gets only once it announced their feature (the
  terms of an order, the features, the halt generations, the verdict acks); and `Heartbeat`, `ServiceBeat`,
  `UpdateResult` and `Agent`, what a host reports.
- `heartbeat_read.mojo` (`wire.rs`): `read_heartbeat`, the coordinator's read of a heartbeat body, which drops a bad
  services list or a bad optional fact, says which, and keeps the host.
- `san.mojo` and `identity.mojo` (`san.rs`, `identity.rs`): the URIs, DNS names and IPs of a certificate's
  subjectAltNames (komira's `crypto.cert`), and the updater a client certificate names under two URI prefixes.
- `secret.mojo` (`secret.rs`): a secret file read under the file rule (owned by this user, mode 0600 or 0400, a
  regular file reached by no symbolic link), through komira's trusted open; the operator API's token.
- `operator_keys.mojo` and `prerequisites.mojo` (`operator_keys.rs`, `prerequisites.rs`): the SSH public keys of the
  managed `authorized_keys` block and the host prerequisites a host group names, each with its rules and its
  digest. Both modules have a `check_set` and a `digest`, so those are imported from their module.

The JSON of every type is read as serde reads the Rust type (a struct's member named twice refused, an unknown
member ignored or refused as the Rust type says, a field that is absent or `null` left out, a struct read from an
array of its fields in their declared order, a unit variant from `{"name":null}` as well as `"name"`) and written as serde
writes it, byte for byte: `crates/hostkeeper-wire/tests/fixtures/wire_json.txt` holds the bytes, and both the Rust
crate and this package are tested against it. An error says what the Rust crate's own errors say, word for word;
where serde makes the error (a wrong JSON type, a missing field), the words are serde's but not its line and column.

The names of `names.mojo`:

Each type writes its text (`String(x)`), compares equal by its value and orders as the Rust type does: role names
and host ids by their text, platforms in the order of `Platform.all()`. The public functions take and return
owned values only; no pointers.

## Examples

A role read from JSON and written back:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from json import parse_json_value
from hostkeeper_wire import RoleName

var role = RoleName.from_json(parse_json_value('"gpu-builder"'))
assert_equal(role.as_str(), "gpu-builder")
assert_equal(role.to_json().serialize(), '"gpu-builder"')

var bad = parse_json_value('"Frontend"')
var refusal = String()
try:
    _ = RoleName.from_json(bad)
except e:
    refusal = String(e)
assert_equal(refusal, "not a role name: 1 to 32 bytes of a-z, 0-9 and -, starting with a letter")
```

A host id refused by the first rule it breaks:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_wire import HostId, HostIdError

assert_equal(HostId.parse("node-02").as_str(), "node-02")
var caught = HostIdError.EMPTY
try:
    _ = HostId.parse("node-")
except e:
    caught = e
assert_true(caught == HostIdError.EDGE)
assert_equal(String(caught), "a host id starts or ends with -")
```

The platform of a node's report:

<!-- mojo-hidden from std.testing import assert_equal, assert_false -->
```mojo
from hostkeeper_wire import Platform

var platform = Platform.from_report("macos", "arm64")
assert_equal(String(platform.value()), "darwin-arm64")
assert_false(Bool(Platform.from_report("macos", "x86_64")))
```

A heartbeat read the way the coordinator reads one, and written back:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_wire import read_heartbeat

var body = '{"platform":"linux-x86_64","version":"1.0","health":"healthy","future":1}'
var read = read_heartbeat(List[UInt8](body.as_bytes()), Optional[String]())
assert_equal(
    read.beat.write(),
    '{"platform":"linux-x86_64","version":"1.0","health":"healthy","last_update":null,"updating":null}',
)
assert_false(Bool(read.services_dropped))
assert_true(len(read.extras_dropped_facts) == 0)
```

An answer with none of the fields a daemon has to announce is the bytes of the plain reply:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_wire import Answer, ServiceReply, Version

var answer = Answer.of(ServiceReply.update(Optional[String]("web"), Version.parse("2.0")))
assert_equal(answer.write(), '{"reply":"update","service":"web","version":"2.0"}')
```

A version refused by the rule:

<!-- mojo-hidden from std.testing import assert_true -->
```mojo
from hostkeeper_wire import Version

var refused = False
try:
    _ = Version.parse("v1.0")
except:
    refused = True
assert_true(refused)
assert_true(Version.parse("1.10").at_least(Version.parse("1.9")))
```

## Build files

`BUCK` builds the package with komira's `mojo_library` (komira is the git external cell `komira`, `.buckconfig`).
`buck2 build //src/hostkeeper_wire:hostkeeper_wire` runs every test of `tests/` and the examples above, and makes
the package only once they all pass; the farm lane builds it as part of `//:mojo` (`docs/farm.md`).
`coverage_held` holds the package's line coverage at komira's 99%.
