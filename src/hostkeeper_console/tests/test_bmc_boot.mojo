# =============================================================================
# test_bmc_boot.mojo -- the boot device through the BMC, over the scripted double of the `ipmitool` port (bmc.mojo).
# =============================================================================
#
# Ports (crates/hostkeeper-console/src/bmc_tests.rs): bootdev_persistent_and_efi_build_their_options,
# the_boot_flags_are_read_back_into_the_answer, an_unread_boot_answer_fails_at_its_step.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_console.bmc import BOOT_FLAGS_READ, MAC_READ
from hostkeeper_console.bmc_types import BmcError, BootDevice, BootFlags, BootRequest, Step
from hostkeeper_console.rig import Fixture, MAC_ANSWER, asked, opened, show
from hostkeeper_console.scripted import Seen, three, two


def _boot_error(fixture: Fixture, request: BootRequest) -> BmcError:
    try:
        _ = fixture.bmc().set_boot_device(request)
    except e:
        return e
    return BmcError(-1)


def _read(data: String) raises -> BootFlags:
    var fixture = Fixture()
    var flags = String(
        "Boot parameter version: 1\nBoot parameter 5 is valid/unlocked\nBoot parameter data: ",
        data,
        "\n Boot Flags :\n   - Boot Flag Valid\n",
    )
    fixture.tool.session(three(MAC_ANSWER, "Set Boot Device to disk\n", flags))
    return fixture.bmc().set_boot_device(BootRequest(BootDevice.DISK, True, True))


# Proves: the boot device command names the device and, as asked, `options=persistent`, `options=efiboot` or both joined by a
# comma, then reads the flags back in the same session.
# Catches: a persistent request sent as a one-time override (the boot order would not stay), the EFI option dropped on a UEFI
# board, and options written as two words.
def test_bootdev_persistent_and_efi_build_their_options() raises:
    var devices = List[BootDevice]()
    var persistents = List[Bool]()
    var efis = List[Bool]()
    var commands = List[String]()
    devices.append(BootDevice.DISK)
    persistents.append(False)
    efis.append(False)
    commands.append("chassis bootdev disk")
    devices.append(BootDevice.DISK)
    persistents.append(True)
    efis.append(False)
    commands.append("chassis bootdev disk options=persistent")
    devices.append(BootDevice.PXE)
    persistents.append(False)
    efis.append(True)
    commands.append("chassis bootdev pxe options=efiboot")
    devices.append(BootDevice.BIOS)
    persistents.append(True)
    efis.append(True)
    commands.append("chassis bootdev bios options=persistent,efiboot")
    for i in range(len(devices)):
        var fixture = Fixture()
        var taken = String("Set Boot Device to ", devices[i].as_str(), "\n")
        fixture.tool.session(
            three(MAC_ANSWER, taken, "Boot parameter version: 1\nBoot parameter data: 0000000000\n")
        )
        var flags = fixture.bmc().set_boot_device(BootRequest(devices[i], persistents[i], efis[i]))
        assert_true(flags == BootFlags())
        var want = List[Seen]()
        want.append(opened(False))
        want.append(asked(MAC_READ))
        want.append(asked(commands[i]))
        want.append(asked(BOOT_FLAGS_READ))
        want.append(Seen.closed())
        assert_true(fixture.tool.seen() == want, show(fixture.tool.seen()))


# Proves: the answer is the flags the BMC holds, read from `Boot parameter data:`: valid, for every boot, UEFI and the device; a
# device the API does not name is none, and flags that are not valid are all empty, whatever their other bits.
# Catches: the request echoed as the answer (a persistent set taken on faith), the persistent and EFI bits swapped, and a device
# read from the wrong bits.
def test_the_boot_flags_are_read_back_into_the_answer() raises:
    assert_true(_read("e008000000") == BootFlags(Optional[BootDevice](BootDevice.DISK), True, True))
    assert_true(_read("C004000000") == BootFlags(Optional[BootDevice](BootDevice.PXE), True, False))
    assert_true(_read("a018000000") == BootFlags(Optional[BootDevice](BootDevice.BIOS), False, True))
    assert_true(_read("8014000000") == BootFlags(Optional[BootDevice](), False, False))
    assert_true(_read("6008000000") == BootFlags())
    assert_true(_read("8014000000") != BootFlags(Optional[BootDevice](BootDevice.PXE), False, False))


# Proves: a boot device answer that does not acknowledge the device, and flags that cannot be read, are each a failure at their
# step.
# Catches: an unacknowledged set answered as done, and unreadable flags answered as "no override".
def test_an_unread_boot_answer_fails_at_its_step() raises:
    var request = BootRequest(BootDevice.DISK, True, False)
    var fixture = Fixture()
    fixture.tool.session(two(MAC_ANSWER, "Set Boot Device to pxe\n"))
    assert_true(_boot_error(fixture, request) == BmcError.failed(Step.BOOT_DEVICE))
    var other = Fixture()
    other.tool.session(three(MAC_ANSWER, "Set Boot Device to disk\n", "Boot parameter 5\n"))
    assert_true(_boot_error(other, request) == BmcError.failed(Step.BOOT_FLAGS))


# Proves: a session lost after the boot device was asked is named as any other lost session, and nothing is asked after it.
# Catches: a lost session answered as flags read.
def test_a_session_lost_at_the_boot_device_is_unreachable() raises:
    var fixture = Fixture()
    fixture.tool.session(one_answer())
    assert_true(_boot_error(fixture, BootRequest(BootDevice.DISK, False, False)) == BmcError(BmcError.UNREACHABLE))
    assert_equal(len(fixture.tool.seen()), 4)


def one_answer() -> List[String]:
    var out = List[String]()
    out.append(MAC_ANSWER)
    return out^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
