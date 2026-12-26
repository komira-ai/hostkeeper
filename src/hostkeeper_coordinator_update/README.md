# hostkeeper_coordinator_update

The coordinator's updater in Mojo: the port of the Rust program `hostkeeper-coordinator-update`
(`crates/xtask/src/coordinator_update` and `src/bin/hostkeeper-coordinator-update.rs`), step H26 of
[the design page](../../docs/design/mojo-hostkeeper.md), with `db-backup` (`crates/xtask/src/db_backup.rs`) as the
program's second verb. The Rust program stays the one a release ships; this package is built and tested beside it.

- `update`, `replace`: one run of the updater (`update` over the ports, `run` over the machine's): choose the newest
  release the coordinator is older than (never a downgrade), fetch its image tarball and attestation bundle into
  `--download-dir`, check the tarball's SHA-256 against the release's sums and its attestation offline, load it, and
  replace the container; a new container that does not become ready is removed and the old one started again.
- `ports`: the ports of a run (`Releases`, `Verifier`, `Engine`, `Probe`, `Pause`) and those of the machine's conformers
  (`Exec`, `ExecSealed`, `FileTrust`, `Web`).
- `public`, `web`, `github`: GitHub's public release list read without a token over komira's `http_client` (TLS
  trusting only `--ca-bundle`), kept with its ETag; `offline`, `judge`: the attestation checked by the pinned `gh`
  with no network; `engine`, `rebase`: Docker's Engine API through `curl`, and the new container's create body.
- `db_backup`: one dump of the database into a directory only its owner can read, keeping the newest `--keep`.
- `cli`, `system`: the command line (komira's `cli_flags`) and the machine's conformers (komira's `supervisor`).

Every error writes the Rust program's text word for word, but where only a library's own message differs (an
operating-system error, komira `json`'s parse message). The public functions take and return owned values only; no
raw pointers (the test fakes share their record through std's `ArcPointer`).

## Examples

A release tag names a version, and a line of the release's sums names a digest and a file:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_coordinator_update.contract import Version, sums_line

var v = Version.of_tag("v0.1.219")
assert_true(Bool(v))
assert_equal(String(v.value()), "0.1.219")
assert_true(v.value() > Version(0, 1, 218))
assert_true(not Version.of_tag("nightly"))

var line = sums_line("abababababababababababababababababababababababababababababababab  hostkeeper-coordinator-0.1.219-linux-x86_64.tar")
assert_equal(line.value().name, "hostkeeper-coordinator-0.1.219-linux-x86_64.tar")
```
