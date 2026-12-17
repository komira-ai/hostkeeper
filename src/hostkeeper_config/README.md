# hostkeeper_config

The daemon config of a host and the rules a manifest shares, in Mojo: the port of the Rust crate
`crates/hostkeeper-config`, one module at a time, as step H3 of
[the design page](../../docs/design/mojo-hostkeeper.md). It is a pure package: it reads no clock, opens no socket
and reads no file. Reading the config file itself (`trust.rs`, `DaemonConfig::load`: a regular file, not a link, owned
by the trusted user and not writable by others) comes with komira's trusted open (step K57); today
`DaemonConfig.parse` reads the text of a config.

What it holds, by module:

- `daemon`: `DaemonConfig`, the host's `hostkeeper.toml`, read by a strict loader with komira's `toml`. Every table
  refuses a key it does not know, naming the key and its table, and an unknown key is reported before any value is
  judged. `Bounds` holds the fetch and unpack bounds and `check`s the rules between them; `TrustedSigners` holds the
  signer and `ref_matches` the glob its refs are matched with.
- `names`: the grammars of service names, versions, absolute and relative paths, unit names (instances, templates,
  ports) and launchd labels.
- `manifest`: the value of a manifest (`Manifest`, `Hook`, `Timeouts`, `FileEntry`), its refusals
  (`ManifestRefusal`, with its class and reason token) and the rules a release shares with it: `check_health_url`,
  `is_boot_step`, `is_drain_step`, `is_resume_step` and `refused_prefixes`.
- `hostkeeper_version`, `platform`, `serial_console`: `HostkeeperVersion` (`major.minor.patch`), the closed set of
  `Platform`s, and the serial console baseline of a Linux server.
- `ip`, `debug_text`: `IpAddr`, read and written as Rust's `std::net` does, and `debug_str` / `debug_char`, the
  spelling of Rust's `{:?}`, which every refusal text that quotes its input uses. They escape what Rust escapes in
  ASCII and the C1 controls; any other character is written as itself, where Rust also escapes the characters it
  deems unprintable (format characters such as U+200B, line and paragraph separators, combining marks).
- `url` and `table` are internal: the URL grammar and the reading of a TOML table against its keys.

Every refusal is a struct with a `kind` (a `comptime` constant per Rust variant), the values it carries, and a text word
for word the Rust `#[error]` text, but one: a text that is not TOML is refused with komira `toml`'s message after
the Rust crate's prefix and line, where the Rust crate gives the `toml` crate's. It is raised with a typed `raises`, so a caller names what it catches. The public
functions take and return owned values only; no pointers.

## Examples

A daemon config read from its text, with the defaults of what it leaves out:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_config import Bounds, DaemonConfig

var config = DaemonConfig.parse(
    '''coordinator = "https://coordinator.example:8443"
ca_sha256 = "9F86D081884C7D659A2FEAA0C55AD015A3BF4F1B2B0B822CD15D6C15B0F00A08"

[trusted_signers]
organisation = "komira-ai"
workflow = ".github/workflows/release.yml"
refs = ["refs/tags/*"]
hosted_runner = true
'''
)
assert_equal(config.coordinator.as_str(), "https://coordinator.example:8443")
assert_equal(
    config.ca_sha256.as_str(),
    "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
)
assert_true(config.bounds == Bounds())
assert_true(config.keep_awake)
assert_false(Bool(config.release_channel))
assert_true(config.trusted_signers.allows_ref("refs/tags/v1.2.3"))
assert_false(config.trusted_signers.allows_ref("refs/heads/main"))
```

A config with a key it does not know is refused, naming the key and its table:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_config import ConfigError, DaemonConfig

var kind = -1
var text = String()
try:
    _ = DaemonConfig.parse('extra = 1\ncoordinator = "https://c.example"\n')
except e:
    kind = e.kind
    text = String(e)
assert_equal(kind, ConfigError.UNKNOWN_KEY)
assert_equal(text, 'the daemon config has the unknown key "extra" in the table ""')
```

Unit names are the service's own, and an instance named by its port is a port:

<!-- mojo-hidden from std.testing import assert_equal, assert_false -->
```mojo
from hostkeeper_config import UnitError, UnitName

var unit = UnitName.of("tierstore", "tierstore@9301.service", False)
assert_equal(unit.template().value(), "tierstore@.service")
assert_equal(Int(unit.port().value()), 9301)
var kind = -1
try:
    _ = UnitName.of("tierstore", "sshd.service", False)
except e:
    kind = e.kind
assert_equal(kind, UnitError.NOT_THE_SERVICES)
```

A health URL must point at a loopback address, and `{port}` needs every run unit to be an instance named by its port:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_config import HealthUrlError, check_health_url

var run: List[String] = ["tierstore@9301.service", "tierstore.service"]
check_health_url("tierstore", List[String](), "http://127.0.0.1:{port}/healthz")
var text = String()
try:
    check_health_url("tierstore", run, "http://127.0.0.1:{port}/healthz")
except e:
    text = String(e)
assert_equal(
    text,
    'has {port}, but the run unit "tierstore.service" is not an instance with a port number',
)
```

## Build files

`BUCK` builds the package with komira's `mojo_library`. `buck2 build //src/hostkeeper_config:hostkeeper_config` runs
every test of `tests/` and the examples above, and makes the package only once they all pass. `coverage_held` holds the
package's line coverage at komira's 99%.
