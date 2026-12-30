# =============================================================================
# test_testing_manifest_hook_lines.mojo -- the manifest text the daemon's test doubles carry, with lines added to its `[hook]`
# table.
# =============================================================================
#
# The port of `manifest_with` of crates/hostkeeper-daemon/tests/support/mod.rs (lines 650-654) and `manifest` of
# crates/hostkeeper-daemon/src/testing.rs (lines 556-577). The Rust has no test of either; the text is what every test that builds
# an entry reads, so these tests assert it, in full, by exact equality.
#
# Deviations from the Rust: `manifest_with` takes its lines as a list (one line each); see testing_manifest.mojo.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_config import Platform

from hostkeeper_daemon.testing_manifest import manifest_text, manifest_with


def _base(service: String, version: String) -> String:
    return (
        'schema = 1\nname = "'
        + service
        + '"\nversion = "'
        + version
        + '"\nplatform = "'
        + Platform.current().as_str()
        + '"\nmin_hostkeeper = "0.1.0"\n\n[hook]\ncommand = ["bin/hook", "update-hook"]\nverify_deadline_secs = 1600\n\n'
        + "[hook.timeout_secs]\nprepare = 600\ncutover = 300\nverify = 1000\nrollback = 600\ncleanup = 1300\n"
    )


# Proves the manifest text of a service at a version is the one the loader accepts, in full: the schema, the name, the version, the
# platform the tests run on, the hook command `bin/hook update-hook` and the five timeouts. Catches a double whose manifest names
# another service or version than the one asked for.
def test_the_manifest_names_the_service_and_the_version() raises:
    assert_equal(manifest_text("web", "2.0.0"), _base("web", "2.0.0"))


# Proves the lines given to `manifest_with` are added to the `[hook]` table one to a line, in the order given: none adds an empty
# line, one adds that line, two are separated by a newline. Catches lines run together on one line, or put after the table's own
# keys, or out of order.
def test_hook_lines_are_added_to_the_hook_table_one_to_a_line() raises:
    var base = _base("web", "2.0.0")
    assert_equal(manifest_with("web", "2.0.0", List[String]()), base.replace("[hook]\n", "[hook]\n\n"))

    var one = List[String]()
    one.append('boot = "bin/boot"')
    assert_equal(manifest_with("web", "2.0.0", one), base.replace("[hook]\n", '[hook]\nboot = "bin/boot"\n'))

    var two = List[String]()
    two.append('boot = "bin/boot"')
    two.append('drain = "bin/drain"')
    assert_equal(
        manifest_with("web", "2.0.0", two),
        base.replace("[hook]\n", '[hook]\nboot = "bin/boot"\ndrain = "bin/drain"\n'),
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
