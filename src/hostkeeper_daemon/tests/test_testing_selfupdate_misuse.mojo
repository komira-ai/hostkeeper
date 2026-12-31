# =============================================================================
# test_testing_selfupdate_misuse.mojo -- what the self-update rig (`SelfRig`) says when a test asks it for a release it never
# published.
# =============================================================================
#
# The port of nothing in the Rust: the rig's `entry_of` is the Mojo harness's own lookup of the entry a published release made (the
# Rust tests keep the entries in locals). A test that asked for the wrong version and got a stale entry would pass for the wrong
# reason, so the lookup refuses, and this test asserts the text it refuses with, for a service never published and for a version of
# a service that has others.
#
# Not ported: nothing.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon.testing_selfupdate import HK, NEW, OLD, SelfRig


def _entry_error(s: SelfRig, service: String, version: String) -> Optional[String]:
    """The text `s.entry_of(service, version)` fails with, none when it finds the entry."""
    try:
        _ = s.entry_of(service, version)
    except e:
        return Optional[String](String(e))
    return None


# Proves the entry of a release is found once it is published and refused, naming the service and the version, when it is not: the
# release of hostkeeper at one version is published, another version of it and another service are each "no release ... was
# published". Catches a lookup that answers the entry of another release, which a test of an order would then send.
def test_an_entry_of_a_release_nobody_published_is_refused_by_name() raises:
    var s = SelfRig.new("selfupdate-misuse")
    _ = s.release(String(NEW))
    assert_true(not _entry_error(s, String(HK), String(NEW)), "the published release")
    var other_version = _entry_error(s, String(HK), String(OLD))
    assert_true(Bool(other_version), "another version")
    assert_equal(other_version.value(), "no release of " + String(HK) + " " + String(OLD) + " was published")
    var other_service = _entry_error(s, "web", String(NEW))
    assert_true(Bool(other_service), "another service")
    assert_equal(other_service.value(), "no release of web " + String(NEW) + " was published")
    _ = s^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
