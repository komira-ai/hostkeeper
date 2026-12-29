# =============================================================================
# test_converge.mojo -- whether the farm has reached the desired version.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/converge_tests.rs: the state, the counts per role and the order of the roles
# `converge_service` and `role_counts` answer, over the hosts of `native` as the Rust `testutil::converge` wrappers are.
#
# Every Rust test of the file is ported but `status_lists_roles_in_the_legacy_order`, which asks a coordinator's `status` after
# its heartbeats (it needs the `Core` of a later unit; the order of the roles it asserts is the one
# `kbf_roles_in_convergence_keep_the_legacy_order` asserts of the convergence).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Heartbeat, Outcome

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.testing import HostSpec, LEGACY, beat, desired, fleet, id, last, role, secs, unhealthy, updating

from hostkeeper_coordinator_fleet.converge import converge_service, role_counts
from hostkeeper_coordinator_fleet.converge_types import Convergence, RoleCounts, State
from hostkeeper_coordinator_fleet.testing import converge, converge_native, role_counts_native

comptime NOW = 1_000
"""The time every test reads the farm at."""


def _spec(name: String, role_name: String, var b: Heartbeat) -> HostSpec:
    return HostSpec(name, role_name, b^)


def _read(storage: Int, frontend: Int, var hosts: List[HostSpec]) raises -> Convergence:
    """The convergence of the recorded legacy service wanting 2.0 with those minimums, over `hosts` heard at `NOW`."""
    return converge(Optional[Desired](desired("2.0", storage, frontend)), fleet(NOW, hosts^), NOW)


def _unset(var hosts: List[HostSpec]) raises -> Convergence:
    """The convergence of the legacy service with no desired state."""
    return converge(Optional[Desired](), fleet(NOW, hosts^), NOW)


def _counted(c: Convergence, name: String) raises -> RoleCounts:
    for i in range(len(c.roles)):
        if c.roles[i].role == name:
            return c.roles[i].copy()
    raise Error("no role " + name)


def _names(roles: List[RoleCounts]) -> String:
    var out = String()
    for i in range(len(roles)):
        if i > 0:
            out += ","
        out += roles[i].role
    return out^


# Proves: a farm where every live host runs the desired version, healthy and idle, has converged, and the counts per role
# are the hosts' own.
# Catches: a farm at the desired version not reading converged; counts per role that are not the hosts' own.
def test_a_farm_all_at_the_desired_version_has_converged() raises:
    """A farm all at the desired version has converged."""
    var hosts = List[HostSpec]()
    hosts.append(_spec("fe1", "frontend", beat("2.0")))
    hosts.append(_spec("st1", "storage", beat("2.0")))
    hosts.append(_spec("st2", "storage", beat("2.0")))
    hosts.append(_spec("d1", "daemon", beat("2.0")))
    var c = _read(1, 1, hosts^)
    assert_true(c.state == State.CONVERGED)
    assert_equal(c.desired.value().as_str(), "2.0")
    assert_false(c.quiet)
    assert_equal(_names(c.roles), "frontend,storage,daemon")
    assert_equal(_counted(c, "storage"), RoleCounts("storage", 2, 0, 0, 0))


# Proves: a host still behind, and one mid-update, keep the farm in progress and are counted where they stand; a host that
# says it is updating while already on the version is not converged either.
# Catches: a host behind, or one mid-update, being passed over.
def test_a_host_behind_or_updating_keeps_the_farm_in_progress() raises:
    """A host behind or updating keeps the farm in progress."""
    var behind = List[HostSpec]()
    behind.append(_spec("d1", "daemon", beat("2.0")))
    behind.append(_spec("d2", "daemon", beat("1.0")))
    var c = _read(0, 0, behind^)
    assert_true(c.state == State.IN_PROGRESS)
    assert_equal(_counted(c, "daemon").at_desired, 1)
    var mid = List[HostSpec]()
    mid.append(_spec("d1", "daemon", beat("2.0")))
    mid.append(_spec("d2", "daemon", updating(beat("1.0"), "2.0")))
    var m = _read(0, 0, mid^)
    assert_true(m.state == State.IN_PROGRESS)
    assert_equal(_counted(m, "daemon").updating, 1)
    var odd = List[HostSpec]()
    odd.append(_spec("d1", "daemon", updating(beat("2.0"), "2.0")))
    assert_true(_read(0, 0, odd^).state == State.IN_PROGRESS)


