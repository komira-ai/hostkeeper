# =============================================================================
# test_platform.mojo -- the closed set of platforms: the three spellings,
# nothing else, and the platform of the target the tests were compiled for.
# The port of crates/hostkeeper-config/tests/platform.rs.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config import Platform, UnknownPlatform


def _unknown(text: String) raises -> UnknownPlatform:
    """The error `text` is refused with; raises when it is a platform."""
    var caught = Optional[UnknownPlatform]()
    try:
        _ = Platform.parse(text)
    except e:
        caught = Optional[UnknownPlatform](e)
    if not caught:
        raise Error(String("read as a platform: ") + text)
    return caught.take()


# Proves each platform reads from and writes as exactly its spelling. Catches a
# spelling that does not round-trip.
def test_each_platform_reads_and_writes_its_spelling() raises:
    var platforms = List[Platform]()
    platforms.append(Platform.LINUX_X86_64)
    platforms.append(Platform.LINUX_ARM64)
    platforms.append(Platform.MACOS_ARM64)
    var spellings = List[String]()
    spellings.append("linux-x86_64")
    spellings.append("linux-arm64")
    spellings.append("macos-arm64")
    for i in range(len(platforms)):
        assert_equal(platforms[i].as_str(), spellings[i])
        assert_equal(String(platforms[i]), spellings[i])
        assert_true(Platform.parse(spellings[i]) == platforms[i])


# Proves `all` holds the three platforms once each, in the order of their
# spellings, so a list sorted by platform is sorted by spelling. Catches an
# order of platforms that differs from the order of their spellings.
def test_the_order_of_platforms_is_the_order_of_their_spellings() raises:
    var all = Platform.all()
    assert_equal(len(all), 3)
    assert_equal(all[0].as_str(), "linux-arm64")
    assert_equal(all[1].as_str(), "linux-x86_64")
    assert_equal(all[2].as_str(), "macos-arm64")
    for i in range(len(all)):
        for j in range(len(all)):
            assert_equal(all[i] < all[j], i < j)
            assert_equal(all[i] <= all[j], i <= j)
            assert_equal(all[i] > all[j], i > j)
            assert_equal(all[i] >= all[j], i >= j)
            assert_equal(all[i] == all[j], i == j)
            assert_equal(all[i] != all[j], i != j)
    assert_true(Platform.LINUX_ARM64 < Platform.LINUX_X86_64)
    assert_true(Platform.LINUX_X86_64 < Platform.MACOS_ARM64)


# Proves any other spelling is refused, naming it, with the full text. Catches
# another case, another name for the same CPU, another system, surrounding
# white space or the empty text being taken for a platform.
def test_any_other_spelling_is_refused() raises:
    var bad = List[String]()
    bad.append("")
    bad.append("Linux-x86_64")
    bad.append("LINUX-ARM64")
    bad.append("linux-amd64")
    bad.append("linux-aarch64")
    bad.append("linux_x86_64")
    bad.append("darwin-arm64")
    bad.append("macos-x86_64")
    bad.append("windows-x86_64")
    bad.append(" linux-arm64")
    bad.append("linux-arm64\n")
    bad.append("linux")
    var shown = List[String]()
    shown.append('""')
    shown.append('"Linux-x86_64"')
    shown.append('"LINUX-ARM64"')
    shown.append('"linux-amd64"')
    shown.append('"linux-aarch64"')
    shown.append('"linux_x86_64"')
    shown.append('"darwin-arm64"')
    shown.append('"macos-x86_64"')
    shown.append('"windows-x86_64"')
    shown.append('" linux-arm64"')
    shown.append('"linux-arm64\\n"')
    shown.append('"linux"')
    for i in range(len(bad)):
        var refused = _unknown(bad[i])
        assert_equal(refused.kind, UnknownPlatform.UNKNOWN)
        assert_equal(refused.text, bad[i])
        assert_equal(
            String(refused),
            shown[i]
            + " is not a platform: one of linux-x86_64, linux-arm64, macos-arm64",
        )
    assert_equal(
        String(UnknownPlatform.unknown("linux-amd64")),
        '"linux-amd64" is not a platform: one of linux-x86_64, linux-arm64, macos-arm64',
    )


# Proves `current` is one of the three platforms and prints as its spelling.
# Catches a `current` that names a platform outside the closed set. (The exact
# platform is the compile target, which only the target itself can state.)
def test_current_is_the_compile_target() raises:
    var current = Platform.current()
    assert_true(current in Platform.all())
    assert_true(Platform.parse(current.as_str()) == current)
    assert_equal(String(current), current.as_str())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
