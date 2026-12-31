# =============================================================================
# test_assigned_counts.mojo -- the hosts the convergence counts for a service assigned beyond its rollout file.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/assigned_counts_tests.rs: an operator's `Services.Assign` of a role or a host adds its
# hosts to the counts, by the same assignment function the order path asks, and `Services.Unassign` takes them out
# (`a_role_assigned_by_an_operator_is_counted_until_its_hosts_are_at_desired`, `an_unassign_takes_the_hosts_out_of_the_count`,
# `hosts_the_order_path_does_not_order_are_not_counted`, `an_assigned_host_the_order_path_cannot_install_is_not_missing` and
# `an_assigned_host_held_or_without_a_package_is_not_missing`). The rig runs `web` and `db` on the roles `daemon` and `storage`;
# the roles `mac` and `arm` are in no rollout file.
# Differences: the Rust tests read the status and `GET /v1/convergence` and the `Releases.Status` answer built from them (step
# H11); these read the convergence the fleet computes, its state, the counts of each role and the hosts missing (no host counts
# at all is none missing), which those answers are built from.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Platform, ServiceBeat, Version

from hostkeeper_decide.testing import version

from hostkeeper_coordinator_fleet.converge_types import State
from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.testing import beat_of, new_daemon, runs
from hostkeeper_coordinator_fleet.testing_calls import installer

from hostkeeper_coordinator_groups.testing_assign import (
    WEB,
    ask_typed,
    assign_to,
    beat_on,
    beats,
    convergence_of_service,
    counts_text,
    entry_of,
    hold_on,
    order_text,
    scope_host,
    serviced,
    set_service,
    set_targets,
    set_unreleased,
    unassign_from,
    unhold_on,
)
from hostkeeper_coordinator_groups.testing_host_groups import World


def _beat(mut world: World, host: String, role_name: String, var services: List[ServiceBeat]) raises -> Optional[Order]:
    """The heartbeat of the host `host` of the role `role_name`, an agent that takes installs, listing `services`; the order it
    is given, if any."""
    return ask_typed(world, host, role_name, beat_of(installer(), services^)).order.copy()


def _state(mut world: World) raises -> State:
    return convergence_of_service(world, WEB).state


def _missing(mut world: World) raises -> Int:
    var conv = convergence_of_service(world, WEB)
    if not conv.hosts:
        return 0
    return conv.hosts.value().missing


def _roles(mut world: World) raises -> String:
    return counts_text(convergence_of_service(world, WEB))


# Proves: the convergence counts the roles an operator assigned, not only the roles of the rollout file: a host of the assigned
# role that does not list the service is missing; once it runs an older version its role is counted behind; only when it is at the
# desired version is the service converged. A host assigned by its own entry brings its role too, and the added roles follow the
# rollout file's, by name.
# Catches: the status and the convergence counting only the roles of the rollout file, so a service an operator assigned to another
# role reads `converged` while that role's hosts do not run the desired version.
def test_a_role_assigned_by_an_operator_is_counted_until_its_hosts_are_at_desired() raises:
    var world = serviced()
    set_service(world, WEB, "2.0", 1)
    _ = _beat(world, "d1", "daemon", beats(runs(WEB, "2.0")))
    _ = _beat(world, "m1", "mac", List[ServiceBeat]())
    assert_true(_state(world) == State.CONVERGED)
    assert_equal(_roles(world), "daemon:1/0/0/0;")

    _ = assign_to(world, WEB, "", "mac")
    assert_true(_state(world) == State.IN_PROGRESS)
    assert_equal(_roles(world), "daemon:1/0/0/0;")
    assert_equal(_missing(world), 1)

    _ = _beat(world, "m1", "mac", beats(runs(WEB, "1.0")))
    assert_true(_state(world) == State.IN_PROGRESS)
    assert_equal(_roles(world), "daemon:1/0/0/0;")
    var updating = runs(WEB, "1.0")
    updating.updating = Optional[Version](version("2.0"))
    _ = _beat(world, "m1", "mac", beats(updating^))
    assert_true(_state(world) == State.IN_PROGRESS)
    assert_equal(_roles(world), "daemon:1/0/0/0;mac:0/1/0/0;")

    _ = _beat(world, "m1", "mac", beats(runs(WEB, "2.0")))
    assert_true(_state(world) == State.CONVERGED)
    assert_equal(_roles(world), "daemon:1/0/0/0;mac:1/0/0/0;")
    assert_equal(_missing(world), 0)

    _ = _beat(world, "a1", "arm", beats(runs(WEB, "1.0")))
    assert_true(_state(world) == State.CONVERGED)
    _ = assign_to(world, WEB, "a1", "")
    _ = _beat(world, "a1", "arm", beats(runs(WEB, "1.0")))
    assert_true(_state(world) == State.IN_PROGRESS)
    _ = _beat(world, "a1", "arm", beats(runs(WEB, "2.0")))
    assert_true(_state(world) == State.CONVERGED)
    assert_equal(_roles(world), "daemon:1/0/0/0;arm:1/0/0/0;mac:1/0/0/0;")


