# =============================================================================
# sol.mojo -- a Linux server's serial console through its BMC's Serial over LAN (sections 5.2, 6.1, 11.1, 12 and 17.3 of the
# console broker's design), over the `ipmi` port.
# =============================================================================
#
# The port of crates/hostkeeper-console/src/sol.rs. `activate_sol` first runs the checks in one shell session of the tool: the MAC
# read of every BMC call (nothing more is sent to a BMC with another MAC); Get Payload Activation Status (`PAYLOAD_STATUS`), so
# that a payload someone else holds, or that a holder left active, is `SOL_BUSY` and is never taken or deactivated (on this
# firmware `sol activate` takes the payload from its holder); `sol info`, and `sol set` of each bit rate that is not 115.2
# kbit/s. That session ends, and the activation is a run of the tool of its own, `sol activate` with the escape byte `SOL_ESCAPE`
# (`Invocation.sol`), which exits when the payload's session ends for any cause: no client byte can reach a prompt that takes
# commands. The cost is a gap of one session's setup, a few milliseconds, between the status read and the activation.
#
# When the stream ends on the coordinator's side (the browser left, a limit, a close), the tool is stopped and `deactivate_sol`
# runs `sol deactivate` in a session of its own, after the same MAC read: a stopped tool leaves its payload active at the BMC.
# When the tool ends on its own, `ended` names why from its standard error.
#
# Differences from the Rust: `activate_sol` and `deactivate_sol` are functions of a `Bmc` (Mojo has no second block of methods for
# a type), and the checks' session is closed by `close` before the activation opens, as the Rust drops it.
# =============================================================================

from hostkeeper_console.bmc import Bmc, ask, of_shell
from hostkeeper_console.bmc_parse import hex_byte, is_hex_byte, lines_of, named, trim, words_of
from hostkeeper_console.bmc_types import BmcError, Step
from hostkeeper_console.ipmi import Invocation, Tool, ToolText

comptime PAYLOAD_STATUS: StaticString = "raw 0x06 0x4a 0x01"
"""Get Payload Activation Status (net function 0x06, command 0x4a) of payload type 1, Serial over LAN: the instance capacity, then a
bit for each active instance, in two bytes."""

comptime SOL_INFO: StaticString = "sol info"
"""The command that reads the Serial over LAN settings, the two bit rates among them."""

comptime SOL_DEACTIVATE: StaticString = "sol deactivate"
"""The command that ends the payload's active instance."""

comptime BIT_RATE: StaticString = "115.2"
"""The bit rate of the fleet's serial standard, 115.2 kbit/s, as `sol info` and `sol set` write it."""

comptime _CLOSED_BY_BMC: StaticString = "sol session closed by bmc"
"""What the tool writes to its standard error when the BMC ended its Serial over LAN session: another session took the payload
(measured, section 17.3)."""


def activate_sol[T: Tool](bmc: Bmc[T]) raises BmcError -> T.ActivationT:
    """Opens the host's serial console, as the module says, and hands it over as the tool's streams. Raises what `Bmc.power`
    raises, and `SOL_BUSY` when the payload is active."""
    var shell = bmc.checked()
    var active = payload_active(ask(shell, String(PAYLOAD_STATUS)))
    if not active:
        raise BmcError.failed(Step.PAYLOAD_STATUS)
    if active.value():
        raise BmcError(BmcError.SOL_BUSY)
    var info = ask(shell, String(SOL_INFO))
    var repairs = bit_rate_repairs(info)
    for i in range(len(repairs)):
        # The tool says nothing of a set that worked; the next open reads the rate again.
        _ = ask(shell, repairs[i])
    # The checks' session ends (`exit`) before the activation's opens.
    shell.close()
    var activation: T.ActivationT
    try:
        activation = bmc.tool.activate(Invocation.sol(bmc.address, bmc.credential, bmc.settings))
    except e:
        raise of_shell(e)
    return activation^


def deactivate_sol[T: Tool](bmc: Bmc[T]) raises BmcError:
    """Ends the payload's active instance, in a session of its own after the MAC read."""
    var shell = bmc.checked()
    _ = ask(shell, String(SOL_DEACTIVATE))
    shell.close()


def taken(text: ToolText) -> Bool:
    """Whether the tool's standard error `text` says the BMC gave its payload to another session."""
    var lower = text.as_str().lower()
    return String(_CLOSED_BY_BMC) in lower


def ended(text: ToolText) -> BmcError:
    """Why an activated run ended on the tool's side, from what it wrote to its standard error: `SOL_BUSY` when the BMC gave the
    payload to another session, `BUSY` or `AUTH_FAILED` when its session could not be opened, else `UNREACHABLE`."""
    if taken(text):
        return BmcError(BmcError.SOL_BUSY)
    var found = named(text)
    if found:
        return found.take()
    return BmcError(BmcError.UNREACHABLE)


def payload_active(answer: String) -> Optional[Bool]:
    """Whether a `PAYLOAD_STATUS` answer says an instance is active: any bit of the two bytes after the capacity. None for an
    answer that is not those three bytes."""
    var bytes = List[Int]()
    var words = words_of(answer)
    for i in range(len(words)):
        if is_hex_byte(words[i]):
            bytes.append(hex_byte(words[i]))
    if len(bytes) != 3:
        return Optional[Bool]()
    return Optional[Bool]((bytes[1] | bytes[2]) != 0)


def _rate(info: String, name: String) -> Optional[String]:
    """The value of the first line of `info` that reads `name: value`."""
    var lines = lines_of(info)
    for i in range(len(lines)):
        var colon = lines[i].find(":")
        if not colon:
            continue
        var at = colon.value()
        if trim(String(lines[i][byte=0:at])) == name:
            return Optional[String](trim(String(lines[i][byte = at + 1 :])))
    return Optional[String]()


def bit_rate_repairs(info: String) -> List[String]:
    """The `sol set` commands for each bit rate a `SOL_INFO` answer gives as other than `BIT_RATE`; a rate the answer does not
    give is left alone."""
    var out = List[String]()
    var volatile = _rate(info, String("Volatile Bit Rate (kbps)"))
    if volatile and volatile.value() != String(BIT_RATE):
        out.append(String("sol set volatile-bit-rate 115.2"))
    var kept = _rate(info, String("Non-Volatile Bit Rate (kbps)"))
    if kept and kept.value() != String(BIT_RATE):
        out.append(String("sol set non-volatile-bit-rate 115.2"))
    return out^
