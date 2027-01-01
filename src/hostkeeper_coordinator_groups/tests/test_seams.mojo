# =============================================================================
# test_seams.mojo -- the seams of the groups' coordinator and the rig's fakes of them.
# =============================================================================
#
# No Rust test: the seams are Mojo's way to say what the Rust crate does with fields and closures (`Coordinator::enrollment`,
# the `Dial` of the job server and of an origin). These tests prove what the later steps rely on: the enrollment fake answers
# what it was told and fails when it is broken, a coordinator without an enrollment lists no host, `with_job_server` makes the
# coordinator read the address it is given with the window it is given, and the coordinator starts reading no job server.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_groups.metrics_url import MetricsUrl
from hostkeeper_coordinator_groups.seams import EnrolledError, EnrolledHost, KeptBmc, NoEnrollment
from hostkeeper_coordinator_groups.testing import FakeEnrolled, GroupsRig, entries, operator


# Proves: a fake enrollment lists the hosts it was given, in order, finds one by its id and answers none for another; a
# coordinator with no enrollment lists none and finds none.
# Catches: a seam that answers hosts when nothing is enrolled.
def test_an_enrollment_lists_what_it_holds_and_none_without() raises:
    var held = FakeEnrolled()
    held.enroll("n1", "daemon", "lab")
    held.enroll("n2", "daemon", "")
    var all = held.enrolled_hosts()
    assert_equal(len(all), 2)
    assert_equal(all[0].node_id, "n1")
    assert_equal(all[0].host_group, "lab")
    assert_equal(all[1].role, "daemon")
    assert_equal(held.enrolled_host("n2").value().node_id, "n2")
    assert_false(Bool(held.enrolled_host("n3")))
    assert_true(all[0] == EnrolledHost("n1", "daemon", "lab"))
    assert_true(all[0] != all[1])
    assert_equal(String(all[0]), "n1 (daemon, lab)")
    var none = NoEnrollment()
    assert_equal(len(none.enrolled_hosts()), 0)
    assert_false(Bool(none.enrolled_host("n1")))
    var unplaced = Optional[String]()
    try:
        _ = none.set_membership("n1", "lab", Optional[String]())
    except e:
        unplaced = Optional[String](String(e))
    assert_equal(unplaced.value(), "there is no enrollment")
    none.forget_updating("n1", "svc")


# Proves: a host's kept BMC is part of its row: a host has none until one is kept, the fake keeps one only for an enrolled host,
# two rows differ by it, and a BMC reads as its address, its MAC and the second it was accepted.
# Catches: the console's discovery finding no BMC, or a row that compares equal with another BMC.
def test_an_enrolled_host_carries_the_bmc_kept_for_it() raises:
    var held = FakeEnrolled()
    held.enroll("n1", "daemon", "lab")
    assert_false(Bool(held.enrolled_host("n1").value().bmc))
    held.keep_bmc("n1", "127.0.0.9", "0c:c4:7a:00:00:02", 1_800_000_007)
    held.keep_bmc("nobody", "127.0.0.10", "0c:c4:7a:00:00:03", 1)
    assert_false(Bool(held.enrolled_host("nobody")))
    var kept = held.enrolled_host("n1").value().bmc.copy()
    assert_true(Bool(kept))
    assert_equal(kept.value().ip, "127.0.0.9")
    assert_equal(kept.value().mac, "0c:c4:7a:00:00:02")
    assert_equal(kept.value().at_unix, 1_800_000_007)
    assert_true(held.enrolled_host("n1").value() != EnrolledHost("n1", "daemon", "lab"))
    assert_true(kept.value() == KeptBmc("127.0.0.9", "0c:c4:7a:00:00:02", 1_800_000_007))
    assert_true(kept.value() != KeptBmc("127.0.0.9", "0c:c4:7a:00:00:02", 1_800_000_008))
    assert_equal(String(kept.value()), "127.0.0.9 0c:c4:7a:00:00:02 @1800000007")


# Proves: an enrollment store that is lost fails both reads with its reason.
# Catches: a lost store read as no host enrolled, which would clear every host's group.
def test_a_lost_enrollment_fails_both_reads() raises:
    var held = FakeEnrolled()
    held.enroll("n1", "daemon", "lab")
    held.break_reads()
    var listed = Optional[EnrolledError]()
    try:
        _ = held.enrolled_hosts()
    except e:
        listed = Optional[EnrolledError](e.copy())
    assert_equal(String(listed.value()), "the enrollment store is lost")
    var found = Optional[EnrolledError]()
    try:
        _ = held.enrolled_host("n1")
    except e:
        found = Optional[EnrolledError](e.copy())
    assert_equal(found.value().why, "the enrollment store is lost")


# Proves: a coordinator starts reading no job server, with the default window; `with_job_server` gives it the address and the
# window, and none takes the address away; the rig's operator is the caller the layout calls take.
# Catches: a coordinator that reads a job server nobody named.
def test_a_coordinator_reads_the_job_server_only_once_it_is_named() raises:
    var rig = GroupsRig()
    assert_false(Bool(rig.c.job_url))
    assert_equal(len(rig.c.placements.standing()), 0)
    var url = MetricsUrl.parse("http://192.0.2.5:9100/metrics")
    rig.c = rig.c^.with_job_server(Optional[MetricsUrl](url.copy()), 600)
    assert_true(rig.c.job_url.value() == url)
    rig.c = rig.c^.with_job_server(Optional[MetricsUrl](), 600)
    assert_false(Bool(rig.c.job_url))
    assert_equal(len(entries(rig, "layout_place")), 0)
    assert_equal(operator().name(), "operator")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
