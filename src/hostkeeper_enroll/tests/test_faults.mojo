# =============================================================================
# test_faults.mojo -- a failed fsync, or a crash, at each point of the store's
# writes: the key is never posted before it is durable, a generation that was
# not published leaves nothing behind, and one that was published is reported
# even when what follows fails.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/tests/enroll/faults.rs, all 7 tests, under
# the Rust names. The Rust gate is a closure that records its crossings in a list
# the coordinator's `on_enroll` also writes to; here the gate (`FaultGate`) keeps
# the crossings and the coordinator writes `Enroll` to it (`set_gate`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import read_file
from hostkeeper_enroll.testcerts import T0, WEEK

from hostkeeper_enroll.enroller_types import EnrollError, Outcome
from hostkeeper_enroll.fakes import HOST, World, exists, failure, identity_of, is_file
from hostkeeper_enroll.store_types import Fault, FaultGate
from hostkeeper_enroll.verify import Refusal
from hostkeeper_enroll.wire import HostId


# Proves a pending key whose directory fsync failed after its rename is fsynced again before it is posted, and only then
# posted. Catches a pending key whose directory fsync failed after its rename being posted on the next step as it is.
def test_a_pending_key_whose_directory_fsync_failed_is_fsynced_before_it_is_posted() raises:
    var world = World.new("key-dir-fsync")
    var gate = FaultGate.fail_at(Fault(Fault.PENDING_KEY_RENAMED), 1)
    world.coordinator.set_gate(Optional[FaultGate](gate.copy()))
    var enroller = world.open_with_faults(gate.copy())
    var refused = failure(enroller)
    assert_equal(String(refused), "cannot use the pki directory: PendingKeyRenamed failed")
    assert_equal(len(world.coordinator.enrolls()), 0)
    assert_true(is_file(world.pki() + "/pending/key"), "renamed into place")

    assert_true(enroller.run_once() == Outcome.pending())
    assert_true(gate.seen() == ["PendingKeyRenamed", "PendingKeyReused", "Enroll"])


# Proves a reused pending key that cannot be made durable is not posted, and is posted at the next step. Catches a reused
# pending key posted although making it durable failed.
def test_a_reused_pending_key_that_cannot_be_made_durable_is_not_posted() raises:
    var world = World.new("key-reuse-fsync")
    var first = world.open()
    assert_true(first.run_once() == Outcome.pending())
    _ = first^

    var enroller = world.open_with_faults(FaultGate.fail_at(Fault(Fault.PENDING_KEY_REUSED), 1))
    var refused = failure(enroller)
    assert_equal(String(refused), "cannot use the pki directory: PendingKeyReused failed")
    assert_equal(len(world.coordinator.enrolls()), 1, "not posted again")
    assert_true(enroller.run_once() == Outcome.pending())
    assert_equal(len(world.coordinator.enrolls()), 2)


# Proves a generation that failed before COMPLETE is removed, the pending key stays, and the next attempt writes
# generation 1. Catches a generation that failed before `COMPLETE` being left behind, so that failed attempts pile up, or
# taking the pending key with it.
def test_a_failure_before_completion_removes_the_partial_generation_and_keeps_the_key() raises:
    var world = World.new("partial-generation")
    var enroller = world.open_with_faults(FaultGate.fail_at(Fault(Fault.GENERATION_FILES), 2))
    assert_true(enroller.run_once() == Outcome.pending())
    world.coordinator.approve(String(HOST))
    for _ in range(2):
        var refused = failure(enroller)
        assert_equal(String(refused), "cannot use the pki directory: GenerationFiles failed")
        assert_true(world.names() == [".lock", "SCHEMA", "pending"])
        assert_true(is_file(world.pki() + "/pending/key"))
    var identity = identity_of(enroller.run_once())
    assert_equal(identity.generation, 1)
    assert_true(world.names() == [".lock", "SCHEMA", "current", "gen-1", "pending"])


# Proves a published generation is reported although the fsync that follows the switch of `current` failed, and the pending
# key left behind is removed by the next open. Catches a published generation hidden by a failure of that fsync.
def test_a_publication_whose_fsync_failed_still_reports_the_enrollment() raises:
    var world = World.new("current-fsync")
    var enroller = world.open_with_faults(FaultGate.fail_at(Fault(Fault.CURRENT_RENAMED), 1))
    assert_true(enroller.run_once() == Outcome.pending())
    world.coordinator.approve(String(HOST))
    var identity = identity_of(enroller.run_once())
    assert_equal(identity.generation, 1)
    assert_true(world.current_is("gen-1"))
    assert_true(is_file(world.pki() + "/pending/key"), "cleanup did not run")
    _ = enroller^
    _ = world.open()
    assert_false(exists(world.pki() + "/pending/key"), "the open finished it")


# Proves a failure to remove the pending key after publication is no error and the next open removes it. Catches such a
# failure being reported as a failed enrollment.
def test_a_cleanup_failure_after_publication_is_not_an_error() raises:
    var world = World.new("cleanup")
    var enroller = world.open_with_faults(FaultGate.fail_at(Fault(Fault.PUBLISHED), 1))
    assert_true(enroller.run_once() == Outcome.pending())
    world.coordinator.approve(String(HOST))
    var outcome = enroller.run_once()
    assert_equal(outcome.kind, Outcome.ENROLLED)
    assert_true(is_file(world.pki() + "/pending/key"))
    _ = enroller^
    _ = world.open()
    assert_false(exists(world.pki() + "/pending/key"))


# Proves a renewal whose publication fsync failed is reported renewed and the new generation is current. Catches a renewal
# reported as failed although the new generation is current.
def test_a_renewal_whose_publication_fsync_failed_reports_the_renewal() raises:
    var world = World.new("renew-fsync")
    _ = world.enrolled()
    var enroller = world.open_with_faults(FaultGate.fail_at(Fault(Fault.CURRENT_RENAMED), 1))
    world.set_now(T0 + WEEK // 2)
    var outcome = enroller.run_once()
    assert_equal(outcome.kind, Outcome.RENEWED)
    assert_equal(identity_of(outcome).generation, 2)
    assert_true(world.current_is("gen-2"))


# Proves a certificate approved and issued but expired before it could be installed is refused, then the same key is posted
# as `renewal_of` the host it named, and one approval installs a new one. Catches a host stuck on a certificate that expired
# before it could be installed.
def test_an_issued_certificate_that_expired_before_it_was_installed_returns_through_renewal_of() raises:
    var world = World.new("expired-before-install")
    var enroller = world.open_with_faults(FaultGate.fail_at(Fault(Fault.GENERATION_FILES), 1))
    assert_true(enroller.run_once() == Outcome.pending())
    var key = read_file(world.pki() + "/pending/key")
    world.coordinator.approve(String(HOST))
    _ = failure(enroller)

    world.set_now(T0 + WEEK + 1)
    var refused = failure(enroller)
    assert_equal(refused.kind, EnrollError.REFUSED)
    assert_equal(refused.refusal.value().kind, Refusal.NOT_VALID_NOW)
    assert_true(enroller.run_once() == Outcome.pending(), "posted again")
    var enrolls = world.coordinator.enrolls()
    assert_equal(len(enrolls), 2)
    assert_true(enrolls[1].renewal_of == HostId.new(String(HOST)))
    assert_true(enrolls[1].csr_der == enrolls[0].csr_der, "the same key")
    world.coordinator.approve(String(HOST))
    var identity = identity_of(enroller.run_once())
    assert_equal(identity.not_before, T0 + WEEK + 1)
    assert_true(read_file(world.pki() + "/gen-1/key") == key)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
