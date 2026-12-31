# =============================================================================
# test_service_repository_set.mojo -- a set of the desired state is judged by the repository its package was given.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/service_repository_tests.rs, the two that test_service_repository.mojo left until the
# operator's set was in this package: a_config_package_set_to_a_private_repository_deploys_to_its_group and
# a_set_of_a_role_placed_service_is_judged_by_the_repository_it_was_given.
#
# Not ported: nothing of the two.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.release import Target, TargetList

from hostkeeper_wire import ServiceBeat

from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.testing import beat_of, runs
from hostkeeper_coordinator_fleet.testing_calls import installer
from hostkeeper_coordinator_fleet.testing_releases import list_of, repository_entry

from hostkeeper_coordinator_groups.repository_push import PRIVATE_FEATURE
from hostkeeper_coordinator_groups.service_errors import SetError
from hostkeeper_coordinator_groups.testing_group_farm import group_with, host_in, new_farm, one_stage, order_on, set_in, stages_of
from hostkeeper_coordinator_groups.testing_prerequisites import Scratch
from hostkeeper_coordinator_groups.testing_host_groups import World
from hostkeeper_coordinator_groups.testing_repositories import credential_in, private, put
from hostkeeper_coordinator_groups.testing_services import registry_has, set_to


def _refusal(mut world: World, group: String, service: String, at: String, channel: String) raises -> String:
    """The reason the operator's set of `service` at `at` in `group`, with a release whose one entry is the repository channel
    `channel`, is refused with; empty when it is accepted."""
    var targets = Dict[String, TargetList]()
    var entries = List[Target]()
    entries.append(repository_entry(service, channel))
    targets["linux-x86_64"] = list_of(entries^)
    try:
        _ = set_in(
            world,
            group,
            String('{"service":"', service, '","version":"', at, '"}'),
            Optional[Dict[String, TargetList]](targets^),
        )
    except refused:
        return refused.reason().value()
    return String()


# Proves: a config package set to a private repository of the registry deploys to its group: a set with a release whose entry names
# that repository's channel for the group (`acme-alpha`) is refused `repository_unknown` before the package has the repository, and
# after `SetRepository` is accepted and the group's host is ordered to install the package; an entry naming the default repository's
# channel is then refused.
# Catches: a package of a private repository that no release can name (every package taken for `komira`), or a repository set that
# does not reach the check a deployment is judged by or the install order of the host.
def test_a_config_package_set_to_a_private_repository_deploys_to_its_group() raises:
    var world = new_farm()
    var wide = one_stage(Optional[UInt32](UInt32(5)))
    wide.stages = stages_of(100)
    group_with(world, "alpha", "cfg-alpha", wide^)
    host_in(world, "a1", "alpha")
    var scratch = Scratch()
    var credential = credential_in(scratch, "acme-credential", "Bearer x")
    var suites = List[String]()
    suites.append(String("alpha"))
    _ = put(world.rig, private("acme", "https://acme.example.com/apt", suites^, 4, credential))

    assert_equal(_refusal(world, "alpha", "cfg-alpha", "1.0", "acme-alpha"), "repository_unknown")

    _ = set_to(world, "cfg-alpha", "acme")
    assert_equal(_refusal(world, "alpha", "cfg-alpha", "1.0", "acme-alpha"), "")
    assert_equal(_refusal(world, "alpha", "cfg-alpha", "2.0", "komira-testing"), "repository_unknown")
    var features = installer()
    features.append(String(PRIVATE_FEATURE))
    var listed = List[ServiceBeat]()
    listed.append(runs(String("hostkeeper"), "1.0"))
    var ordered = order_on(world, "a1", beat_of(features^, listed^))
    assert_true(Bool(ordered))
    assert_equal(ordered.value().kind, Order.INSTALL)
    assert_equal(ordered.value().service, "cfg-alpha")


# Proves: in a coordinator that places by role, a set of `web` with a release whose entry names the channel `acme-testing` is refused
# `repository_unknown` while `web` comes from `komira`, and accepted once `SetRepository` gave it `acme`.
# Catches: the rollout file's package judged by the repository its definition names rather than the one an operator set.
def test_a_set_of_a_role_placed_service_is_judged_by_the_repository_it_was_given() raises:
    var world = new_farm()
    registry_has(world, "acme")

    assert_equal(_refusal(world, "", "web", "1.0", "acme-testing"), "repository_unknown")

    _ = set_to(world, "web", "acme")
    assert_equal(_refusal(world, "", "web", "1.0", "acme-testing"), "")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
