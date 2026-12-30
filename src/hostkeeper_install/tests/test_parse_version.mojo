# =============================================================================
# test_parse_version.mojo -- dpkg's grammars of a package's name and version, and its order of
# versions (`deb-version(7)`).
# =============================================================================
#
# The port of the four tests of crates/hostkeeper-install/tests/apt_parse.rs that are about
# `apt::version` (`a_package_name_follows_dpkgs_grammar`, `a_version_follows_dpkgs_grammar`,
# `versions_compare_as_dpkg_does` and `comparing_an_invalid_version_is_none`, under their names).
# `hostkeeper_install.apt_version.compare` answers an `Optional[Int]`: nothing for a string that is
# not a dpkg version, else -1, 0 or 1 (the Rust `Ordering`). The orders are what `dpkg
# --compare-versions` answers.
#
# New in the Mojo port: the order is a total order on the versions of the table (it is
# antisymmetric and transitive over every triple), and the bytes of a version are compared as
# bytes, not as characters.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.apt_version import compare, is_package, is_version


def _order(a: String, b: String, want: Int) raises:
    """`a` against `b` is `want`, and `b` against `a` is its opposite."""
    var forward = compare(a, b)
    assert_true(Bool(forward), a + " " + b)
    assert_equal(forward.value(), want, a + " " + b)
    var backward = compare(b, a)
    assert_true(Bool(backward), b + " " + a)
    assert_equal(backward.value(), -want, b + " " + a)


def _good_packages() -> List[String]:
    var out = List[String]()
    out.append("ab")
    out.append("mdm")
    out.append("libc6")
    out.append("1a")
    out.append("a+b.c-d")
    out.append("g++")
    out.append(String("a") * 128)
    return out^


def _bad_packages() -> List[String]:
    var out = List[String]()
    out.append("")
    out.append("a")
    out.append("Ab")
    out.append("aB")
    out.append("-a")
    out.append("+a")
    out.append(".a")
    out.append("a_b")
    out.append("a b")
    out.append("a:b")
    out.append("é1")
    out.append(String("a") * 129)
    return out^


# Proves a package name needs 2 to 128 bytes of `[a-z0-9+.-]` with a lower-case letter or digit
# first. Catches a name with an upper-case letter or an underscore that dpkg refuses, and a
# bound that is off by one.
def test_a_package_name_follows_dpkgs_grammar() raises:
    for good in _good_packages():
        assert_true(is_package(good), good)
    for bad in _bad_packages():
        assert_false(is_package(bad), bad)


# Proves a version is `[epoch:]upstream[-revision]` with an upstream that starts with a digit,
# and refuses an empty revision, a non-digit or empty epoch, a bad byte and more than 128 bytes.
# Catches a version string no dpkg could read being passed on to apt as a pin.
def test_a_version_follows_dpkgs_grammar() raises:
    var good = List[String]()
    good.append("1.0")
    good.append("1")
    good.append("1.0.0-1")
    good.append("1:2.0-1")
    good.append("0:1.0")
    good.append("1.0~rc1-1~bpo12+1")
    good.append("1.0-1-2")
    good.append("2.0+dfsg-1.1")
    good.append("1" + String("0") * 127)
    for version in good:
        assert_true(is_version(version), version)
    var bad = List[String]()
    bad.append("")
    bad.append("x-")
    bad.append("1.0-")
    bad.append("x:1.0")
    bad.append(":1.0")
    bad.append("a1")
    bad.append("-1")
    bad.append("1.0_1")
    bad.append("1.0-1_2")
    bad.append("1.0-1:2")
    bad.append("99999999999999999999:1")
    bad.append("1 0")
    bad.append("1" + String("0") * 128)
    for version in bad:
        assert_false(is_version(version), version)


