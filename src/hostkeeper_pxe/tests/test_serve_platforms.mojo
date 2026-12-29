# =============================================================================
# test_serve_platforms.mojo -- the one platform under its three spellings.
# =============================================================================
#
# The port of the test of crates/hostkeeper-pxe/src/serve/platforms.rs (each_platform_keeps_its_architecture_across_its_spellings),
# with the Mojo-only checks of the lookups the server makes of a platform.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_pxe.platform import BootPlatform
from hostkeeper_pxe_packets.dhcp import Mode
from hostkeeper_pxe_seed.inputs import LinuxPlatform
from hostkeeper_pxe_seed.menu import Mode as MenuMode
from hostkeeper_wire import Platform

from hostkeeper_pxe.serve_platforms import (
    boot_of,
    boot_sets,
    has_platform,
    linux_of_boot,
    loaders_of,
    menu_mode,
    wire_of,
)


def test_each_platform_keeps_its_architecture_across_its_spellings() raises:
    """Proves that each sealed platform is the same Linux platform for the menus, the packets and the release, with the
    loader names of its own architecture. Catches an arm64 boot set served under the x86-64 names, or the reverse."""
    assert_true(linux_of_boot(BootPlatform.LINUX_X86_64) == LinuxPlatform.X86_64)
    assert_true(linux_of_boot(BootPlatform.LINUX_ARM64) == LinuxPlatform.ARM64)
    assert_true(wire_of(LinuxPlatform.X86_64) == Platform.LINUX_X86_64)
    assert_true(wire_of(LinuxPlatform.ARM64) == Platform.LINUX_ARM64)
    assert_equal(loaders_of(LinuxPlatform.X86_64).shim, "hostkeeper/shimx64.efi")
    assert_equal(loaders_of(LinuxPlatform.ARM64).grub, "hostkeeper/grubaa64.efi")
    assert_true(menu_mode(Mode.PROXY) == MenuMode.PROXY)
    assert_true(menu_mode(Mode.ROUTER) == MenuMode.ROUTER)
    var arm = List[LinuxPlatform]()
    arm.append(LinuxPlatform.ARM64)
    var sets = boot_sets(arm)
    var platforms = sets.platforms()
    assert_equal(len(platforms), 1)
    assert_true(platforms[0] == Platform.LINUX_ARM64)


def test_a_boot_set_is_found_by_its_platform() raises:
    """Proves that `has_platform` finds a platform in a list and not outside it, and that `boot_of` is the inverse of
    `linux_of_boot`. Catches a lookup that answers for a platform the server holds no boot set of."""
    var x86 = List[LinuxPlatform]()
    x86.append(LinuxPlatform.X86_64)
    assert_true(has_platform(x86, LinuxPlatform.X86_64))
    assert_false(has_platform(x86, LinuxPlatform.ARM64))
    assert_false(has_platform(List[LinuxPlatform](), LinuxPlatform.X86_64))
    assert_true(boot_of(LinuxPlatform.X86_64) == BootPlatform.LINUX_X86_64)
    assert_true(boot_of(LinuxPlatform.ARM64) == BootPlatform.LINUX_ARM64)
    assert_true(linux_of_boot(boot_of(LinuxPlatform.ARM64)) == LinuxPlatform.ARM64)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
