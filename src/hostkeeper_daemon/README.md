# hostkeeper_daemon

The daemon of a host in Mojo: the port of `crates/hostkeeper-daemon` (docs/design/mojo-hostkeeper.md, step H20). It
takes the coordinator's orders one at a time under the service's lock and the host's step lock, runs each update's
steps through `hostkeeper_steps`, places and removes services through `hostkeeper_placed` and the installers of
`hostkeeper_install`, updates itself and hands over to its next binary, and keeps the files the Rust daemon keeps:
the held halt, the pins and `facts.json`, byte for byte. `maintenance_hook_host`, `hook_linux_host` and `hook_services` wire the hook of `hostkeeper_daemon_maintenance` to this
host's platform, observer, boot id and run record; `hostkeeper maintenance-hook` is run by `maintenance_hook_host.hook_main`.

An order the daemon does not take is refused with one of a closed set of tokens:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_daemon.refusal import Refusal

assert_equal(Refusal.BUSY.token(), "busy")
assert_equal(Refusal.TRY_CONFLICT.token(), "try_conflict")
assert_equal(len(Refusal.all()), 54)
```
