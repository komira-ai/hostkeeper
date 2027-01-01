# =============================================================================
# test_converge_repair.mojo -- the convergence of a service one of whose hosts is cordoned for repair.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/converge_repair_tests.rs (docs/design/host-health-alerts.md, section 6): the
# gate tells a host a repair run cordons no version until an operator puts it back, so the convergence leaves it out of every
# count, as it does a pair an operator holds, and names it (`in_repair`).
#
# Every Rust test of the file is ported but `the_hosts_in_repair_are_in_the_json_and_in_the_message`, which asserts the JSON
# of the answer and the gRPC message `Releases.Converge` answers (`grpc::report::convergence`), the answer's step's (H11).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Heartbeat, Outcome

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.marks import Marks
from hostkeeper_decide.services import ServiceDef
from hostkeeper_decide.testing import HostSpec, LEGACY, beat, desired, fleet, id, last, secs, updating

from hostkeeper_coordinator_fleet.converge_types import RoleCounts, State
from hostkeeper_coordinator_fleet.testing import converge, converge_native

comptime NOW = 1_000
"""The time every test reads the farm at."""


def _cordoning(hosts: List[String]) -> Marks:
    """The marks of a fleet in which a repair run cordons each host of `hosts`, as `marks_of` makes them: cordoned, and so
    in maintenance too."""
    var marks = Marks()
    for i in range(len(hosts)):
        _ = marks.in_maintenance.add(hosts[i])
        _ = marks.cordoned_for_repair.add(hosts[i])
    return marks^


def _with_d3_cordoned(var third: Heartbeat, heard: Int) raises -> Fleet:
    """The daemons d1 and d2 heard now running 2.0, and d3 heard at `heard` saying `third`, with d3 cordoned for repair."""
    var hosts = List[HostSpec]()
    hosts.append(HostSpec("d1", "daemon", beat("2.0")))
    hosts.append(HostSpec("d2", "daemon", beat("2.0")))
    var f = fleet(NOW, hosts^)
    f.record_named_in(String(LEGACY), id("d3"), "daemon", third^, heard)
    f.set_marks(_cordoning(["d3"]))
    return f^


def _daemons(at_desired: Int, updating: Int) -> RoleCounts:
    """The counts of the daemons: `at_desired` at the version and `updating` updating, none failed or down."""
    return RoleCounts("daemon", at_desired, updating, 0, 0)


def _joined(ids: List[String]) -> String:
    var out = String()
    for i in range(len(ids)):
        if i > 0:
            out += ","
        out += ids[i]
    return out^


def _want() raises -> Optional[Desired]:
    return Optional[Desired](desired("2.0", 0, 0))


# Proves: a host cordoned for repair is in no count of the convergence, wherever it stands: live and behind, silent, failed
# its update to the desired version, or updating; with every other host on the desired version the service is converged, the
# counts are those of the other hosts, and the convergence names the cordoned host in `in_repair`.
# Catches: a host waiting for a hands-on repair keeping every release of the service from converging (in progress as behind,
# updating or down, or blocked as failed), and a converged answer that does not say a host has not got the version.
def test_a_host_cordoned_for_repair_is_in_no_count() raises:
    """A host cordoned for repair is in no count."""
    var cases: List[String] = ["behind", "silent", "failed", "updating"]
    for i in range(len(cases)):
        var third = beat("1.0")
        var heard = NOW
        if cases[i] == "silent":
            heard = NOW - 100
        elif cases[i] == "failed":
            third = last(beat("1.0"), "2.0", Outcome.FAILED)
        elif cases[i] == "updating":
            third = updating(beat("1.0"), "2.0")
        var c = converge(_want(), _with_d3_cordoned(third^, heard), NOW)
        assert_true(c.state == State.CONVERGED, cases[i])
        assert_equal(len(c.roles), 1, cases[i])
        assert_equal(c.roles[0], _daemons(2, 0), cases[i])
        assert_equal(_joined(c.in_repair), "d3", cases[i])


# Proves: a host put back (its repair cordon ended) is counted again at once: behind, it keeps the service in progress,
# updating it is counted updating, and once on the desired version the service is converged again with it counted; it is
# named in repair no longer.
# Catches: a put-back host left out of the counts, so the service reads converged while it is still behind.
def test_a_host_put_back_is_counted_again_until_it_reaches_the_version() raises:
    """A host put back is counted again until it reaches the version."""
    var f = _with_d3_cordoned(beat("1.0"), NOW)
    assert_true(converge(_want(), f, NOW).state == State.CONVERGED)

    f.set_marks(Marks())
    var behind = converge(_want(), f, NOW)
    assert_true(behind.state == State.IN_PROGRESS)
    assert_equal(len(behind.in_repair), 0)

    f.record_named_in(String(LEGACY), id("d3"), "daemon", updating(beat("1.0"), "2.0"), NOW)
    var moving = converge(_want(), f, NOW)
    assert_true(moving.state == State.IN_PROGRESS)
    assert_equal(moving.roles[0], _daemons(2, 1))

    f.record_named_in(String(LEGACY), id("d3"), "daemon", beat("2.0"), NOW)
    var done = converge(_want(), f, NOW)
    assert_true(done.state == State.CONVERGED)
    assert_equal(done.roles[0], _daemons(3, 0))


# Proves: a service every host of which is cordoned for repair has no counted host and is not converged, even with each of them
# on the desired version: in progress, no role counted, every host named in repair.
# Catches: a service read converged with not one host counted, because every one is out for repair.
def test_a_service_every_host_of_which_is_cordoned_is_never_converged() raises:
    """A service every host of which is cordoned is never converged."""
    var hosts = List[HostSpec]()
    hosts.append(HostSpec("d1", "daemon", beat("2.0")))
    hosts.append(HostSpec("d2", "daemon", beat("2.0")))
    var f = fleet(NOW, hosts^)
    f.set_marks(_cordoning(["d1", "d2"]))
    var c = converge(_want(), f, NOW)
    assert_true(c.state == State.IN_PROGRESS)
    assert_equal(len(c.roles), 0)
    assert_equal(_joined(c.in_repair), "d1,d2")


# Proves: the convergence names in repair only the hosts the service is assigned to, and none before a desired version is set:
# a cordoned host of a role the definition does not name is in no count and not named, and the service converges on its builder.
# Catches: a host of another service, or of no role of this one, named in its convergence.
def test_only_hosts_assigned_the_service_are_named_in_repair() raises:
    """Only hosts assigned the service are named in repair."""
    var def_ = ServiceDef("pool", ["builder"])
    var f = Fleet(0, QUIET_START)
    f.record_named_in("pool", id("b1"), "builder", beat("2.0"), 990)
    f.record_named_in("pool", id("x1"), "stranger", beat("1.0"), 990)
    f.set_marks(_cordoning(["x1"]))
    var c = converge_native(def_, _want(), f, NOW)
    assert_true(c.state == State.CONVERGED)
    assert_equal(len(c.in_repair), 0)

    f.set_marks(_cordoning(["b1"]))
    var unset = converge_native(def_, Optional[Desired](), f, NOW)
    assert_true(unset.state == State.IN_PROGRESS)
    assert_equal(len(unset.in_repair), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
