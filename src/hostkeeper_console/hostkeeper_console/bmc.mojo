# =============================================================================
# bmc.mojo -- a Linux server's power and boot device through its BMC (decisions D6 and D8, sections 6.1, 11.3, 11.4 and 17.3 of
# the console broker's design), over the `ipmi` port.
# =============================================================================
#
# The port of crates/hostkeeper-console/src/bmc.rs. Every call is one session of the tool, and its first command reads the BMC's
# MAC address in one exchange (`MAC_READ`, Get LAN Configuration Parameters, parameter 5 of channel 1). Only when it equals the MAC
# of the host's inventory record does anything else go to the BMC; otherwise the answer is `BmcError.ADDRESS_MISMATCH` and nothing
# was sent.
#
# - `Bmc.power` reads the power state, then sends the action: `on` instead of `cycle` to a host that is off, nothing for `status`.
# - `Bmc.set_boot_device` sets the device (`chassis bootdev`, with `options=persistent` and `options=efiboot` as asked) and reads
#   the boot flags back (`chassis bootparam get 5`), so the answer is what the BMC holds, not what was asked.
#
# A session that cannot be opened is named from the tool's standard error: no free session is `BUSY`. At its default verbosity the
# tool says the same one line for a BMC that did not answer and for a credential the BMC refused, so a failure the first run does
# not name is followed by one run with `-v`, which opens a session and sends no command, and whose text names a refused credential
# (`AUTH_FAILED`); anything else is `UNREACHABLE`. The tool's text is in no error. A host's serial console over Serial over LAN is
# `sol.mojo`'s.
#
# Differences from the Rust: `Bmc` is generic over the tool and holds a copy of it (a `Tool` is `Copyable`: the tool the
# coordinator holds shares its state between copies), of the address, the settings and the MAC, and the credential in an
# `ArcPointer`. A session is ended by its `close` where the Rust drops it (see `ipmi.mojo`).
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_enrollment.names import MacAddress

from hostkeeper_console.address import Address
from hostkeeper_console.bmc_parse import (
    boot_device_command,
    has_line,
    named,
    parse_boot_flags,
    parse_mac,
    parse_power_state,
)
from hostkeeper_console.bmc_types import (
    BmcError,
    BootFlags,
    BootRequest,
    PowerAction,
    PowerAnswer,
    PowerState,
    Step,
)
from hostkeeper_console.credential import BmcCredential
from hostkeeper_console.ipmi import Invocation, Settings, Shell, ShellError, Tool

comptime MAC_READ: StaticString = "raw 0x0c 0x02 0x01 0x05 0x00 0x00"
"""The command that reads the BMC's MAC address in one exchange: Get LAN Configuration Parameters (net function 0x0c, command 0x02),
channel 1, parameter 5, set 0, block 0. Its answer is the parameter's revision and the six octets."""

comptime POWER_STATUS: StaticString = "chassis power status"
"""The command that reads the power state."""

comptime BOOT_FLAGS_READ: StaticString = "chassis bootparam get 5"
"""The command that reads the boot flags back (System Boot Options, parameter 5)."""


def of_shell(why: ShellError) -> BmcError:
    """The error of a run of the tool that gave no answer."""
    if why.kind == ShellError.START:
        return BmcError.failed(Step.START)
    if why.kind == ShellError.DEADLINE:
        return BmcError(BmcError.UNREACHABLE)
    var found = named(why.text)
    if found:
        return found.value()
    return BmcError(BmcError.UNREACHABLE)


def ask[S: Shell](mut shell: S, command: String) raises BmcError -> String:
    """`command`'s answer in `shell`."""
    var answer: String
    try:
        answer = shell.ask(command)
    except e:
        raise of_shell(e)
    return answer^


