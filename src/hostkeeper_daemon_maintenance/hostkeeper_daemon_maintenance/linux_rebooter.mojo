# =============================================================================
# linux_rebooter.mojo -- the reboot of a Linux host: `systemctl reboot` under systemd, OpenRC's `reboot` under OpenRC.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_linux/rebooter.rs (lines 1-92, less its tests): `HostRebooter` runs one program
# with fixed arguments, as root, bounded by `REBOOT_DEADLINE_SECS`; exit 0 is the reboot asked for (the hook then ends, and the next
# cutover runs in the next boot), any other end is `RebootError.failed` naming the step and its exit and the first line of its standard
# error, or why it did not run (`run_ok`).
#
# Deviations from the Rust:
#   * the runner holds no program, so `HostRebooter` does: `systemd(tool)` runs `SYSTEMCTL` with ["reboot"], `openrc(tool)` runs
#     `REBOOT` with no arguments, each bounded by `REBOOT_DEADLINE_SECS` (assertable through `ToolCall`);
#   * `for_platform(PlatformKind)` is not here (`PlatformKind` is the daemon's, above this package): the daemon's wiring chooses
#     between `host_rebooter_systemd()`, `host_rebooter_openrc()` and `MaybeRebooter` empty (the Mac reboots through its own install,
#     step H29); `only_the_linux_platforms_have_a_reboot` is a test of the daemon;
#   * `host_rebooter_*` run over `ProcessToolRunner.in_c_locale()` (D2; the locale is irrelevant to the reboot).
# =============================================================================

from hostkeeper_daemon_maintenance.hook_ports import RebootError, Rebooter
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolRunner, run_ok

comptime SYSTEMCTL: String = "/usr/bin/systemctl"
"""The program that reboots a host under systemd."""

comptime REBOOT: String = "/sbin/reboot"
"""The program that reboots a host under OpenRC."""

comptime REBOOT_DEADLINE_SECS: UInt64 = 60
"""How long the program that asks for the reboot is given."""

comptime _SYSTEMD_STEP: String = "systemctl reboot"
"""The step's name in a failed reboot's reason, under systemd."""

comptime _OPENRC_STEP: String = "reboot"
"""The step's name in a failed reboot's reason, under OpenRC."""


struct HostRebooter[T: ToolRunner](Rebooter, Copyable, Movable):
    """The reboot of a Linux host: one program, run with fixed arguments."""

    var tool: Self.T
    var program: String
    """The program that reboots the host."""
    var what: String
    """The step's name in a failed reboot's text: `systemctl reboot` or `reboot`."""
    var args: List[String]
    """The arguments of `program`."""

    def __init__(out self, var tool: Self.T, var program: String, var what: String, var args: List[String]):
        self.tool = tool^
        self.program = program^
        self.what = what^
        self.args = args^

    @staticmethod
    def systemd(var tool: Self.T) -> Self:
        """The reboot through `tool`, running `SYSTEMCTL` with `reboot`."""
        var args = List[String]()
        args.append("reboot")
        return Self(tool^, String(SYSTEMCTL), String(_SYSTEMD_STEP), args^)

    @staticmethod
    def openrc(var tool: Self.T) -> Self:
        """The reboot through `tool`, running OpenRC's `REBOOT` with no arguments."""
        return Self(tool^, String(REBOOT), String(_OPENRC_STEP), List[String]())

    def reboot(self) raises RebootError:
        """Runs the program; exit 0 is the reboot asked for. Any other end is `RebootError.failed`, naming the step and its exit and
        the first line of its standard error, or why it did not run."""
        try:
            _ = run_ok(self.tool, self.what, self.program, self.args, REBOOT_DEADLINE_SECS)
        except text:
            raise RebootError.failed(text)


struct MaybeRebooter[T: ToolRunner](Rebooter, Copyable, Movable):
    """A host that may have no reboot wired: the Mac until its own install (step H29)."""

    var inner: Optional[HostRebooter[Self.T]]
    """The reboot, when the host has one."""

    def __init__(out self, var inner: Optional[HostRebooter[Self.T]]):
        self.inner = inner^

    def reboot(self) raises RebootError:
        """The inner reboot; `RebootError.not_wired()` when there is none."""
        if self.inner:
            self.inner.value().reboot()
        else:
            raise RebootError.not_wired()


def host_rebooter_systemd() -> HostRebooter[ProcessToolRunner]:
    """The reboot of a host under systemd: `SYSTEMCTL` as root, bounded by `REBOOT_DEADLINE_SECS`."""
    return HostRebooter[ProcessToolRunner].systemd(ProcessToolRunner.in_c_locale())


def host_rebooter_openrc() -> HostRebooter[ProcessToolRunner]:
    """The reboot of a host under OpenRC: `REBOOT` as root, bounded by `REBOOT_DEADLINE_SECS`."""
    return HostRebooter[ProcessToolRunner].openrc(ProcessToolRunner.in_c_locale())
