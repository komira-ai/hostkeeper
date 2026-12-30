# hostkeeper_daemon

The daemon of a host in Mojo: the port of `crates/hostkeeper-daemon` (docs/design/mojo-hostkeeper.md, step H20). It
takes the coordinator's orders one at a time under the service's lock and the host's step lock, runs each update's
steps through `hostkeeper_steps`, places and removes services through `hostkeeper_placed` and the installers of
`hostkeeper_install`, updates itself and hands over to its next binary, and keeps the files the Rust daemon keeps:
the held halt, the pins and `facts.json`, byte for byte. `maintenance_hook_host`, `hook_linux_host` and `hook_services` wire the hook of `hostkeeper_daemon_maintenance` to this
host's platform, observer, boot id and run record; `hostkeeper maintenance-hook` is run by `maintenance_hook_host.hook_main`.

## The Mac (step H29)

On a build for macOS the daemon is a third platform beside systemd and OpenRC: `LaunchdPorts` over `launchctl`, the process probe
over `ps`, the boot id from `sysctl kern.bootsessionuuid`, the installer `macos-pkg` over `/usr/sbin/installer` and `pkgutil`, and
the Mac's start (the config, the stores file and the signers file rendered from the managed preferences, the Mac kept awake,
macOS's automatic install of updates turned off) in `hostkeeper_daemon_mac`. The program `hostkeeper` is
`main/hostkeeper_main.mojo`, which only forwards to `program.host_main`.

Where the Mac differs from the Rust:

- A build that is not for macOS refuses the Mac (`StartError.no_adapters`), as the Rust does with `cfg`; the Mac's arms are tested
  here over fakes (`LaunchdPorts[L, R, P]`) and the makers over a scratch plist directory.
- On macOS `host_exe` is the real path of the first argument when it is absolute (launchd starts the daemon by its plist's
  `Program`), where Linux reads `/proc/self/exe`; komira's `macos_sys` has no `proc_pidpath`.
- Not ported: the macOS maintenance and hardware rows, the update account's making, `ssh_host_mac` and `mac_ssh` (steps H21 to
  H23), and the enrollment claims' wiring of `HostIoreg` and the managed enrollment preferences (after H18).

An order the daemon does not take is refused with one of a closed set of tokens:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_daemon.refusal import Refusal

assert_equal(Refusal.BUSY.token(), "busy")
assert_equal(Refusal.TRY_CONFLICT.token(), "try_conflict")
assert_equal(len(Refusal.all()), 54)
```
