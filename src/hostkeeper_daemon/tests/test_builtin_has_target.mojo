# =============================================================================
# test_builtin_has_target.mojo -- whether a version directory is a repository version: it holds `target.json`, and a directory
# that cannot be looked into holds none.
# =============================================================================
#
# The port of `has_target` of crates/hostkeeper-daemon/src/builtin.rs. The Rust `has_target` is `dir.join(TARGET_FILE).exists()`,
# which is false for any path that cannot be looked at; the Rust built-in steps' tests reach it through a version directory that
# has the file and one that has not (ported in test_builtin_a.mojo and test_builtin_b.mojo). These tests call it on its own, with
# the case those do not reach: a path below a file.
#
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_false, assert_true

from hostkeeper_steps._sys import mkdir, write_private

from hostkeeper_daemon.builtin import has_target
from hostkeeper_daemon.target import TARGET_FILE
from hostkeeper_daemon_health.testing_scratch import Scratch


# Proves a directory with `target.json` is a repository version and one without is not. Catches a version read as a repository
# version for want of its target, or the other way.
def test_a_directory_is_a_repository_version_when_it_holds_the_target() raises:
    var scratch = Scratch.new("has-target")
    var with_target = scratch.join("with")
    var without = scratch.join("without")
    mkdir(with_target)
    mkdir(without)
    write_private(with_target + "/" + String(TARGET_FILE), "{}".as_bytes())
    assert_true(has_target(with_target))
    assert_false(has_target(without))
    assert_false(has_target(scratch.join("missing")))
    _ = scratch^


# Proves a path that cannot be looked into is no repository version and no error: a version directory that is a file (the lookup of
# `<file>/target.json` is refused by the operating system as not a directory), and a path holding a NUL byte. Catches a lookup whose
# failure ends the step instead of reading as no target.
def test_a_path_that_cannot_be_looked_into_is_no_repository_version() raises:
    var scratch = Scratch.new("has-target-file")
    var file = scratch.join("a-file")
    write_private(file, "x".as_bytes())
    assert_false(has_target(file))
    assert_false(has_target(scratch.path + "/bad" + chr(0)))
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
