# =============================================================================
# test_platforms.mojo -- a platform: from a node's report, its name, and its
# order.
# =============================================================================
#
# The port of the platform tests of crates/hostkeeper-wire/src/names.rs. A
# platform is one of linux-x86_64, linux-arm64 and darwin-arm64, spelled as on
# the wire; a node's `os` and `arch` map to one, or to none.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_wire import Platform


def _same(got: Optional[Platform], want: Optional[Platform]) -> Bool:
    if not got or not want:
        return not got and not want
    return got.value() == want.value()


def _report(os: String, arch: String, want: Optional[Platform]) raises:
    assert_true(_same(Platform.from_report(os, arch), want), os + "/" + arch)


def test_a_node_report_maps_to_its_platform() raises:
    # Catches a pair mapped to another platform, `macos` on `x86_64` or an arch
    # spelled `aarch64` accepted, an `os` of another case accepted, and any pair
    # outside the table mapped to something.
    var none = Optional[Platform]()
    _report("linux", "x86_64", Optional[Platform](Platform.LINUX_X86_64))
    _report("linux", "arm64", Optional[Platform](Platform.LINUX_ARM64))
    _report("linux", "aarch64", none)
    _report("linux", "", none)
    _report("macos", "arm64", Optional[Platform](Platform.DARWIN_ARM64))
    _report("macos", "x86_64", none)
    _report("macos", "aarch64", none)
    _report("macos", "", none)
    _report("darwin", "arm64", none)
    _report("Linux", "x86_64", none)
    _report("windows", "x86_64", none)
    _report("", "x86_64", none)
    _report("", "", none)


def test_platform_names_round_trip() raises:
    # Catches a name that does not read back as its platform, a platform listed
    # twice or missing from `all`, and a written form that differs from the
    # name.
    var platforms = Platform.all()
    assert_equal(len(platforms), 3)
    assert_equal(String(platforms[0].as_str()), "linux-x86_64")
    assert_equal(String(platforms[1].as_str()), "linux-arm64")
    assert_equal(String(platforms[2].as_str()), "darwin-arm64")
    for i in range(len(platforms)):
        var platform = platforms[i]
        assert_true(_same(Platform.parse(String(platform.as_str())), Optional[Platform](platform)))
        assert_equal(String(platform), String(platform.as_str()))


def test_text_that_is_not_exactly_a_name_is_no_platform() raises:
    # The match is exact: no case folding, no trimming. Catches a near name
    # accepted.
    var bad = List[String]()
    bad.append("")
    bad.append("linux")
    bad.append("Linux-x86_64")
    bad.append("linux-x86_64 ")
    bad.append(" linux-x86_64")
    bad.append("darwin-x86_64")
    bad.append("macos-arm64")
    for i in range(len(bad)):
        assert_false(Bool(Platform.parse(bad[i])), bad[i])


def test_platforms_order_as_declared() raises:
    # `all` is in the order of the Rust enum's declaration, which its derived
    # order follows. Catches an order by name or a platform equal to another.
    var platforms = Platform.all()
    for i in range(len(platforms)):
        for j in range(len(platforms)):
            assert_equal(platforms[i] < platforms[j], i < j)
            assert_equal(platforms[i] <= platforms[j], i <= j)
            assert_equal(platforms[i] > platforms[j], i > j)
            assert_equal(platforms[i] >= platforms[j], i >= j)
            assert_equal(platforms[i] == platforms[j], i == j)
            assert_equal(platforms[i] != platforms[j], i != j)


def main() raises:
    test_a_node_report_maps_to_its_platform()
    test_platform_names_round_trip()
    test_text_that_is_not_exactly_a_name_is_no_platform()
    test_platforms_order_as_declared()
    print("test_platforms: PASS")
