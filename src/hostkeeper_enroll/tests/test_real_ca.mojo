# =============================================================================
# test_real_ca.mojo -- the requests the enroller makes, against the coordinator's
# own side of enrollment: each held to the CA's profile (`check_request` of
# hostkeeper_enrollment), and a daemon enrolled and renewed by the real CA of
# hostkeeper_enrollment, approved as an operator approves.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/tests/enroll/coordinator.rs. The Rust file
# runs the coordinator's whole `Enrollment` (step H10, not yet in Mojo); here the
# coordinator is `FakeCoordinator` with `use_real_ca()`, whose certificates come
# from `Ca.issue_host`. Names of the two renamed tests say `the_cas_own`.
# Not ported: a_mac_that_presents_a_nonce_still_waits_for_an_operator_at_the_coordinators_own_enrollment
# (it needs the coordinator's `Enrollment`, step H10; the enroller's side of the
# nonce is proven in test_nonce).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_enrollment import check_request
from hostkeeper_enroll.testcerts import T0, WEEK

from hostkeeper_enroll.enroller_types import Outcome
from hostkeeper_enroll.fakes import HOST, World, exists, identity_of
from hostkeeper_enroll.store import PkiDir
from hostkeeper_steps._sys import read_file


# Proves the requests of the first Enroll and of a Renew are both accepted by the CA's profile, with the one subject
# `host:pending`, and are the same bytes (one key, deterministic signatures). Catches the daemon's requests carrying a
# subject the CA refuses (an empty one is `bad_csr`).
def test_the_requests_of_enroll_and_renew_meet_the_ca_profile_as_host_pending() raises:
    var world = World.new("csr-profile")
    var enroller = world.enrolled()
    world.set_now(T0 + WEEK // 2)
    assert_equal(enroller.run_once().kind, Outcome.RENEWED)
    var enrolls = world.coordinator.enrolls()
    var renews = world.coordinator.renews()
    assert_equal(len(enrolls), 1)
    assert_equal(len(renews), 1)
    assert_equal(check_request(Span(enrolls[0].csr_der)).subject_id().as_str(), "pending")
    assert_equal(check_request(Span(renews[0].csr_der)).subject_id().as_str(), "pending")
    assert_true(enrolls[0].csr_der == renews[0].csr_der)


# Proves a daemon enrolls and renews with the certificates the CA itself signs: pending, still pending, approved, enrolled
# at generation 1 (the certificate the CA signs is as it issues it, so no early renewal), idle, and renewed at the middle of
# its validity at generation 2 with another certificate. Catches a daemon that enrolls with a fake the CA would not write.
def test_a_daemon_enrolls_and_renews_with_the_cas_own_certificates() raises:
    var world = World.new("own-ca")
    world.use_real_ca()
    var enroller = world.open()
    assert_true(enroller.run_once() == Outcome.pending())
    assert_true(enroller.run_once() == Outcome.pending())
    var rows = world.coordinator.rows()
    assert_equal(len(rows), 1)
    var enrolls = world.coordinator.enrolls()
    assert_equal(enrolls[0].image, "image-1")
    assert_equal(enrolls[0].claims.machine_id.value(), "0123456789abcdef0123456789abcdef")

    world.coordinator.approve(String(HOST))
    var first = identity_of(enroller.run_once())
    assert_equal(first.generation, 1)
    var first_cert = read_file(first.cert)
    assert_true(enroller.run_once() == Outcome.idle())
    assert_equal(len(world.coordinator.renews()), 0)

    world.set_now(first.not_before + (first.not_after - first.not_before) // 2)
    var outcome = enroller.run_once()
    assert_equal(outcome.kind, Outcome.RENEWED)
    var second = identity_of(outcome)
    assert_equal(second.generation, 2)
    assert_true(read_file(second.cert) != first_cert)
    assert_equal(second.not_after - second.not_before, first.not_after - first.not_before)


# Proves a renewal asked on the host is renewed by the CA's own certificates before the middle of the validity and with the
# same key: one second after the first certificate, with an ask in the pki directory, the next step's Renew is answered with
# generation 2 for the key of generation 1, and the ask is gone. Catches a renewal asked on the host that the coordinator
# would refuse before the middle, or that brings a new key.
def test_a_renewal_asked_on_the_host_is_renewed_by_the_cas_own_certificates_before_its_middle() raises:
    var world = World.new("own-ca-ask")
    world.use_real_ca()
    var enroller = world.open()
    assert_true(enroller.run_once() == Outcome.pending())
    world.coordinator.approve(String(HOST))
    var first = identity_of(enroller.run_once())
    var first_cert = read_file(first.cert)
    world.set_now(first.not_before + 1)
    assert_true(enroller.run_once() == Outcome.idle())
    var asked = PkiDir.new(world.pki()).ask_renewal()
    assert_equal(asked.value(), 1)
    var outcome = enroller.run_once()
    assert_equal(outcome.kind, Outcome.RENEWED)
    var second = identity_of(outcome)
    assert_equal(second.generation, 2)
    assert_true(read_file(second.cert) != first_cert)
    assert_equal(second.not_before, first.not_before + 1)
    assert_true(read_file(second.key) == read_file(first.key))
    assert_false(exists(world.pki() + "/RENEW"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
