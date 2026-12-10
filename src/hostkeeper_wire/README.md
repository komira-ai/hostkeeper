# hostkeeper_wire

What the update agent and the update coordinator say to each other, in Mojo: the port of the Rust crate
`crates/hostkeeper-wire`, one module at a time, in the order of the steps of
[the design page](../../docs/design/mojo-hostkeeper.md) (section 6.2). It is a pure package: it reads no clock
and opens no socket.

Today it holds one module, `names.mojo`, the port of `crates/hostkeeper-wire/src/names.rs`:

- `RoleName`: what a host runs. A name is 1 to 32 bytes of `a-z`, `0-9` and `-`, starting with a letter, with no
  trailing or doubled `-`; any such name is a role. `RoleName.parse` is the checked way to make one from text, and
  `RoleNameError` is its refusal. In JSON a role name is a string, validated on read (`RoleName.from_json`, with
  komira's `json`), and written as a plain string (`RoleName.to_json`), as the Rust crate's serde form.
- `HostId`: a host's id, a DNS label (1 to 63 bytes of `a-z`, `0-9` and `-`, not starting or ending with `-`), the
  certificate's one DNS name.
  `HostId.parse` refuses with the first rule broken: `HostIdError.EMPTY`, `TOO_LONG`, `CHARACTER` or `EDGE`.
- `Platform`: `linux-x86_64`, `linux-arm64` or `darwin-arm64`, from a node's `os` and `arch`
  (`Platform.from_report`) or from its name (`Platform.parse`, an exact match).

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

## Build files

`BUCK` builds the package with komira's `mojo_library` (komira is the git external cell `komira`, `.buckconfig`).
`buck2 build //src/hostkeeper_wire:hostkeeper_wire` runs every test of `tests/` and the examples above, and makes
the package only once they all pass; the farm lane builds it as part of `//:mojo` (`docs/farm.md`).
`coverage_held` holds the package's line coverage at komira's 99%.
