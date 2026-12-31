# =============================================================================
# test_installed_links.mojo -- the version a link of a package directory names when its target ends in a slash, and the union of
# two lists of services when one of them names a service twice.
# =============================================================================
#
# The port of `linked_version` and the `BTreeMap` union of crates/hostkeeper-daemon/src/installed.rs. The Rust reads the link's
# target with `Path::file_name`, which skips trailing slashes; the Mojo port trims them by hand (`linked_version`), and the Rust's
# map has no repeats by construction, where `merge_names` drops an adjacent repeat of a sorted list.
#
# Not ported: nothing; the Rust tests of this module are in tests/status.rs and tests/prune.rs, and run the other paths of these
# functions (ported in test_status.mojo and test_prune_a.mojo).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import ServiceName

from hostkeeper_steps._sys import join, mkdir_p, symlink

from hostkeeper_daemon.installed import CURRENT, PREVIOUS, linked_version, merge_names
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon_health.testing_scratch import Scratch


def _version_of(target: String, link: String, test: String) raises -> Optional[String]:
    """The version `linked_version` reads from a link `link` of `web` that leads to `target`."""
    var scratch = Scratch.new(test)
    var dir = scratch.join("web")
    mkdir_p(dir)
    symlink(target, join(dir, link))
    var found = linked_version(scratch.path, name("web"), link)
    var out = Optional[String]()
    if found:
        out = Optional[String](found.value().as_str())
    _ = scratch^
    return out^


# Proves a link whose target ends in one slash or several still names its version, and a target that is a bare slash names none:
# `1.0.0/` and `../web/1.0.0//` are version 1.0.0, `/` is no version. Catches a link written with a trailing slash that reads as
# no version, so the host looks as if it ran nothing.
def test_a_link_target_that_ends_in_slashes_names_its_version() raises:
    var one = _version_of("1.0.0/", CURRENT, "installed_slash_one")
    assert_true(Bool(one), "one slash")
    assert_equal(one.value(), "1.0.0")
    var many = _version_of("../web/1.0.0//", PREVIOUS, "installed_slash_many")
    assert_true(Bool(many), "two slashes")
    assert_equal(many.value(), "1.0.0")
    assert_false(Bool(_version_of("/", CURRENT, "installed_slash_only")), "a bare slash")


# Proves a service a list names twice is in the union once, in the order of the names: `[web, web]` and `[api]` are `[api, web]`,
# and `[web, web]` against nothing is `[web]`. Catches a union that lists a service twice, which `status` would then report twice.
def test_a_service_named_twice_in_one_list_is_united_once() raises:
    var twice = List[ServiceName]()
    twice.append(name("web"))
    twice.append(name("web"))
    var api = List[ServiceName]()
    api.append(name("api"))
    var both = merge_names(twice, api)
    assert_equal(len(both), 2)
    assert_equal(both[0], name("api"))
    assert_equal(both[1], name("web"))
    var alone = merge_names(twice, List[ServiceName]())
    assert_equal(len(alone), 1)
    assert_equal(alone[0], name("web"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
