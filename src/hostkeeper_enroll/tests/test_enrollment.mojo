# =============================================================================
# test_enrollment.mojo -- what the enroller says of the host's enrollment
# (`Enroller.enrollment`), the view the daemon's status holds: read from the pki
# directory as a step reads it.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/tests/enroll/enrollment.rs, all 4 tests,
# under the Rust names. The Rust `{pending:?}` of a path is the path in double
# quotes, which a scratch path needs no escape for.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import rename, symlink, unlink
from hostkeeper_enroll.testcerts import T0, WEEK

from hostkeeper_enroll.enroller_types import Enrollment
from hostkeeper_enroll.fakes import HOST, World, write_private, write_text
from hostkeeper_enroll.fakes_coordinator import csr_spki
from hostkeeper_enroll.wire import HostId, RequestId


# Proves a pki directory with nothing in it is unenrolled, and once the first step posted the host is pending with the
# request id of the key it posted, which is the `key_sha256` the coordinator shows. Catches a host reported pending before
# it has a key, or a key hash that is not the one the coordinator lists.
def test_a_new_host_is_unenrolled_then_pending_with_the_key_it_posted() raises:
    var world = World.new("view-pending")
    var enroller = world.open()
    assert_true(enroller.enrollment() == Enrollment.unenrolled())
    _ = enroller.run_once()
    var posted = RequestId.of_spki(Span(csr_spki(Span(world.coordinator.enrolls()[0].csr_der))))
    assert_true(enroller.enrollment() == Enrollment.pending(posted))
    assert_equal(posted.as_str().byte_length(), 64)


# Proves an approved host is enrolled as its host id until the end of the seven days it was issued for, and past that end
# still enrolled with that end, and the view reads no clock. Catches a host whose certificate is not reported, or reported
# with another validity than the one stored, or one that expired reported as no longer enrolled.
def test_an_enrolled_host_reports_its_host_id_and_not_after_even_once_expired() raises:
    var world = World.new("view-enrolled")
    var enroller = world.enrolled()
    var enrolled = Enrollment.enrolled(HostId.new(String(HOST)).value(), T0 + WEEK)
    var sites = world.sites()
    assert_true(enroller.enrollment() == enrolled)
    world.set_now(T0 + 2 * WEEK)
    assert_true(enroller.enrollment() == enrolled)
    assert_true(world.sites() == sites, "the view reads no clock")


# Proves a current generation whose certificate does not parse, and a pending key that is not a key, are unreadable, with
# the reason a step gives. Catches a corrupt certificate or pending key reported as a state it is not.
def test_a_corrupt_generation_or_pending_key_is_unreadable_with_the_steps_reason() raises:
    var world = World.new("view-corrupt-cert")
    var enroller = world.enrolled()
    write_text(world.pki() + "/gen-1/cert.pem", "not a certificate")
    assert_true(
        enroller.enrollment()
        == Enrollment.unreadable("the pki directory's generation 1 is not a certificate and key of this host")
    )
    _ = enroller^

    var other = World.new("view-corrupt-key")
    var pending = other.open()
    _ = pending.run_once()
    var key = other.pki() + "/pending/key"
    unlink(key)
    write_private(key, "not a key".as_bytes())
    var view = pending.enrollment()
    assert_equal(view.kind, Enrollment.UNREADABLE)
    assert_true(view.reason.startswith("the host key: "), view.reason)


# Proves a pending directory that is a link, not the daemon's own directory, is unreadable, naming it. Catches a pki
# directory that cannot be read reported as unenrolled.
def test_a_pending_directory_that_is_a_link_is_unreadable() raises:
    var world = World.new("view-not-private")
    var enroller = world.open()
    _ = enroller.run_once()
    var pending = world.pki() + "/pending"
    var moved = world.pki() + "/pending.moved"
    rename(pending, moved)
    symlink(moved, pending)
    assert_true(
        enroller.enrollment()
        == Enrollment.unreadable(
            '"'
            + pending
            + '" is not the daemon\'s own: a directory or key must be owned by it, not a link, and closed to group'
            " and others"
        )
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
