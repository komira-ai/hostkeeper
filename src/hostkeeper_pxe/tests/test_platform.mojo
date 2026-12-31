# =============================================================================
# test_platform.mojo -- the platforms network install has a boot set for.
#
# The port of the unit test of crates/hostkeeper-pxe/src/platform.rs, with the same name:
# each_platform_has_its_spelling_and_architecture_names. Every assertion of the Rust test is here.
#
# New in the Mojo port: the order of the two platforms (by spelling) and `Writable`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_pxe.platform import BootPlatform, NoBootSet


def test_each_platform_has_its_spelling_and_architecture_names() raises:
    """Proves each platform reads back from its spelling and carries the deb and UEFI architecture names Ubuntu's files use, and
    that every other spelling, a Mac's included, is refused by name. Catches an arm64 machine given the amd64 deb or the x64
    shim, and a Mac taken as a platform that boots from the network."""
    var all = BootPlatform.all()
    assert_equal(len(all), 2)
    assert_equal(String(all[0]), "linux-arm64")
    assert_equal(all[0].deb_arch(), "arm64")
    assert_equal(all[0].efi_arch(), "aa64")
    assert_equal(String(all[1]), "linux-x86_64")
    assert_equal(all[1].deb_arch(), "amd64")
    assert_equal(all[1].efi_arch(), "x64")
    for platform in all:
        assert_true(BootPlatform.parse(platform.as_str()) == platform)
    var refused = String()
    try:
        _ = BootPlatform.parse("macos-arm64")
    except e:
        assert_true(e == NoBootSet("macos-arm64"))
        refused = String(e)
    assert_equal(refused, '"macos-arm64" is not a platform with a boot set: linux-x86_64 or linux-arm64')
    assert_equal(
        String(NoBootSet("x")), '"x" is not a platform with a boot set: linux-x86_64 or linux-arm64'
    )


def test_the_platforms_are_ordered_by_their_spelling() raises:
    """Proves the platforms compare by spelling, so a run fetches, seals and lists them in the order of their names. Catches
    a set listed in the order the platforms were asked for."""
    assert_true(BootPlatform.LINUX_ARM64 < BootPlatform.LINUX_X86_64)
    assert_false(BootPlatform.LINUX_X86_64 < BootPlatform.LINUX_ARM64)
    assert_true(BootPlatform.LINUX_ARM64 != BootPlatform.LINUX_X86_64)
    assert_true(NoBootSet("a") != NoBootSet("b"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