struct Bmc[T: Tool](Copyable, Movable):
    """The BMC of one host: where it is, the MAC it must have, and how the tool reaches it."""

    var tool: Self.T
    """The tool."""
    var address: Address
    """The BMC's address."""
    var credential: ArcPointer[BmcCredential]
    """The one BMC credential."""
    var settings: Settings
    """How the tool is run."""
    var mac: MacAddress
    """The BMC MAC of the host's inventory record."""

    def __init__(
        out self,
        tool: Self.T,
        address: Address,
        credential: ArcPointer[BmcCredential],
        settings: Settings,
        mac: MacAddress,
    ):
        self.tool = tool.copy()
        self.address = address.copy()
        self.credential = credential
        self.settings = settings
        self.mac = mac.copy()

    def power(self, action: PowerAction) raises BmcError -> PowerAnswer:
        """Reads the host's power and sends `action`, as the module says."""
        var shell = self.checked()
        var state = parse_power_state(ask(shell, String(POWER_STATUS)))
        if not state:
            raise BmcError.failed(Step.POWER_STATUS)
        var sent = action
        if action == PowerAction.CYCLE and state.value() == PowerState.OFF:
            sent = PowerAction.ON
        if sent != PowerAction.STATUS:
            var answer = ask(shell, String("chassis power ", sent.as_str()))
            if not has_line(answer, String("Chassis Power Control: ", sent.acknowledgement())):
                raise BmcError.failed(Step.POWER_COMMAND)
        shell.close()
        return PowerAnswer(state.value(), sent)

    def set_boot_device(self, request: BootRequest) raises BmcError -> BootFlags:
        """Sets the boot device as `request` says and reads the flags back, as the module says."""
        var shell = self.checked()
        var answer = ask(shell, boot_device_command(request))
        if not has_line(answer, String("Set Boot Device to ", request.device.as_str())):
            raise BmcError.failed(Step.BOOT_DEVICE)
        var flags = parse_boot_flags(ask(shell, String(BOOT_FLAGS_READ)))
        shell.close()
        if not flags:
            raise BmcError.failed(Step.BOOT_FLAGS)
        return flags.take()

    def check(self) raises BmcError:
        """Whether a call would reach the host's BMC at the address: a session in which the BMC's MAC is read and compared with
        the record's, and nothing else is sent. Raises `ADDRESS_MISMATCH` for another MAC, or the session's own error."""
        var shell = self.checked()
        shell.close()

    def checked(self) raises BmcError -> Self.T.ShellT:
        """An open session in which the BMC's MAC was read and equals the record's. A session that fails a check is closed
        when the error leaves this function."""
        var shell = self.open()
        var octets = parse_mac(ask(shell, String(MAC_READ)))
        if not octets:
            raise BmcError.failed(Step.MAC_READ)
        if octets.value() != self.mac.octets():
            raise BmcError(BmcError.ADDRESS_MISMATCH)
        return shell^

    def open(self) raises BmcError -> Self.T.ShellT:
        """A session, or the error that names why there is none."""
        var shell: Self.T.ShellT
        try:
            shell = self.tool.open(self.invocation(False))
        except e:
            raise self.refusal(e)
        return shell^

    def refusal(self, why: ShellError) -> BmcError:
        """The error of a first run that gave no session: a text the tool's standard error names, else what one run with `-v`
        says."""
        if why.kind == ShellError.ENDED:
            var found = named(why.text)
            if found:
                return found.take()
            return self.diagnose()
        return of_shell(why)

    def diagnose(self) -> BmcError:
        """Why a session could not be opened, from one run with `-v` that sends no command. A run that opens one now says the
        first run was not answered."""
        try:
            var shell = self.tool.open(self.invocation(True))
            shell.close()
            return BmcError(BmcError.UNREACHABLE)
        except e:
            if e.kind == ShellError.ENDED:
                var found = named(e.text)
                if found:
                    return found.take()
                return BmcError(BmcError.UNREACHABLE)
            return of_shell(e)

    def invocation(self, verbose: Bool) -> Invocation:
        """The run of the tool for a shell session (with `-v` when `verbose`)."""
        return Invocation.new(self.address, self.credential, self.settings, verbose)
