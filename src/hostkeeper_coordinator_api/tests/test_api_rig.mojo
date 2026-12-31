# =============================================================================
# test_api_rig.mojo -- the rig of testing.mojo: the clocks, the restart, the requests, the enrollment fake.
# =============================================================================
#
# Owned by the foundation (group G1). The rig is what every other test file of this package builds its `Api` with; these tests pin
# what they rely on.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_enrollment.identity import Admission
from hostkeeper_coordinator_enrollment.rpc import Method
from hostkeeper_coordinator_groups.testing import UNIX
from hostkeeper_enrollment.rows import RunningReport, ServiceReport
from hostkeeper_wire.names import HostId

from hostkeeper_coordinator_api.random import ApiRandom
from hostkeeper_coordinator_api.testing import ApiRig, BareRig, NO_KEYS, RigSetup
from hostkeeper_coordinator_api.types import Peer, Surface


# Proves: a rig starts with the coordinator's clock at 1000 seconds, `at` moves it, and the CI verifier's clock does not move.
# Catches: a rig whose sessions and limiter read a clock a test cannot drive.
def test_the_clock_starts_at_1000_and_moves_with_at() raises:
    var rig = ApiRig()
    assert_equal(rig.api.now(), UInt64(1000))
    rig.at(1500)
    assert_equal(rig.api.now(), UInt64(1500))
    assert_equal(rig.ci_clock.now_unix(), RigSetup().ci_now)


# Proves: a restart builds a new `Api` over what the fake holds, on the same clock.
# Catches: a restart that starts the clock again, which would make a restarted coordinator read time that went backwards.
def test_a_restart_keeps_the_clock_and_the_fake() raises:
    var rig = ApiRig()
    rig.at(2000)
    rig.restart()
    assert_equal(rig.api.now(), UInt64(2000))
    assert_equal(rig.api.config.version, "0.0.0-test")
    assert_equal(len(rig.api.sessions.rows), 0)
    assert_equal(rig.api.limiter.max_failures, 5)


# Proves: the setup's commit, legacy service and namespaces reach the coordinator, and its password cost is the cheap one.
# Catches: a rig that ignores its setup, so a frozen route runs under the default namespaces.
def test_the_setup_reaches_the_coordinator() raises:
    var setup = RigSetup()
    setup.commit = String("abc123")
    setup.legacy = Optional[String]("kbf")
    setup.role_prefix = String("urn:kbf:role:")
    setup.host_role_prefix = String("urn:kbf:host-role:")
    setup.services_text = String('[[service]]\nname = "kbf"\nroles = ["frontend"]\n')
    var rig = ApiRig(setup^)
    assert_equal(rig.api.coordinator.core.commit, "abc123")
    assert_equal(rig.api.coordinator.core.legacy.value(), "kbf")
    assert_equal(String(rig.api.coordinator.core.prefixes._role), "urn:kbf:role:")
    assert_true(rig.api.coordinator.core.services.has("kbf"))
    assert_equal(rig.api.passwords.settings.memory_kib, 8)
    assert_equal(String(NO_KEYS), '{"keys":[]}')


# Proves: `request` writes the bearer as `authorization: Bearer <token>`, sends a body as JSON, and leaves both out when there are none.
# Catches: a request whose bearer is lost, so every test of a credential passes as anonymous.
def test_a_request_carries_its_bearer_and_body() raises:
    var rig = ApiRig()
    var with_both = rig.request("POST", "/v1/operator", Surface(Surface.CONTROL), '{"a":1}', Optional[String]("tok"))
    assert_equal(with_both.header("authorization").value(), "Bearer tok")
    assert_equal(with_both.header("content-type").value(), "application/json")
    assert_equal(len(with_both.body), 7)
    var bare = rig.request("GET", "/v1/status", Surface(Surface.CONTROL), query="a=b", peer=Peer())
    assert_false(Bool(bare.header("authorization")))
    assert_false(Bool(bare.header("content-type")))
    assert_equal(bare.query, "a=b")


# Proves: the enrollment of the rig is the groups' fake, shared by its copies: a host enrolled through the rig is the `Api`'s.
# Catches: a rig that gives the `Api` a copy that does not share, so a host a test enrolls is never seen.
def test_the_enrollment_is_the_shared_fake() raises:
    var rig = ApiRig()
    rig.hosts.hosts.enroll("h1", "storage", "")
    assert_true(rig.api.enrolled.has_enrollment())
    assert_equal(rig.api.enrolled.enrolled_host("h1").value().node_id, "h1")


# Proves: `unix_now` reads the stores' wall clock (`UNIX + 1000` at the start), follows `at`, and `rig.unix.set` moves it back while
# `now` (the coordinator's seconds since it started) does not move back.
# Catches: sessions and the limiter reading the monotonic clock, which a test cannot step back as the Rust tests step their `UnixClock`.
def test_the_wall_clock_moves_both_ways_and_is_not_the_coordinators_clock() raises:
    var rig = ApiRig()
    assert_equal(rig.api.unix_now(), UNIX + 1000)
    rig.at(1500)
    assert_equal(rig.api.unix_now(), UNIX + 1500)
    rig.unix.set(UNIX + 700)
    assert_equal(rig.api.unix_now(), UNIX + 700)
    assert_equal(rig.api.now(), UInt64(1500))


