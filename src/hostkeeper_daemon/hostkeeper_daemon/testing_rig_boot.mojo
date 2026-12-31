# =============================================================================
# testing_rig_boot.mojo -- a daemon of a rig whose start pass ran, and a host that booted again.
# =============================================================================
#
# The port of `Rig::booted` and `Rig::reboot` of crates/hostkeeper-daemon/tests/support/mod.rs, and of `NativeHost::booted` of
# tests/support_host/mod.rs, which differ only in the daemon whose pass runs (the rig's, or the one whose ports announce apt).
#
# Deviations from the Rust:
#   * `booted` and `reboot` are free functions over a `Rig[H]`, not methods of it: `Rig` cannot import `boot` (API_startup C4), so
#     `testing_rig` stays below it and this module sits above both. `NativeHost.booted` forwards to `booted_on`.
#   * `booted_on` takes the state directory and a daemon, where the Rust method makes its own daemon: it is what both Rust
#     `booted`s do once they have one.
#   * The pair is a `Tuple[Daemon[P], BootReport]`, as the Rust `(Daemon, BootReport)`; the pass raises the `BootError` the Rust
#     `expect`s on, and a directory that cannot be made or set raises its `IoError`.
# =============================================================================

from hostkeeper_steps._sys import chmod, mkdir_p

from hostkeeper_daemon.boot import boot_pass
from hostkeeper_daemon.boot_types import BootReport
from hostkeeper_daemon.executor import Daemon
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.testing_launcher import LauncherHook
from hostkeeper_daemon.testing_ports import TestPorts
from hostkeeper_daemon.testing_rig import Rig

comptime _STATE_MODE: Int = 0o700
"""The mode of the state directory, as the daemon's start makes it."""
comptime SECOND_BOOT = "boot-2"
"""The boot id of the clock once the host booted again."""


def booted_on[P: DaemonPorts](state: String, var daemon: Daemon[P]) raises -> Tuple[Daemon[P], BootReport]:
    """`daemon`, on the state directory `state`, whose start pass ran: the directory is made (mode 0700) and the boot id of the
    clock is written. The daemon, and what the pass reported."""
    mkdir_p(state)
    chmod(state, _STATE_MODE)
    var report = boot_pass(daemon)
    return Tuple[Daemon[P], BootReport](daemon^, report^)


def booted[H: LauncherHook](rig: Rig[H]) raises -> Tuple[Daemon[TestPorts[H]], BootReport]:
    """A daemon on the rig's directories whose start pass ran: the boot id of the rig's clock is written."""
    return booted_on(rig.state, rig.daemon())


def reboot[H: LauncherHook](rig: Rig[H]):
    """The host booted again: the clock's boot id is `SECOND_BOOT`."""
    rig.clock.reboot(String(SECOND_BOOT))
