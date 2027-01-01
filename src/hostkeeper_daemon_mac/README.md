# hostkeeper_daemon_mac

The Mac's side of the daemon in Mojo: the macOS modules of the Rust crate `hostkeeper-daemon`
(`crates/hostkeeper-daemon`), step H29 of [the design page](../../docs/design/mojo-hostkeeper.md). The Rust crate stays the one a
release ships; this package is built and tested beside it, and the switch is a later step. Every module is imported by its path
(`from hostkeeper_daemon_mac.mac import codesign_verdict`).

- `say`: `Say`, where a start says what it did (`StderrSay`, and `KeptSay` for a test).
- `launchd_plist`: `plist_program`, the executable a launchd plist starts, read as text.
- `mac`: `HostMacVerify` (the quarantine attribute and `codesign --verify --strict`), `HostIoreg` (`ioreg`, the reader behind `host_mac_claims()`, the enrollment claims of a Mac) and `host_managed()` (the managed-enrollment preferences' file).
- `xcode_clt`: the Command Line Tools: the look and the install a Mac's prerequisite uses (the install runs `softwareupdate` through `tool_run`).
- `remote_login_probe`: the Remote Login probe (`run`, `start`, `ProbeSlot`) and its bounded `pmset -g log` reader; `testing_probe` holds its fakes.
- `auto_install`, `keep_awake`: the two settings a Mac's start turns off or on (`defaults`, `pmset`).
- `full_disk_access`: the heartbeat's full-disk-access state, from a listing of the TCC directory.
- `update_account`: the reader of the file that names the account the Mac updates itself as (`UpdateAccount.read(...)`).
- `mac_config`, `mac_files`: the config, stores and signers files a Mac's managed preferences are rendered to.
- `mac_render`, `mac_write`: the plist-to-TOML text, and the writing of a rendered file (a new file by hard link, a changed one by rename).
- `tool_text`, `_numbers`, `testing`: how a tool's end is written down, numbers as Rust parses them, and the tests' rig.

## Where this differs from the Rust

- `mac_render` has its own emitter: komira's TOML writer refuses an array of tables, so the text is top-level `"key" = value` lines
  with nested dictionaries as inline tables, where the Rust writes `[table]` sections. The daemon config parser reads both the same.
- `update_account` reads the file and has the update call (`UpdateAccount.run(...)`): the password and a newline on the standard input
  of a `StdinRun` (`hostkeeper_launchd.stdin_process`), and one line said through a `Say` where the Rust gave a `Log`.
- `remote_login_probe` keeps one `Tools` over six launchctl-shaped programs and a `LineTool` for `pmset -g log`, which is read whole by the
  supervisor (at most 64 MiB) and then filtered, where the Rust streamed it line by line. The sshd banner is read through a `Connect`
  port to a port number (`Places.ssh_port`), not a socket address, and the platform is a `mac: Bool` argument.
- Not ported: the wiring of the probe into the heartbeat (the link's `Heartbeat` does not carry it yet, see `hostkeeper_link`'s README),
  `update_account_make` (and the Xcode store client), `ssh_host_mac`, `mac_ssh`. The Mac maintenance kinds and collectors are in
  `hostkeeper_daemon_maintenance`, the Mac hardware in `hostkeeper_daemon_health`. `host_mac_claims()` and `host_managed()` give the enroller
  its Mac claims; the Mojo daemon has no enroller to hand them to yet.
- The quarantine test that marks a file with the attribute needs a call komira's `macos_sys` does not have, so it is not ported.
- Text of the refusals is the Rust's, word for word, except where a path or an error's own text differs between languages.

## Examples

The program a launchd plist starts:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_daemon_mac.launchd_plist import plist_program

var text = "<key>ProgramArguments</key><array><string>/usr/local/bin/web</string></array>"
assert_equal(plist_program(text).value(), "/usr/local/bin/web")
```

A string quoted as the TOML text of a rendered file holds it:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_daemon_mac.mac_render import quoted

assert_equal(quoted("a\"b"), '"a\\"b"')
```
