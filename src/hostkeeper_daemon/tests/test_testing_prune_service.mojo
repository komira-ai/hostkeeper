# =============================================================================
# test_testing_prune_service.mojo -- the service a `RecordingPrune` records for a call: the last component of the package directory
# it is given, whatever slashes end the path and whether or not it has a directory above it.
# =============================================================================
#
# The port of nothing in the Rust tests: `RecordingPrune` is the Rust `RecordingPrune` of crates/hostkeeper-daemon/src/testing.rs,
# whose recorded service is `layout.dir().file_name()`; `Path::file_name` skips trailing slashes, which the Mojo double does by
# hand (`_service_of`). The daemon's tests give it clean directories, so these tests give it the other spellings of one.
#
# Not ported: nothing.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_steps._sys import IoError, mkdir_p
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.prune import Protected

from hostkeeper_daemon.locks import Holder, ServiceLocks
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_prune import RecordingPrune
from hostkeeper_daemon_health.testing_scratch import Scratch


def _prune_of(pruner: RecordingPrune, dir: String) raises:
    """One call of `pruner` over the package directory `dir`, under the lock of a service of its own; a directory that cannot be
    listed is the call's own error, which is no concern of the test."""
    var locks = ServiceLocks()
    var guard = locks.take_for(name("held"), Holder.uninstall())
    try:
        _ = pruner.prune(Layout.package(dir), Protected(), guard)
    except:
        pass
    guard^.release()


# Proves the service a call is recorded under is the last component of the package directory: a directory with one or several
# trailing slashes is recorded as the directory without them, and a directory named with no slash at all is recorded as itself.
# Catches a call recorded under an empty name when the path ends in a slash, so a test of the daemon's prune cannot tell which
# service was pruned.
def test_a_call_is_recorded_under_the_last_component_of_its_directory() raises:
    var scratch = Scratch.new("testing_prune_service")
    mkdir_p(scratch.join("packages/web"))
    mkdir_p(scratch.join("packages/api"))
    var pruner = RecordingPrune.new()
    _prune_of(pruner, scratch.join("packages/web"))
    _prune_of(pruner, scratch.join("packages/api") + "/")
    _prune_of(pruner, scratch.join("packages/api") + "///")
    _prune_of(pruner, "bare")
    var want: List[String] = ["web", "api", "api", "bare"]
    assert_equal(pruner.calls(), want)
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
