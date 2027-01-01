# hostkeeper_bootstrap

The Mac's first install in Mojo: the port of the Rust crate `hostkeeper-bootstrap` (`crates/hostkeeper-bootstrap`), step H29 of
[the design page](../../docs/design/mojo-hostkeeper.md). The Rust crate stays the one a release ships; this package is built and
tested beside it, and the switch is a later step. Every module is imported by its path (`from hostkeeper_bootstrap.settings import
Settings`). The program is `//src/hostkeeper_bootstrap:hostkeeper-bootstrap`, whose `main` only forwards to `cli.main_program`.

- `settings`: the farm's two values and every tunable, read from the managed preferences of `dev.hostkeeper.config` (a property
  list, through komira's `plist`) or else the fallback file (TOML, through komira's `toml`), as a file root owns that only root can
  write. `Settings.daemon_config` is the text of `/etc/hostkeeper/hostkeeper.toml`, written by komira's `write_toml`.
- `update_account`: the update account's four keys (all four or none) and the text of the update-account file.
- `package`: the repository's descriptor and pointer, and the download held to the pointer's size and SHA-256.
- `signer`: the check of `pkgutil --check-signature` against a Team ID, over the readings of `hostkeeper_install.macos_signature`.
- `files`: a config file written only when it is absent, and the private file of the update account.
- `run`: the steps of a start, the check of the daemon's job on a Mac that has hostkeeper, and the bounded wait.
- `cli`: the flags (komira's `cli_flags`), the host's tools and the program's entry.
- `testing`: what the tests stand on: a scripted repository, scripted `pkgutil`, `installer` and `launchctl`, a pause that returns
  at once, and property lists.

## Where the port differs from the Rust

- The flags are komira's `cli_flags`; `execute` answers the exit status (0, 1 or 2) as an `Int`, and takes the log as a port.
- A property list is turned into TOML text and read by the parser of the fallback file; the text of a refusal of the TOML parser, of
  the property list reader and of a refused file is komira's, not the Rust crates'.
- The roots the downloads trust are the PEM file `/etc/ssl/cert.pem`, where the Rust loads the system's DER certificates.
- On a Mac the three tools run through `hostkeeper_launchd`'s process runner; on any other system they cannot be run, as in the Rust.
- Ports (`Pause`, `Log`, the transport and the tools) are type parameters of `Ports`; a fake is a handle whose copies share one state.
- `Error` is `RunError` (a name of Mojo's own), and each error is one struct with a `kind` where the Rust has an enum.
- A path is a `String`, always UTF-8: the Rust errors for a path that is not UTF-8 are not ported.

## Examples

The settings of a text, and the daemon's config they make, byte for byte as the Rust writes it:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_bootstrap.settings import Settings

from hostkeeper_bootstrap.testing import CA

var ca = String(CA)
var settings = Settings.parse(
    "bootstrap.toml", 'coordinator = "https://coordinator.example"\nca_sha256 = "' + ca + '"\n'
)
assert_equal(settings.release_channel, "https://packages.komira.ai")
assert_equal(settings.team_id, "U7RTX4XD3X")
assert_equal(
    settings.daemon_config(),
    "# Written by hostkeeper-bootstrap (docs/design/mac-bootstrap.md).\n"
    'ca_sha256 = "' + ca + '"\n'
    'coordinator = "https://coordinator.example"\n'
    'release_channel = "https://packages.komira.ai"\n'
    "\n"
    "[trusted_signers]\n"
    "hosted_runner = true\n"
    'organisation = "komira-ai"\n'
    'refs = ["refs/tags/*"]\n'
    'workflow = ".github/workflows/release.yml"\n',
)
```

A pkg is accepted when `pkgutil` says Apple issued a Developer ID signature and the leaf is an installer identity of the Team ID:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_bootstrap.signer import SignerError, check
from hostkeeper_bootstrap.testing import good_pkgutil, leaf_hex

assert_equal(check(Optional[Int](0), good_pkgutil(), "U7RTX4XD3X").as_str(), leaf_hex())
var refused = String()
try:
    _ = check(Optional[Int](0), good_pkgutil(), "ABCDE12345")
except e:
    refused = String(e)
assert_equal(refused, "the pkg is signed by Team ID U7RTX4XD3X, not ABCDE12345")
```

The update account's file, and a password that no print shows:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_bootstrap.update_account import Account, Password, UpdateAccountKeys

var keys = UpdateAccountKeys(Account("hkupdate", Password("secret")), Account("admin", Password("other")))
assert_equal(keys.file_text(), "name=hkupdate\npassword=secret\n")
assert_equal(String(keys.account.password), "Password(withheld)")
```
