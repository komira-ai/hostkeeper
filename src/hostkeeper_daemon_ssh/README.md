# hostkeeper_daemon_ssh

The daemon's SSH host setup in Mojo: the port of the SSH host setup row of `crates/hostkeeper-daemon`
(docs/design/mojo-hostkeeper.md, step H23). It has two sinks of the heartbeat loop:

- `OperatorKeys` (`operator_keys`, `operator-keys-v1`) puts the operator keys the coordinator sends into the managed block
  of the login account's `authorized_keys` (`authorized_keys`). It finds the account on every set (`login_account`: `root`
  on Linux, the one local administrator on a Mac) and, on a Mac, makes sure of Remote Login and of ssh access (`mac_ssh`).
- `SshSetup` (`ssh_setup`, `ssh-v1`) sets sshd up to trust the coordinator's SSH user CA. It works through `SshHost`, which
  is `SystemHost` on Linux and `MacHost` on a Mac. It checks the record before it writes anything (`ssh_files`) and judges
  sshd's effective configuration before and after the change (`ssh_effective`).

The managed block is a stored format, and both builds keep it byte for byte. The block is two whole marker lines with the
keys between them. Every line outside it is kept in place, whatever its bytes:

<!-- mojo-hidden from std.testing import assert_true -->
```mojo
from hostkeeper_daemon_ssh.authorized_keys import BEGIN, END, merged

var hand = String("ssh-ed25519 AAAA hand-added\n")
var keys = List[String]()
keys.append("ssh-ed25519 BBBB ops")
var text = merged(hand.as_bytes(), keys)
var wanted = hand + String(BEGIN) + "\n" + keys[0] + "\n" + String(END) + "\n"
assert_true(String(unsafe_from_utf8=Span(text)) == wanted)
```

The shared fixtures `crates/hostkeeper-daemon/tests/fixtures/shared/authorized_keys` hold both builds to the same files.
The Rust test `tests/authorized_keys_shared.rs` holds the Rust writer to them, and `tests/test_authorized_keys_shared.mojo`
holds this one.

`put` writes the block of a set into the account's own file, and does nothing when the file already holds it. `held` says
whether the file holds the set with a digest, as the report needs. The account below is a scratch home owned by the test's user:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_daemon_ssh.authorized_keys import Put, held, put
from hostkeeper_daemon_ssh.testing_account import keys, scratch_account
from hostkeeper_wire.operator_keys import digest

var account = scratch_account("readme-put")
var set = keys([1, 2])
assert_false(held(account, digest(set)))
assert_equal(put(account, set), Put.WRITTEN)
assert_equal(put(account, set), Put.UNCHANGED)
assert_true(held(account, digest(set)))
```

The two sinks start with nothing in force. `at_host` makes the operator keys sink of a kind of host, and only a Mac's sink holds
the Mac's steps. `SshSetup` reports nothing until it has taken up a record. The `Rig` of `testing_host` runs it over a fake host
and a scratch directory:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_daemon.alerts import AlertSink
from hostkeeper_steps.fakes import Notes
from hostkeeper_daemon.platform import PlatformKind
from hostkeeper_daemon_ssh.operator_keys import at_host
from hostkeeper_daemon_ssh.testing_host import Rig, access

var keys_sink = at_host(PlatformKind.LINUX, AlertSink.into(Notes()))
assert_equal(keys_sink.report().digest, "")
assert_false(Bool(keys_sink.mac))

var rig = Rig("readme-ssh")
assert_false(Bool(rig.setup.report()))
var report = rig.apply(access(1))
assert_equal(report.applied_generation, UInt64(1))
assert_equal(report.state, "applied")
```

## Where the port differs from the Rust

Each module's header lists its own differences. The ones a reader of the whole package should know:

- **Links (H18).** The link's types (`PushedSsh`, `SshReport`, `PushedKeys`, `KeysReport`, `KeysRefusal`, the two sinks) are
  stand-ins in `link_seam` until H18 lands, as `hostkeeper_daemon`'s are. Nothing wires the two sinks into a heartbeat yet.
- **The sinks take `mut self`.** The Rust sinks hold their state behind a `Mutex`; these hold it in plain fields, so there
  is no lock to poison.
- **Ports are type parameters.** The Rust trait objects (`Box<dyn AccountSource>`, `Arc<dyn SshHost>`, `Box<dyn Launchctl>`,
  `Arc<dyn Log>`) become generics. A tool is `hostkeeper_daemon_maintenance.tool_runner.ToolRunner`, given its program with each run.
  `HostAccounts` stands in for the choice of account source by platform.
- **Syncs are `fdatasync`.** komira has no file `fsync`, so a file and `.ssh` are synced with `fdatasync`.
- **White space.** Words are split at ASCII white space, where Rust splits at Unicode white space. The two differ only for
  text that sshd, `dscl` and the passwd file never write.
- **The banner check.** It connects over komira's non-blocking sockets, IPv4 or IPv6, and parses the address by hand as
  Rust's `IpAddr` does. Its read waits for what is left of the wait, counted from the start of the read; the Rust counts
  each read on its own.
