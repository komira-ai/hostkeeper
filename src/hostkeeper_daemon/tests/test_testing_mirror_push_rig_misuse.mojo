# =============================================================================
# test_testing_mirror_push_rig_misuse.mojo -- what the harness of the repository-push tests says when a test misuses it: a keyring
# that does not parse, and a push over ports of a host that has no repository directory.
# =============================================================================
#
# The port of nothing in the Rust: `key_of` and `sink_over` are the Mojo harness's own checks of the helpers `keyring` and `Rig` of
# crates/hostkeeper-daemon/src/repository_push_tests.rs (which `unwrap` where these raise). Each test misuses the helper and asserts
# the text it fails with.
#
# Not ported: nothing.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_install.repository_config import Repositories
from hostkeeper_install.version_fs import Owner
from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon.repository_ports import RepositoryPorts
from hostkeeper_daemon.testing_mirror_push_rig import key_of, keyring, sink_over
from hostkeeper_daemon_health.testing_scratch import Scratch


# Proves a keyring that holds no key is an error of the test that starts "a keyring: ", and a good one gives its key back with a
# fingerprint. Catches a helper that hands a test a key it never parsed.
def test_a_keyring_that_does_not_parse_is_an_error_of_the_test() raises:
    var failed = Optional[String]()
    try:
        _ = key_of(List[UInt8]())
    except e:
        failed = Optional[String](String(e))
    assert_true(Bool(failed), "an empty keyring")
    assert_true(failed.value().startswith("a keyring: "), failed.value())
    var good = keyring(3)
    assert_true(good.fingerprint.byte_length() > 0, "a fingerprint")
    assert_true(key_of(good.bytes.copy()).fingerprint == good.fingerprint, "the same key")


# Proves a push over the ports of a host with no repository directory is an error of the test, "a managed host has a sink", where
# the host's own constructor answers none. Catches a rig that carries on with no sink.
def test_a_push_over_unmanaged_ports_is_an_error_of_the_test() raises:
    var scratch = Scratch.new("push_rig_unmanaged")
    var ports = RepositoryPorts(scratch.join("packages"), scratch.path.copy(), Repositories(), Owner.root())
    var failed = Optional[String]()
    try:
        _ = sink_over(ports, Notes())
    except e:
        failed = Optional[String](String(e))
    assert_true(Bool(failed), "no sink")
    assert_equal(failed.value(), "a managed host has a sink")
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
