# =============================================================================
# test_bmc_parse.mojo -- the readers of the BMC tool's text, and the names of actions and devices (bmc_parse.mojo, bmc_types.mojo).
# =============================================================================
#
# Ports (crates/hostkeeper-console/src/bmc_tests.rs): the_mac_is_the_six_octets_after_the_revision,
# boot_flags_are_read_only_from_a_whole_data_line, actions_and_devices_have_their_names. Added here: the readers of the power
# state and of the tool's refusals, which the Rust tests reach only through the calls.
#
# Differences from the Rust: the non-UTF-8-free answer with a two-byte character is built with `chr`, as Mojo sources here hold no
# escapes for it.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_console.bmc import MAC_READ
from hostkeeper_console.bmc_parse import (
    boot_device_command,
    has_line,
    named,
    parse_boot_flags,
    parse_mac,
    parse_power_state,
    trim,
)
from hostkeeper_console.bmc_types import BmcError, BootDevice, BootFlags, BootRequest, PowerAction, PowerState
from hostkeeper_console.ipmi import PROMPT, ToolText


def _is_mac(answer: String, want: List[Int]) -> Bool:
    var got = parse_mac(answer)
    if not got:
        return False
    var octets = got.take()
    if len(octets) != len(want):
        return False
    for i in range(len(want)):
        if Int(octets[i]) != want[i]:
            return False
    return True


def _mac() -> List[Int]:
    var out = List[Int]()
    out.append(0x0C)
    out.append(0xC4)
    out.append(0x7A)
    out.append(0)
    out.append(0)
    out.append(2)
    return out^


# Proves: the MAC is read from the lines of two-digit hex bytes only, across lines, and is exactly the revision and six octets: an
# echoed command, a prompt and other lines are passed over, and a count other than seven bytes is no MAC.
# Catches: the echoed command's bytes read as the MAC, and a short or long answer compared as a MAC.
def test_the_mac_is_the_six_octets_after_the_revision() raises:
    var echoed = String(PROMPT, MAC_READ, "\n 11 0c c4 7a\n 00 00 02\n")
    assert_true(_is_mac(echoed, _mac()))
    assert_true(_is_mac(" 11 0C C4 7A 00 00 02", _mac()))
    assert_false(Bool(parse_mac(" 11 0c c4 7a 00 00")))
    assert_false(Bool(parse_mac(" 11 0c c4 7a 00 00 02 03")))
    assert_false(Bool(parse_mac(" 11 0c c4 7a 00 00 0g")))
    assert_false(Bool(parse_mac("\n\n")))
    assert_false(Bool(parse_mac("")))


# Proves: boot flags that are missing, short, of an odd length, or not hex are unread, and a valid line is read wherever it is
# among the others.
# Catches: a short answer read past its end, and a stray line read as the flags.
def test_boot_flags_are_read_only_from_a_whole_data_line() raises:
    var unread = List[String]()
    unread.append("")
    unread.append("Boot parameter version: 1\n")
    unread.append("Boot parameter data: 80\n")
    unread.append("Boot parameter data: 80080\n")
    unread.append("Boot parameter data: zz08000000\n")
    unread.append("Boot parameter data: 80zz000000\n")
    unread.append(String("Boot parameter data: 8", chr(0xE9), "0800000\n"))
    for i in range(len(unread)):
        assert_false(Bool(parse_boot_flags(unread[i])), unread[i])
    var read = parse_boot_flags("x\n  Boot parameter data: c008  \ny\n")
    assert_true(Bool(read))
    assert_true(read.take() == BootFlags(Optional[BootDevice](BootDevice.DISK), True, False))


# Proves: the names an audit line and a command use for each action and device, and the command of a request.
# Catches: an action audited under another's name.
def test_actions_and_devices_have_their_names() raises:
    var actions = List[PowerAction]()
    actions.append(PowerAction.STATUS)
    actions.append(PowerAction.ON)
    actions.append(PowerAction.OFF)
    actions.append(PowerAction.SOFT)
    actions.append(PowerAction.CYCLE)
    actions.append(PowerAction.RESET)
    var names = String("status on off soft cycle reset").split(" ")
    for i in range(len(actions)):
        assert_equal(actions[i].as_str(), String(names[i]))
    assert_equal(BootDevice.PXE.as_str(), "pxe")
    assert_equal(BootDevice.DISK.as_str(), "disk")
    assert_equal(BootDevice.BIOS.as_str(), "bios")
    assert_equal(PowerAction.STATUS.acknowledgement(), "")
    assert_equal(PowerAction.CYCLE.acknowledgement(), "Cycle")
    assert_equal(String(PowerAction.SOFT), "soft")
    assert_equal(String(PowerState.ON), "On")
    assert_equal(String(PowerState.OFF), "Off")
    assert_equal(String(BootDevice.PXE), "Pxe")
    assert_equal(boot_device_command(BootRequest(BootDevice.PXE, False, False)), "chassis bootdev pxe")
    assert_equal(
        boot_device_command(BootRequest(BootDevice.BIOS, True, True)), "chassis bootdev bios options=persistent,efiboot"
    )


# Proves: the power state is the first line that says on or off, whatever is around it, and an answer of neither is unread; a
# line is found only when it is the whole wanted text, trimmed.
# Catches: a state read out of an echoed command or a longer sentence.
def test_the_power_state_and_the_lines_are_read_whole() raises:
    var on = parse_power_state("ipmitool> chassis power status\nChassis Power is on\n")
    assert_true(Bool(on) and on.value() == PowerState.ON)
    var off = parse_power_state("  Chassis Power is off  \n")
    assert_true(Bool(off) and off.value() == PowerState.OFF)
    assert_false(Bool(parse_power_state("Chassis Power is unknown\n")))
    assert_false(Bool(parse_power_state("Chassis Power is online\n")))
    assert_false(Bool(parse_power_state("")))
    assert_true(has_line("a\n  wanted  \nb", "wanted"))
    assert_false(has_line("a\nnot wanted\nb", "wanted"))
    assert_equal(trim(" \t x y \r\n"), "x y")
    assert_equal(trim(""), "")


# Proves: the tool's refusals are named in any case of its text: no free session is busy, each handshake refusal is a refused
# credential, anything else is no name.
# Catches: a busy BMC told as an unreachable one, and a refused credential never diagnosed.
def test_the_tools_refusals_are_named() raises:
    var busy = named(ToolText(String("Error: INSUFFICIENT RESOURCES FOR SESSION\n")))
    assert_true(Bool(busy) and busy.value() == BmcError(BmcError.BUSY))
    var auth = named(ToolText(String("RAKP 2 HMAC is invalid\n")))
    assert_true(Bool(auth) and auth.value() == BmcError(BmcError.AUTH_FAILED))
    var auth2 = named(ToolText(String("RAKP 2 message indicates an error : unauthorized name\n")))
    assert_true(Bool(auth2) and auth2.value() == BmcError(BmcError.AUTH_FAILED))
    assert_false(Bool(named(ToolText(String("Error: no response\n")))))
    assert_false(Bool(named(ToolText(String("")))))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
