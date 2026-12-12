# hostkeeper_proto

The messages and enums of hostkeeper's protos in Mojo ([the design page](https://github.com/komira-ai/hostkeeper/blob/main/docs/design/mojo-hostkeeper.md), step
H1): the agent's wire (`hostkeeper.agent.v1`: the heartbeat, its answer, enrollment and renewal, the maintenance and
health reports), the operator API (`hostkeeper.operator.v1`) and a release (`hostkeeper.release.v1`). They are
generated from the `.proto` files the Rust crate hostkeeper-proto compiles (`crates/hostkeeper-proto/proto`), so both
languages read one schema, by komira's `mojo_proto_library`, and conform to komira's `proto_codec`: `encode_proto` and
`decode_proto` give the protobuf binary form. It is a pure package: it reads no clock and opens no socket.

One module per `.proto` file, named for the file (`agent`, `host_health`, `operator`, `release`, ...), but the two
`maintenance.proto` files: `hostkeeper/agent/v1/maintenance.proto` is `agent_maintenance` and
`hostkeeper/operator/v1/maintenance.proto` is `operator_maintenance`, because the package is flat. Not generated:
`hostkeeper/options.proto` and `buildrules/mcp/options.proto`, which declare options and no message, and
`hostkeeper/local/v1/admin.proto`, the frozen file no code is generated from in Rust either. Nor are the services: the Mojo coordinator and daemon write
them over komira's gRPC runtime in the steps that port them.

A message is a struct with one field per proto field, in the order the `.proto` declares them, made with every
field given. A field with presence (`optional`, or a message) is an `Optional`, a repeated field a `List`, a map a
`Dict`, and an enum a struct over its value's number (`Platform(Platform.PLATFORM_LINUX_X86_64)`, read as
`.value`). A `oneof` is the number of its set arm (`_oneof0_case`: 0 for none, then
1, 2, ... in declaration order) and one `Optional` per arm. A proto field named like a Mojo keyword ends in `_`
(`Order.try_`, `Order.abort_`, `UpdateResult.class_`).

## A message on the wire

A message encodes to the bytes a Rust peer writes for it, and decodes back:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from proto_codec import decode_proto, encode_proto
from hostkeeper_proto.agent import AgentInfo

var bytes = encode_proto(AgentInfo(String("hk"), String("1.0")))
assert_equal(bytes, [0x0A, 0x02, 0x68, 0x6B, 0x12, 0x03, 0x31, 0x2E, 0x30])
assert_equal(decode_proto[AgentInfo](bytes^).version, "1.0")
```

A field this schema does not have, as a newer peer may send, is skipped:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from proto_codec import decode_proto, encode_proto
from hostkeeper_proto.agent import AgentInfo

# AgentInfo{name "hk"}, then field 99 (a varint, 5), then version "1.0".
var bytes: List[UInt8] = [0x0A, 0x02, 0x68, 0x6B, 0x98, 0x06, 0x05, 0x12, 0x03, 0x31, 0x2E, 0x30]
var read = decode_proto[AgentInfo](bytes^)
assert_equal(read.version, "1.0")
# Nothing of field 99 is kept: written again, it is the message without it.
assert_equal(encode_proto(read), [0x0A, 0x02, 0x68, 0x6B, 0x12, 0x03, 0x31, 0x2E, 0x30])
```

An enum and an absent field with presence, read from a heartbeat:

<!-- mojo-hidden from std.testing import assert_equal, assert_false -->
```mojo
from proto_codec import decode_proto
from hostkeeper_proto.agent import FullDiskAccess, HeartbeatRequest, Platform

# platform PLATFORM_DARWIN_ARM64, full_disk_access FULL_DISK_ACCESS_GRANTED.
var bytes: List[UInt8] = [0x08, 0x03, 0x98, 0x01, 0x01]
var read = decode_proto[HeartbeatRequest](bytes^)
assert_equal(read.platform.value, Platform.PLATFORM_DARWIN_ARM64)
assert_equal(read.full_disk_access.value, FullDiskAccess.FULL_DISK_ACCESS_GRANTED)
assert_false(Bool(read.agent))
```

## Where the bytes differ from prost's

Both encoders write the same bytes when every field without presence of its own is set and the set fields are
declared in field-number order: `tests/` holds this against the fixture of the Rust crate,
`crates/hostkeeper-proto/tests/fixtures/agent_wire.hex`, whose entries the Rust test `tests/agent_wire.rs` holds
prost to. Otherwise they differ, and each reads the other's bytes as the same message: `proto_codec` writes a field
without presence at its default (prost leaves it out), writes a repeated number or enum one element at a time (prost
packs them), writes a map's entries in the order it holds them with key and value always (prost in key order,
without a default key or value), and writes the fields in the order the `.proto` declares them (prost in
field-number order: `HeartbeatRequest` declares `ssh`, field 13, after fields 14 to 16).

## Build files

`BUCK` declares the package with komira's `mojo_proto_library` (`messages_only = True`), whose `srcs` are labels of
`crates/hostkeeper-proto`'s `.proto` files with `strip_import_prefix = "proto"`; the two files of options they import
are staged for protoc by the `proto_srcs` `:options`, not generated. The generated files are committed in
`generated/hostkeeper_proto/`; `:hostkeeper_proto_fresh` holds them to the generator byte for byte, and the package is
not built while they differ. They do not compile yet: the design page, section 4, "What step H1 settled", says what
komira lacks. After a change to a `.proto` file, regenerate them with

    buck2 run komira//tools/build/gen:regen -- hostkeeper//src/hostkeeper_proto:hostkeeper_proto

(the check's message, komira's, spells the command `./buck2`, komira's own launcher; here it is the `buck2` of
`docs/farm.md`).

`buck2 build //src/hostkeeper_proto:hostkeeper_proto` runs every test of `tests/` and the examples above, and makes
the package only when they all pass; the farm lane builds it as part of `//:mojo` (`docs/farm.md`). Every source of
the package is generated and opens with komira's mark of a generated file, so komira's coverage measures nothing of
it and the package holds no `coverage_held`.