# Proves: after the `Unassign` of the role, and of a host assigned by its own entry, neither is counted, missing or behind.
# Catches: an `Unassign` that leaves its hosts in the counts, so a service taken off a role never converges again while that role
# keeps an older version.
def test_an_unassign_takes_the_hosts_out_of_the_count() raises:
    var world = serviced()
    set_service(world, WEB, "2.0", 1)
    _ = _beat(world, "d1", "daemon", beats(runs(WEB, "2.0")))
    _ = _beat(world, "m2", "mac", List[ServiceBeat]())
    _ = assign_to(world, WEB, "", "mac")
    _ = _beat(world, "m1", "mac", beats(runs(WEB, "1.0")))
    _ = _beat(world, "a1", "arm", beats(runs(WEB, "1.0")))
    _ = assign_to(world, WEB, "a1", "")
    _ = _beat(world, "a1", "arm", beats(runs(WEB, "1.0")))
    assert_true(_state(world) == State.IN_PROGRESS)
    assert_equal(_roles(world), "daemon:1/0/0/0;")
    assert_equal(_missing(world), 1)

    _ = unassign_from(world, WEB, "", "mac", False)
    assert_true(_state(world) == State.IN_PROGRESS)
    _ = unassign_from(world, WEB, "a1", "", False)
    assert_true(_state(world) == State.CONVERGED)
    _ = _beat(world, "m1", "mac", beats(runs(WEB, "1.0")))
    _ = _beat(world, "a1", "arm", beats(runs(WEB, "1.0")))
    assert_true(_state(world) == State.CONVERGED)
    assert_equal(_roles(world), "daemon:1/0/0/0;")
    assert_equal(_missing(world), 0)


# Proves: the counts read the assignment as the order path does: a rollout role taken off by `Unassign` while its host still runs
# an older version, a host of an assigned role whose agent cannot list its services (never ordered, so never missing), and a held
# host of an assigned role (never ordered, so never counted) leave the service converged, as the order path leaves them unordered.
# Catches: the counts reading an assignment the order path does not.
def test_hosts_the_order_path_does_not_order_are_not_counted() raises:
    var world = serviced()
    set_service(world, WEB, "2.0", 1)
    _ = _beat(world, "d1", "daemon", beats(runs(WEB, "2.0")))
    _ = _beat(world, "s1", "storage", beats(runs(WEB, "1.0")))
    assert_true(_state(world) == State.IN_PROGRESS)
    _ = unassign_from(world, WEB, "", "storage", False)
    assert_equal(order_text(_beat(world, "s1", "storage", beats(runs(WEB, "1.0")))), "none")
    assert_true(_state(world) == State.CONVERGED)

    _ = ask_typed(world, "m1", "mac", beat_of(List[String](), List[ServiceBeat]()))
    _ = assign_to(world, WEB, "", "mac")
    _ = ask_typed(world, "m1", "mac", beat_of(List[String](), List[ServiceBeat]()))
    assert_true(_state(world) == State.CONVERGED)

    _ = _beat(world, "m2", "mac", beats(runs(WEB, "2.0")))
    hold_on(world, WEB, scope_host("m2"))
    assert_equal(order_text(_beat(world, "m2", "mac", beats(runs(WEB, "1.0")))), "none")
    assert_true(_state(world) == State.CONVERGED)
    assert_equal(_roles(world), "daemon:1/0/0/0;")