# Proves: a failed update to the desired version blocks, and wins over a roll still moving elsewhere; a failed update to
# another version, one a host has since come to run, one that succeeded and one a host is trying again do not.
# Catches: a failed update to the desired version not blocking, and a failed update to another version blocking.
def test_a_failed_update_to_the_desired_version_blocks_and_to_an_older_one_does_not() raises:
    """A failed update to the desired version blocks; to an older one it does not."""
    var blocked_hosts = List[HostSpec]()
    blocked_hosts.append(_spec("d1", "daemon", last(beat("1.0"), "2.0", Outcome.FAILED)))
    blocked_hosts.append(_spec("d2", "daemon", updating(beat("1.0"), "2.0")))
    var blocked = _read(0, 0, blocked_hosts^)
    assert_true(blocked.state == State.BLOCKED)
    var d = _counted(blocked, "daemon")
    assert_equal(d.failed, 1)
    assert_equal(d.updating, 1)
    assert_equal(d.at_desired, 0)

    var older_hosts = List[HostSpec]()
    older_hosts.append(_spec("d1", "daemon", last(beat("1.0"), "1.5", Outcome.FAILED)))
    older_hosts.append(_spec("d2", "daemon", beat("2.0")))
    older_hosts.append(_spec("d3", "daemon", last(beat("1.0"), "1.5", Outcome.SUCCEEDED)))
    var older = _read(0, 0, older_hosts^)
    assert_true(older.state == State.IN_PROGRESS)
    assert_equal(_counted(older, "daemon").failed, 0)

    # A failure to the desired version of a host that has since come to run it, or that succeeded, is no failure.
    var healed_hosts = List[HostSpec]()
    healed_hosts.append(_spec("d1", "daemon", last(beat("2.0"), "2.0", Outcome.FAILED)))
    healed_hosts.append(_spec("d2", "daemon", last(beat("2.0"), "2.0", Outcome.SUCCEEDED)))
    var healed = _read(0, 0, healed_hosts^)
    assert_true(healed.state == State.CONVERGED)
    assert_equal(_counted(healed, "daemon").failed, 0)

    # A failed host that is trying again is updating, not failed.
    var retry_hosts = List[HostSpec]()
    retry_hosts.append(_spec("d1", "daemon", updating(last(beat("1.0"), "2.0", Outcome.FAILED), "2.0")))
    var retry = _read(0, 0, retry_hosts^)
    assert_true(retry.state == State.IN_PROGRESS)
    assert_equal(_counted(retry, "daemon").failed, 0)


# Proves: a host that last said it ran the desired version but has not heartbeated for the down limit is `down` and nowhere
# else, a silent failed host does not block, and a farm with only silent hosts is not converged.
# Catches: a silent host counted as at the desired version or as live.
def test_a_silent_host_is_down_and_nothing_else() raises:
    """A silent host is down and nothing else."""
    var hosts = List[HostSpec]()
    hosts.append(_spec("d1", "daemon", beat("2.0")))
    hosts.append(_spec("d2", "daemon", beat("2.0")))
    var f = fleet(NOW, hosts^)
    f.record_named_in(String(LEGACY), id("d3"), "daemon", last(beat("1.0"), "2.0", Outcome.FAILED), NOW - 100)
    f.record_named_in(String(LEGACY), id("d4"), "daemon", beat("2.0"), NOW - 100)
    var d = Optional[Desired](desired("2.0", 0, 0))
    var c = converge(d, f, NOW)
    assert_equal(_counted(c, "daemon"), RoleCounts("daemon", 2, 0, 0, 2))
    assert_true(c.state == State.CONVERGED)
    assert_true(_unset(List[HostSpec]()).state == State.IN_PROGRESS)
    var only = List[HostSpec]()
    only.append(_spec("d1", "daemon", beat("2.0")))
    var silent_only = converge(d, fleet(0, only^), NOW)
    assert_true(silent_only.state == State.IN_PROGRESS)


