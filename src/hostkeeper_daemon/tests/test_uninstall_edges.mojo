# =============================================================================
# test_uninstall_edges.mojo -- the edges of the start of an uninstall: a packages directory that cannot be looked into, a
# tombstoned service whose lock another holds when the daemon starts.
# =============================================================================
#
# The port of the parts of crates/hostkeeper-daemon/src/uninstall.rs that tests/uninstall.rs does not run: `exists` (`Path::exists`,
# false for a path that cannot be looked at) and `resume_all` (the start's resume of every tombstone, of which tests/uninstall.rs'
# boot_resumes_a_tombstoned_uninstall_without_an_order ports the happy path in test_uninstall.mojo).
#
# Not in the Rust: the tests here are written for the Mojo port; the Rust's `resume_all` skips a tombstone whose name does not parse
# the same way (`let Ok(service) = ServiceName::parse(..) else { continue }`) and takes the lock the same way.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_placed.store import Tombstone
from hostkeeper_steps._sys import chmod, mkdir_p

from hostkeeper_daemon.locks import Holder
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_host import StdHost, TestDaemon
from hostkeeper_daemon.uninstall import begin, resume_all


def _begun(daemon: TestDaemon, service: String) raises -> Optional[Tombstone]:
    """What `begin` answers for `service`; a refusal is an error of the test."""
    try:
        return begin(daemon.ctx, name(service))
    except refused:
        raise Error("the uninstall of " + service + " was refused: " + String(refused))


# Proves a packages directory nobody may search is read as holding nothing of the service: the uninstall of a service with no state
# of its own begins with nothing to do (no tombstone), as for a service that is not there. Catches an uninstall that fails, or
# writes a tombstone, because a path could not be looked at (the Rust `Path::exists` is false then).
def test_a_packages_directory_that_cannot_be_searched_holds_nothing_of_the_service() raises:
    var farm = StdHost.new("uninstall-unsearched")
    var daemon = farm.daemon()
    mkdir_p(farm.packages_dir)
    chmod(farm.packages_dir, 0o000)
    var begun = _begun(daemon, "web")
    chmod(farm.packages_dir, 0o755)
    assert_false(Bool(begun), "nothing to uninstall")
    assert_false(Bool(farm.rig.placed_record().tombstone("web")), "no tombstone is written")
    _ = farm^


# Proves a start that finds a tombstone of a service whose lock another holds leaves that uninstall to its holder and says so: the
# reply of the service is `busy`, naming who holds it. (A tombstone under a name that is no service name cannot be put to the test:
# the record's save and its load both refuse such a name, in the Rust as here, so `resume_all` never sees one.) Catches a start that
# runs an uninstall beside another order of the same service.
def test_a_tombstone_of_a_locked_service_is_busy_and_one_of_no_service_is_passed_over() raises:
    var farm = StdHost.new("uninstall-resume-locked")
    var daemon = farm.daemon()
    var record = farm.rig.placed_record()
    record.put_tombstone("web", Tombstone())
    farm.rig.save_placed(record)
    var guard = daemon.ctx.locks.take_for(name("web"), Holder.clear_halt())
    var replies = resume_all(daemon.ctx)
    guard^.release()
    assert_equal(len(replies), 1)
    assert_equal(replies[0].service, name("web"))
    assert_equal(replies[0].reply, Reply.refused(Refusal.BUSY, "web is locked by a `clear_halt`"))
    assert_true(Bool(farm.rig.placed_record().tombstone("web")), "the held uninstall is not run")
    _ = farm^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
