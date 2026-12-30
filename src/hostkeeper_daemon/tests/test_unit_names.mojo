# =============================================================================
# test_unit_names.mojo -- the run units the daemon's tests give a service, spelled for the platform the daemon checks them on.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/unit_names.rs: a_run_unit_is_spelled_as_a_unit_of_the_service_on_each_platform and
# the_unit_of_a_test_is_spelled_for_the_platform_it_is_built_for. Both are ported whole: `unit_for` is a pure spelling (the
# Mac's launchd label is a string, no Mac is needed to check it against `launchd_label`), so the Mac half of the first test
# runs on Linux as the Rust one does.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_config.names import UnitName, launchd_label
from hostkeeper_config.platform import Platform

from hostkeeper_daemon.testing_host import unit, unit_for


# Proves a Mac's run unit of the service is a launchd label of it, and a Linux host's (x86-64 and arm64) is a systemd unit
# of it that is not a template, so that the daemon's check of a manifest accepts each on the platform it is spelled for.
# Catches a test spelling that the daemon's own unit-name rule refuses: a Mac label that is not `<service>.<part>`, or a Linux
# unit that is not `<service>-<part>.service` of the service.
def test_a_run_unit_is_spelled_as_a_unit_of_the_service_on_each_platform() raises:
    var parts: List[String] = ["gone", "new", "two", "a1"]
    for part in parts:
        var label = unit_for(Platform.MACOS_ARM64, "web", part)
        assert_equal(label, "web." + part)
        assert_equal(launchd_label("web", label), label)
        var platforms = [Platform.LINUX_X86_64, Platform.LINUX_ARM64]
        for platform in platforms:
            var name = unit_for(platform, "web", part)
            assert_equal(name, "web-" + part + ".service")
            var parsed = UnitName.of("web", name, False)
            assert_equal(parsed.base, "web-" + part)


# Proves the spelling a test uses (`unit`) is the one of the platform the test is built for. Catches a `unit` that spells for a
# fixed platform, which the daemon would refuse on the other.
def test_the_unit_of_a_test_is_spelled_for_the_platform_it_is_built_for() raises:
    assert_equal(unit("web", "gone"), unit_for(Platform.current(), "web", "gone"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