# Proves: a coordinator that has just restarted does not report converged from what little it has heard: inside the quiet
# start, or with no host, the farm is in progress; with one host at the version it converges, whatever minimum the desired
# state names (it is kept, and nothing reads it), and an unhealthy host at the version does not keep it from converging.
# Catches: a vacuous convergence after a restart.
def test_a_restarted_coordinator_does_not_report_a_vacuous_convergence() raises:
    """A restarted coordinator does not report a vacuous convergence."""
    var hosts = List[HostSpec]()
    hosts.append(_spec("st1", "storage", beat("2.0")))
    var quiet = converge(Optional[Desired](desired("2.0", 1, 0)), fleet(10, hosts.copy()), 20)
    assert_true(quiet.quiet)
    assert_true(quiet.state == State.IN_PROGRESS)
    assert_true(_read(0, 0, List[HostSpec]()).state == State.IN_PROGRESS)
    var storage: List[Int] = [0, 1, 2, 1, 9]
    var frontend: List[Int] = [0, 0, 0, 1, 9]
    for i in range(len(storage)):
        var one = _read(storage[i], frontend[i], hosts.copy())
        assert_true(one.state == State.CONVERGED)
    var sick = List[HostSpec]()
    sick.append(_spec("st1", "storage", unhealthy(beat("2.0"))))
    assert_true(_read(1, 0, sick^).state == State.CONVERGED)


comptime AGENT: StaticString = """[[service]]
name = "agent"
roles = ["daemon"]
"""


def _fleet_of(service: String, hosts: List[HostSpec]) raises -> Fleet:
    """A fleet whose hosts all heartbeated `service` at second 990: `kbf` hosts are not in it."""
    var one = List[HostSpec]()
    one.append(_spec("kbf1", "storage", beat("9.0")))
    var f = fleet(990, one^)
    for i in range(len(hosts)):
        f.record_named_in(service, id(hosts[i].name), hosts[i].role, hosts[i].beat.copy(), 990)
    return f^


# Proves: a service's convergence reads its own hosts and its own desired state, never kbf's: a kbf host at another version
# does not count, the role counts are the service's, one daemon at the version is the whole service (no minimum is read), a
# host behind keeps it in progress, and a failed update to the service's desired version blocks it.
# Catches: the hosts of another service counted in, or a minimum of hosts up read again.
def test_a_service_converges_on_its_own_hosts() raises:
    """A service converges on its own hosts."""
    var def_ = Services.parse(String(AGENT)).get("agent").value().copy()
    var d = Optional[Desired](desired("3.0", 0, 0))
    var two = List[HostSpec]()
    two.append(_spec("d1", "daemon", beat("3.0")))
    two.append(_spec("d2", "daemon", beat("3.0")))
    var behind = List[HostSpec]()
    behind.append(_spec("d1", "daemon", beat("3.0")))
    behind.append(_spec("d2", "daemon", beat("2.0")))
    assert_true(converge_native(def_, d, _fleet_of("agent", behind), NOW).state == State.IN_PROGRESS)
    var one = List[HostSpec]()
    one.append(_spec("d1", "daemon", beat("3.0")))
    var alone = converge_native(def_, d, _fleet_of("agent", one), NOW)
    assert_true(alone.state == State.CONVERGED)
    assert_equal(alone.desired.value().as_str(), "3.0")
    assert_equal(_counted(alone, "daemon").at_desired, 1)
    assert_equal(len(alone.roles), 1)
    assert_true(converge_native(def_, d, _fleet_of("agent", two), NOW).state == State.CONVERGED)
    var stuck = List[HostSpec]()
    stuck.append(_spec("d1", "daemon", beat("3.0")))
    stuck.append(_spec("d2", "daemon", last(beat("2.0"), "3.0", Outcome.FAILED)))
    assert_true(converge_native(def_, d, _fleet_of("agent", stuck), NOW).state == State.BLOCKED)
    var none = converge_native(def_, Optional[Desired](), _fleet_of("agent", two), NOW)
    assert_false(Bool(none.desired))
    assert_true(none.state == State.IN_PROGRESS)
    assert_equal(len(role_counts_native(def_, Optional[Desired](), _fleet_of("agent", two), NOW)), 0)