# Proves: an assigned host the order path can never install the service on is not missing: a host whose daemon lists its services
# but does not take installs (`unsupported`), and a host whose platform the release lists no entries for (`no_target`); a host of
# the same role on a listed platform is.
# Catches: an assigned host counted missing although the order path can never install the service on it, which would keep the
# service from converging for ever.
def test_an_assigned_host_the_order_path_cannot_install_is_not_missing() raises:
    var world = serviced()
    var targets = String('{"linux-x86_64":', entry_of(1), ',"linux-arm64":', entry_of(2), "}")
    set_targets(world, WEB, "2.0", targets)
    _ = ask_typed(world, "d1", "daemon", beat_on(Platform.LINUX_X86_64, beats(runs(WEB, "2.0"))))
    _ = ask_typed(world, "m1", "mac", beat_on(Platform.DARWIN_ARM64, List[ServiceBeat]()))
    _ = ask_typed(world, "m2", "mac", beat_of(new_daemon(), List[ServiceBeat]()))
    _ = assign_to(world, WEB, "", "mac")
    assert_equal(order_text(ask_typed(world, "m1", "mac", beat_on(Platform.DARWIN_ARM64, List[ServiceBeat]())).order), "none")
    assert_equal(order_text(ask_typed(world, "m2", "mac", beat_of(new_daemon(), List[ServiceBeat]())).order), "none")
    assert_true(_state(world) == State.CONVERGED)
    assert_equal(_roles(world), "daemon:1/0/0/0;")
    assert_equal(_missing(world), 0)

    _ = ask_typed(world, "m3", "mac", beat_on(Platform.LINUX_ARM64, List[ServiceBeat]()))
    assert_true(_state(world) == State.IN_PROGRESS)
    assert_equal(_roles(world), "daemon:1/0/0/0;")
    assert_equal(_missing(world), 1)


# Proves: an assigned host the order path holds back for good is not missing: a host an operator holds (`held`), and every host
# while the desired version names no release (`no_build_for_host`); once the hold is released, and once CI sets a version with a
# package, the host is missing until it installs.
# Catches: an assigned host counted missing while the order path holds its install back for good.
def test_an_assigned_host_held_or_without_a_package_is_not_missing() raises:
    var world = serviced()
    set_unreleased(world, WEB, "2.0")
    _ = _beat(world, "d1", "daemon", beats(runs(WEB, "2.0")))
    _ = _beat(world, "m1", "mac", List[ServiceBeat]())
    _ = assign_to(world, WEB, "", "mac")
    assert_equal(order_text(_beat(world, "m1", "mac", List[ServiceBeat]())), "none")
    # A version CI set with no release picks no host an entry, so no host is counted at all.
    assert_true(_state(world) == State.IN_PROGRESS)

    set_service(world, WEB, "2.0", 1)
    hold_on(world, WEB, scope_host("m1"))
    assert_equal(order_text(_beat(world, "m1", "mac", List[ServiceBeat]())), "none")
    assert_true(_state(world) == State.CONVERGED)
    assert_equal(_roles(world), "daemon:1/0/0/0;")
    assert_equal(_missing(world), 0)

    unhold_on(world, WEB, scope_host("m1"))
    assert_true(_state(world) == State.IN_PROGRESS)
    assert_equal(_roles(world), "daemon:1/0/0/0;")
    assert_equal(_missing(world), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
