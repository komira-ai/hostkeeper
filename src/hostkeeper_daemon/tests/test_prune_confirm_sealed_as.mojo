# =============================================================================
# test_prune_confirm_sealed_as.mojo -- the versions of a package directory whose seal holds a tree digest, which the prune after a
# confirmed switch keeps as the release an unfinished update replaces.
# =============================================================================
#
# The port of `sealed_as` of crates/hostkeeper-daemon/src/prune_confirm.rs. The Rust tests of the prune (ported in test_prune_a.mojo,
# test_prune_b.mojo and test_prune_keep.mojo) reach it through an update on trial; these call it on its own: over seals that do and
# do not hold the digest, a seal that cannot be read or does not parse (it names no version), and a directory that cannot be listed
# (the error).
#
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import mkdir, mkdir_p, symlink, write_private
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.prune import Protected, prune_inputs
from hostkeeper_steps.seal import Seal

from hostkeeper_daemon.prune_confirm import sealed_as
from hostkeeper_daemon_health.testing_scratch import Scratch


def _digest(digit: String) -> String:
    """64 lower-case hex digits, each `digit`."""
    var out = String()
    for _ in range(64):
        out += digit
    return out^


def _version(dir: String, version: String, tree: String) raises:
    """The version `version` of the package directory `dir`: its tree, and its seal holding the tree digest `tree`."""
    mkdir_p(dir + "/" + version)
    write_private(dir + "/" + version + ".seal", Seal.new(tree, _digest("f")).to_json().as_bytes())


# Proves the versions named are exactly those whose seal holds the digest, the digest `1111...` is in
# the seals of 1.0.0 and 3.0.0, `2222...` in that of 2.0.0, and a digest no seal holds names none. Catches a prune that protects
# the wrong release of an update on trial, or none.
def test_the_versions_named_are_those_whose_seal_holds_the_digest() raises:
    var scratch = Scratch.new("sealed-as")
    var dir = scratch.join("web")
    mkdir(dir)
    _version(dir, "1.0.0", _digest("1"))
    _version(dir, "2.0.0", _digest("2"))
    _version(dir, "3.0.0", _digest("1"))
    var layout = Layout.package(dir)
    var ones = sealed_as(layout, _digest("1"))
    assert_equal(len(ones), 2)
    assert_true("1.0.0" in ones and "3.0.0" in ones, ", ".join(ones))
    var twos = sealed_as(layout, _digest("2"))
    assert_equal(len(twos), 1)
    assert_equal(twos[0], "2.0.0")
    assert_equal(len(sealed_as(layout, _digest("3"))), 0)
    _ = scratch^


# Proves a seal that cannot be read (a link where the file belongs, which is never followed) and one that is not a seal name no
# version, and do not stop the others from being named. Catches a damaged seal that ends the prune's reading of every version, or
# one that protects a version for a digest it does not hold.
def test_a_seal_that_cannot_be_read_or_parsed_names_no_version() raises:
    var scratch = Scratch.new("sealed-as-damaged")
    var dir = scratch.join("web")
    mkdir(dir)
    _version(dir, "1.0.0", _digest("1"))
    mkdir_p(dir + "/2.0.0")
    symlink("1.0.0.seal", dir + "/2.0.0.seal")
    mkdir_p(dir + "/3.0.0")
    write_private(dir + "/3.0.0.seal", "{".as_bytes())
    var found = sealed_as(Layout.package(dir), _digest("1"))
    assert_equal(len(found), 1)
    assert_equal(found[0], "1.0.0")
    _ = scratch^


# Proves a package directory that cannot be listed is an error and not an empty answer, with the text of the listing's failure: a
# path where no directory is. Catches a prune that reads a directory it could not list as one with no seals, and so protects no
# release.
def test_a_directory_that_cannot_be_listed_is_an_error() raises:
    var scratch = Scratch.new("sealed-as-missing")
    var layout = Layout.package(scratch.join("no-such-service"))
    var expected = String()
    try:
        _ = prune_inputs(layout, Protected())
    except e:
        expected = String(e)
    assert_true(expected.byte_length() > 0, "the listing of a missing directory failed")
    var text = String()
    try:
        _ = sealed_as(layout, _digest("1"))
    except e:
        text = String(e)
    assert_equal(text, expected)
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