# Proves the order of versions is dpkg's, pair by pair as `dpkg --compare-versions` answers:
# `~` before the end, the end before letters, letters before other bytes, numbers by value,
# the epoch first, and `1.0` equal to `1.0-0`.
# Catches a downgrade taken for an upgrade (or the reverse), which decides whether an install
# is a rollback.
def test_versions_compare_as_dpkg_does() raises:
    _order("1.0", "1.0-0", 0)
    _order("12", "1a", 1)
    _order("1.0", "1.0-1", -1)
    _order("1.0~rc1", "1.0", -1)
    _order("1.0~~", "1.0~", -1)
    _order("1.0~", "1.0", -1)
    _order("1.0~rc1", "1.0~rc2", -1)
    _order("1.0a", "1.0+", -1)
    _order("1.0a", "1.0", 1)
    _order("1.0", "1.0a", -1)
    _order("1.a", "1.0", 1)
    _order("1.~", "1.0", -1)
    _order("1~a", "1~", 1)
    _order("1.a", "1+", 1)
    _order("1a", "1.a", -1)
    _order("1.0.1", "1.0", 1)
    _order("1.0.0", "1.0", 1)
    _order("1.001", "1.1", 0)
    _order("00", "0", 0)
    _order("1.0010", "1.9", 1)
    _order("1.2.3", "1.2.10", -1)
    _order("19", "20", -1)
    _order("1.29", "1.30", -1)
    _order("1.199", "1.200", -1)
    _order("1:0.1", "2.0", 1)
    _order("2:1.0", "1:9.9", 1)
    _order("0:1.0", "1.0", 0)
    _order("2.2", "2.10", -1)
    _order("5", "5.0", -1)
    _order("1.0+dfsg", "1.0", 1)
    _order("1.0~rc1-1", "1.0-1", -1)
    _order("1.0-1", "1.0-2", -1)
    _order("1.0-10", "1.0-9", 1)
    _order("1.0-1a", "1.0-1", 1)
    _order("1.0-1~a", "1.0-1", -1)
    _order("1.0-1.1", "1.0-1", 1)
    _order("1.0-1+b1", "1.0-1", 1)
    _order("1.0.0-1~bpo12+1", "1.0.0-1", -1)
    _order("1.0-1", "1.0-1", 0)


# Proves a comparison with a string that is not a dpkg version is `None`, on either side.
# Catches an order made up for a string dpkg would refuse.
def test_comparing_an_invalid_version_is_none() raises:
    var bad = List[String]()
    bad.append("")
    bad.append("1.0-")
    bad.append("x1")
    bad.append("x:1")
    bad.append("1.0_1")
    for version in bad:
        assert_false(Bool(compare(version, "1.0")), version)
        assert_false(Bool(compare("1.0", version)), version)


# New in the Mojo port. Proves the order is transitive and antisymmetric over every triple of a
# chain of versions, and that two different spellings of one version are equal both ways.
# Catches a comparison that is right pair by pair on the table but not an order.
def test_the_order_is_transitive_over_a_chain_of_versions() raises:
    var chain = List[String]()
    chain.append("1.0~~")
    chain.append("1.0~")
    chain.append("1.0~rc1")
    chain.append("1.0")
    chain.append("1.0-1")
    chain.append("1.0-1+b1")
    chain.append("1.0.1")
    chain.append("1:0.1")
    chain.append("2:0.0")
    for i in range(len(chain)):
        for j in range(len(chain)):
            var got = compare(chain[i], chain[j]).value()
            var want = 0
            if i < j:
                want = -1
            elif i > j:
                want = 1
            assert_equal(got, want, chain[i] + " " + chain[j])
    assert_equal(compare("1.001", "1.1").value(), 0)
    assert_equal(compare("1.1", "1.001").value(), 0)


# New in the Mojo port. Proves bytes above ASCII never reach the comparison: a version with a
# non-ASCII byte is not a version. Catches a comparison that reads a character where dpkg reads
# a byte.
def test_a_non_ascii_byte_is_not_a_version() raises:
    assert_false(is_version("1.0é"))
    assert_false(Bool(compare("1.0é", "1.0")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
