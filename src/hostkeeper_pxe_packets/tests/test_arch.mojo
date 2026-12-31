# =============================================================================
# test_arch.mojo -- the architectures of option 93, the platforms they take, the boot sets and a MAC's text.
# =============================================================================
#
# The port of crates/hostkeeper-pxe-packets/tests/packets/arch.rs (each_option_93_value_takes_its_platform_or_none,
# each_linux_platform_has_its_boot_loaders_beside_boot_efi, boot_sets_hold_linux_platforms_and_refuse_a_mac,
# a_mac_is_shown_as_six_lower_case_pairs). Every case and every expected value is the Rust test's. No file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Platform

from hostkeeper_pxe_packets.arch import BootSets, BootSetsError, ClientArch, LoaderNames, same_platform
from hostkeeper_pxe_packets.mac import Mac
from hostkeeper_pxe_packets.testkit import assert_bytes, bs


def test_each_option_93_value_takes_its_platform_or_none() raises:
    """Proves every option 93 value from 0 to 65535 takes its platform: 7, 9 and 16 are x86-64, 11 and 19 arm64, and no
    other is installed; the value reads back, the five named values are 7, 9, 11, 16 and 19, and the text is the decimal
    value. Catches a BIOS (0) or 32-bit ARM (10) client given a boot file, and an arm64 value taken for x86-64."""
    for value in range(65536):
        var want = Optional[Platform]()
        if value == 7 or value == 9 or value == 16:
            want = Optional[Platform](Platform.LINUX_X86_64)
        elif value == 11 or value == 19:
            want = Optional[Platform](Platform.LINUX_ARM64)
        var arch = ClientArch.new(value)
        assert_true(same_platform(arch.platform(), want), String(value))
        assert_equal(arch.value(), value)
    assert_equal(ClientArch.EFI_BC.value(), 7)
    assert_equal(ClientArch.X86_64_UEFI.value(), 9)
    assert_equal(ClientArch.ARM64_UEFI.value(), 11)
    assert_equal(ClientArch.X86_64_UEFI_HTTP.value(), 16)
    assert_equal(ClientArch.ARM64_UEFI_HTTP.value(), 19)
    assert_equal(String(ClientArch.new(11)), "11")
    assert_equal(ClientArch.new(11).debug(), "ClientArch(11)")


def test_each_linux_platform_has_its_boot_loaders_beside_boot_efi() raises:
    """Proves the boot loaders of each Linux platform are in `hostkeeper/`, beside `boot.efi`, and a Mac has none. Catches
    an arm64 shim named for x86-64, or a boot set made for a Mac."""
    var x86 = LoaderNames.of(Platform.LINUX_X86_64)
    assert_true(Bool(x86))
    assert_true(x86.value() == LoaderNames(String("hostkeeper/shimx64.efi"), String("hostkeeper/grubx64.efi")))
    var arm = LoaderNames.of(Platform.LINUX_ARM64)
    assert_true(Bool(arm))
    assert_true(arm.value() == LoaderNames(String("hostkeeper/shimaa64.efi"), String("hostkeeper/grubaa64.efi")))
    assert_false(Bool(LoaderNames.of(Platform.DARWIN_ARM64)))


def test_boot_sets_hold_linux_platforms_and_refuse_a_mac() raises:
    """Proves boot sets hold the Linux platforms given, in `Platform`'s order whatever the order given, an empty set
    equals the default, and a Mac's platform is refused by name with the Rust text. Catches a boot set that lists arm64 before
    x86-64, one that holds a platform it was not given, and a Mac accepted."""
    var arm_only = List[Platform]()
    arm_only.append(Platform.LINUX_ARM64)
    var arm = BootSets.new(arm_only)
    var listed = arm.platforms()
    assert_equal(len(listed), 1)
    assert_true(listed[0] == Platform.LINUX_ARM64)
    assert_false(Bool(arm.loaders(Platform.LINUX_X86_64)))
    assert_true(arm.loaders(Platform.LINUX_ARM64).value() == LoaderNames.of(Platform.LINUX_ARM64).value())
    var arm_first = List[Platform]()
    arm_first.append(Platform.LINUX_ARM64)
    arm_first.append(Platform.LINUX_X86_64)
    var both = BootSets.new(arm_first)
    var both_listed = both.platforms()
    assert_equal(len(both_listed), 2)
    assert_true(both_listed[0] == Platform.LINUX_X86_64)
    assert_true(both_listed[1] == Platform.LINUX_ARM64)
    var none = BootSets.new(List[Platform]())
    assert_equal(len(none.platforms()), 0)
    assert_true(BootSets() == none)
    var with_mac = List[Platform]()
    with_mac.append(Platform.LINUX_X86_64)
    with_mac.append(Platform.DARWIN_ARM64)
    var refused = Optional[BootSetsError]()
    try:
        _ = BootSets.new(with_mac)
    except e:
        refused = Optional[BootSetsError](e.copy())
    assert_true(Bool(refused))
    assert_true(refused.value() == BootSetsError(Platform.DARWIN_ARM64))
    assert_equal(
        String(BootSetsError(Platform.DARWIN_ARM64)),
        "no boot set is made for the platform darwin-arm64: only linux-x86_64 and linux-arm64 boot from the network",
    )


def test_a_mac_is_shown_as_six_lower_case_pairs() raises:
    """Proves a MAC is written as six lower-case hex pairs joined by colons, its debug form is `Mac(..)` around that, and
    its octets read back. Catches upper-case digits, a missing leading zero and octets in another order."""
    var mac = Mac.of(0x0C, 0xC4, 0x7A, 0x1F, 0xAB, 0x02)
    assert_equal(String(mac), "0c:c4:7a:1f:ab:02")
    assert_equal(mac.debug(), "Mac(0c:c4:7a:1f:ab:02)")
    assert_bytes(mac.octets(), bs(0x0C, 0xC4, 0x7A, 0x1F, 0xAB, 0x02), "the octets")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
