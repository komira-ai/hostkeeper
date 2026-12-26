# hostkeeper_hk

`hk`, the operator's command line for hostkeeper's coordinator, in Mojo: the port of the gateway calls of the Rust
crate `crates/hostkeeper-hk`, as step H28 of [the design page](../../docs/design/mojo-hostkeeper.md). Every command of
the table (one per RPC the coordinator's JSON gateway serves) is `hk <service> <method> [flags]`, one POST of the
request the flags make, with the exit code of the gateway's answer; `hk settings` reads and writes
`$HOME/.hostkeeper/hk.toml`. The program is `//src/hostkeeper_hk:hk`.

What it holds, by module:

- `command`, `commands`, `fixture_commands`: the shapes of the command table and the two tables, the real protos' and
  the fixture protos' of `crates/hostkeeper-hk/tests`. The tables are data that the Rust generator
  `crates/hostkeeper-proto/src/ctl_mojo.rs` writes, in parts under a thousand lines; the test `mojo_table` of
  `hostkeeper-hk` holds the committed files to it.
- `table`, `encode`, `args`, `body`: the global flags and the exit codes, a flag's text as proto3 JSON, the words of a
  command line as flags, and the request body (the request file as written, with the flags' fields after it).
- `send`, `call`: one HTTPS request on komira's `http_client` (the CA file's certificates alone, no redirect, no proxy,
  any status an answer), the credential (a token file only its owner may read, stdin, or the GitHub Actions runner's
  ID token), the POST, a refusal and the probe of an older coordinator.
- `help`, `help_text`: the help at each level, byte for byte the Rust `hk`'s.
- `home`, `settings`: `~/.hostkeeper` and the settings file, which must be the user's own.
- `world`, `dispatch`, `version`: the `World` a run reads and writes, the `Stop` it ends with, the command line and
  `run`.
- `testing`: the stand-in coordinator and the runner of the tests.

The verbs of the Rust `hk` that are not gateway calls are not in this build: the ssh commands, `xcode-push`,
`tailnet-wait`, `releases wait`, `xcode add` and `xcode verify` are refused by name (exit 1). komira's `http_client` dials
IPv4 alone: an endpoint that is an IPv6 address, or a name with no IPv4 address, gets no answer.

## Examples

The command table and its help:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_hk import command_help, fixture_commands, is_endpoint, json_string

var table = fixture_commands()
# The fixture's table starts with a host API package, which `hk` serves no
# command of; then the fixture's services, by name.
var make = table[3].copy()
assert_equal(make.path, "/hostkeeper.fixture.v1.Widgets/Make")
assert_true(command_help(make).startswith("hk widgets make: /hostkeeper.fixture.v1.Widgets/Make"))
assert_true(is_endpoint("https://coordinator.example:8443"))
assert_equal(json_string('say "hi"'), '"say \\"hi\\""')
```
