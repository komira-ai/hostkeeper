# =============================================================================
# bootid.mojo -- the boot id of a Mac: the UUID of `kern.bootsessionuuid`.
# =============================================================================
#
# The port of crates/hostkeeper-launchd/src/bootid.rs. The kernel's boot session UUID changes at each boot; a `BootIdSource` of
# hostkeeper_steps reads it for the step clock.
#
# Deviations from the Rust: komira's `macos_sys` has `sysctl_int` only, and this package writes no FFI of its own, so the real
# source runs `/usr/sbin/sysctl -n kern.bootsessionuuid` through a `CommandRunner` and reads its output. It is compiled on every
# host (it is a command, not a call): the Rust's `SysctlBootId` exists on a Mac only. A command that cannot run, that ends by a
# signal or that exits with a code is a read error of the source.
# =============================================================================

from hostkeeper_observe.ports import CommandOutput, CommandRunner
from hostkeeper_observe.error import RunError
from hostkeeper_steps._sys import IoError
from hostkeeper_steps._text import utf8_lossy
from hostkeeper_steps.clock import BootId, BootIdError, BootIdSource

comptime BOOT_SESSION_UUID = "kern.bootsessionuuid"
"""The sysctl that holds the UUID of this boot."""
comptime SYSCTL = "/usr/sbin/sysctl"
"""The Mac's `sysctl`."""
comptime _DEADLINE_MS: UInt64 = 30_000


def parse_boot_session_uuid(text: String) raises BootIdError -> BootId:
    """The boot id in the text `sysctl -n` prints: trimmed, refused when empty or not a UUID."""
    return BootId.uuid(BOOT_SESSION_UUID, text)


struct SysctlBootId[R: CommandRunner](BootIdSource, Copyable, Movable):
    """The boot id read by `sysctl -n kern.bootsessionuuid`, through a command runner."""

    var _runner: Self.R

    def __init__(out self, runner: Self.R):
        self._runner = runner.copy()

    def read(self) raises BootIdError -> BootId:
        var argv = List[String]()
        argv.append(String(SYSCTL))
        argv.append("-n")
        argv.append(String(BOOT_SESSION_UUID))
        var output: CommandOutput
        try:
            output = self._runner.run(argv, _DEADLINE_MS)
        except e:
            raise BootIdError.read(String(BOOT_SESSION_UUID), IoError.other(String(e)))
        if not output.exit_code:
            raise BootIdError.read(String(BOOT_SESSION_UUID), IoError.other("sysctl ended by a signal"))
        if output.exit_code.value() != 0:
            raise BootIdError.read(
                String(BOOT_SESSION_UUID), IoError.other("sysctl exited with Some(" + String(output.exit_code.value()) + ")")
            )
        return parse_boot_session_uuid(utf8_lossy(Span(output.stdout)))