# Proves: the random source of the rig counts its draws, gives different bytes at each draw, `failing_from(2)` fails the second draw and
# every later one and leaves the buffer as it was, `failing()` fails the first, copies share the count, and the operating system's
# source fills the buffer it is given.
# Catches: a source whose two draws are equal (a session id equal to its CSRF token), or a failing source a test cannot count.
def test_the_random_source_counts_differs_and_fails_when_told() raises:
    var counting = ApiRandom.counting()
    var copy = counting.copy()
    var first = List[UInt8](length=32, fill=0)
    var second = List[UInt8](length=32, fill=0)
    assert_true(counting.fill(first))
    assert_true(copy.fill(second))
    assert_true(first != second)
    assert_equal(counting.draws(), UInt64(2))
    var from_second = ApiRandom.failing_from(2)
    var kept = List[UInt8](length=4, fill=9)
    assert_true(from_second.fill(kept))
    assert_false(from_second.fill(kept))
    assert_false(from_second.fill(kept))
    assert_equal(from_second.draws(), UInt64(3))
    var failing = ApiRandom.failing()
    var untouched = List[UInt8](length=4, fill=7)
    assert_false(failing.fill(untouched))
    assert_equal(untouched[3], UInt8(7))
    var os = ApiRandom.os()
    var drawn = List[UInt8](length=32, fill=0)
    assert_true(os.fill(drawn))
    assert_equal(len(drawn), 32)


# Proves: the setup's random source is the `Api`'s, and survives a restart with its count.
# Catches: a rig that gives the login a source other than the one the test counts.
def test_the_setup_random_is_the_apis_and_survives_a_restart() raises:
    var setup = RigSetup()
    var mine = setup.random.copy()
    var rig = ApiRig(setup^)
    var buffer = List[UInt8](length=8, fill=0)
    assert_true(rig.api.random.fill(buffer))
    assert_equal(mine.draws(), UInt64(1))
    rig.restart()
    assert_true(rig.api.random.fill(buffer))
    assert_equal(mine.draws(), UInt64(2))


# Proves: the bare rig has no enrollment: nothing is enrolled, every heartbeat is admitted, no certificate is a host's, a call is the
# internal error, and the marks of a heartbeat are kept nowhere. It restarts like `ApiRig` and writes the same requests.
# Catches: a frozen-route rig whose enrollment is the fake's, so that `has_enrollment` is true where the Rust rig has none.
def test_the_bare_rig_has_no_enrollment() raises:
    var rig = BareRig()
    assert_false(rig.api.enrolled.has_enrollment())
    assert_equal(len(rig.api.enrolled.enrolled_hosts()), 0)
    assert_false(Bool(rig.api.enrolled.enrolled_host("h1")))
    var host = HostId.parse("h1")
    assert_equal(rig.api.enrolled.admission(host).kind, Admission.ADMITTED)
    assert_equal(rig.api.enrolled.admit(List[UInt8]()).kind, Admission.UNKNOWN)
    assert_false(rig.api.enrolled.is_duplicate(host))
    rig.api.enrolled.report_live(host, "m1")
    rig.api.enrolled.note_heartbeat(host)
    rig.api.enrolled.note_serving(host)
    rig.api.enrolled.note_running(host, RunningReport(String("a"), String("1"), List[ServiceReport]()))
    rig.api.enrolled.retire_host(host)
    rig.api.enrolled.retire("h1")
    rig.api.enrolled.forget_updating("h1", "kbf")
    var raised = False
    try:
        _ = rig.api.enrolled.call(Method(Method.ENROLL), List[UInt8](), Optional[List[UInt8]]())
    except:
        raised = True
    assert_true(raised)
    rig.at(1200)
    rig.restart()
    assert_equal(rig.api.now(), UInt64(1200))
    var request = rig.request("GET", "/v1/status", Surface(Surface.CONTROL), bearer=Optional[String]("t"))
    assert_equal(request.header("authorization").value(), "Bearer t")


# Proves: the fake enrollment of the rig answers the marks and the calls as the doc says: a host `deny_host` denied is `DENIED` and
# retiring, `retire` makes the denial final (`DENIED`, not retiring), another host is `ADMITTED`, `admit` knows no certificate, `call` is
# the internal error, and the marks are no-ops.
# Catches: a fake whose admission is always admitted, so no test can reach the denied-host path of the heartbeat route.
def test_the_fake_enrollment_reads_its_deny_rows() raises:
    var rig = ApiRig()
    rig.hosts.hosts.enroll("h1", "storage", "")
    var host = HostId.parse("h1")
    var other = HostId.parse("h2")
    assert_equal(rig.api.enrolled.admission(host).kind, Admission.ADMITTED)
    assert_true(rig.api.enrolled.deny_host("h1"))
    var denied = rig.api.enrolled.admission(host)
    assert_equal(denied.kind, Admission.DENIED)
    assert_true(denied.retiring)
    rig.api.enrolled.retire("h1")
    var final = rig.api.enrolled.admission(host)
    assert_equal(final.kind, Admission.DENIED)
    assert_false(final.retiring)
    assert_equal(rig.api.enrolled.admission(other).kind, Admission.ADMITTED)
    assert_equal(rig.api.enrolled.admit(List[UInt8]()).kind, Admission.UNKNOWN)
    assert_false(rig.api.enrolled.is_duplicate(host))
    rig.api.enrolled.report_live(host, "m1")
    rig.api.enrolled.note_heartbeat(host)
    rig.api.enrolled.note_serving(host)
    rig.api.enrolled.note_running(host, RunningReport(String("a"), String("1"), List[ServiceReport]()))
    rig.api.enrolled.retire_host(host)
    assert_equal(rig.api.enrolled.held("h1"), rig.hosts.hosts.held("h1"))
    var raised = False
    try:
        _ = rig.api.enrolled.call(Method(Method.ENROLL), List[UInt8](), Optional[List[UInt8]]())
    except:
        raised = True
    assert_true(raised)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