# Proves: a service with one live host at the version, unhealthy, reads converged whatever minimum the desired state names for
# `storage` and `frontend`, and a second host behind keeps it in progress.
# Catches: a minimum of hosts up read again.
def test_convergence_reads_no_minimum() raises:
    """Convergence reads no minimum."""
    var def_ = ServiceDef("pool", ["builder"])
    var f = Fleet(0, QUIET_START)
    f.record_named_in("pool", id("b1"), "builder", unhealthy(beat("2.0")), 990)
    var minimums: List[Int] = [0, 1, 5]
    for i in range(len(minimums)):
        var d = Optional[Desired](desired("2.0", minimums[i], minimums[i]))
        assert_true(converge_native(def_, d, f, NOW).state == State.CONVERGED)
    f.record_named_in("pool", id("b2"), "builder", beat("1.0"), 990)
    var d = Optional[Desired](desired("2.0", 0, 0))
    assert_true(converge_native(def_, d, f, NOW).state == State.IN_PROGRESS)


# Proves: roles are listed frontend, storage, daemon, mac-daemon where hosts heard in the reverse order are heard.
# Catches: roles listed alphabetically where the status and CI have always read the legacy order.
def test_kbf_roles_in_convergence_keep_the_legacy_order() raises:
    """The roles of the legacy service come in the legacy order."""
    var hosts = List[HostSpec]()
    hosts.append(_spec("m1", "mac-daemon", beat("2.0")))
    hosts.append(_spec("d1", "daemon", beat("2.0")))
    hosts.append(_spec("s1", "storage", beat("2.0")))
    hosts.append(_spec("f1", "frontend", beat("2.0")))
    var c = _read(1, 1, hosts^)
    assert_equal(_names(c.roles), "frontend,storage,daemon,mac-daemon")


# Proves: roles the four legacy names do not cover are listed after them, by name: a definition with zeta, alpha, daemon and
# frontend lists frontend, daemon, alpha, zeta.
# Catches: roles listed before the legacy ones or in the order the hosts were heard.
def test_roles_of_a_definition_come_legacy_first_then_by_name() raises:
    """The roles of a definition come legacy first, then by name."""
    var def_ = ServiceDef("pool", ["zeta", "alpha", "daemon", "frontend"])
    var f = Fleet(0, QUIET_START)
    var roles = List[String]()
    roles.append("zeta")
    roles.append("alpha")
    roles.append("daemon")
    roles.append("frontend")
    for i in range(len(roles)):
        f.record_named_in("pool", id(roles[i] + "-1"), roles[i], beat("2.0"), 990)
    var c = converge_native(def_, Optional[Desired](desired("2.0", 0, 0)), f, NOW)
    assert_equal(_names(c.roles), "frontend,daemon,alpha,zeta")
    assert_true(c.state == State.CONVERGED)


# Proves: a host of a role the definition does not name does not enter the counts: a stranger at the old version beside a
# builder at the new one leaves the service converged, with one role listed.
# Catches: a stranger counted behind, which would keep the service from converging.
def test_convergence_counts_only_the_roles_of_the_definition() raises:
    """Convergence counts only the roles of the definition."""
    var def_ = ServiceDef("pool", ["builder"])
    var f = Fleet(0, QUIET_START)
    f.record_named_in("pool", id("b1"), "builder", beat("2.0"), 990)
    f.record_named_in("pool", id("x1"), "stranger", beat("1.0"), 990)
    var c = converge_native(def_, Optional[Desired](desired("2.0", 0, 0)), f, NOW)
    assert_equal(_names(c.roles), "builder")
    assert_true(c.state == State.CONVERGED)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
