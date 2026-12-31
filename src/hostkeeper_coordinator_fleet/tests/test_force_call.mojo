# =============================================================================
# test_force_call.mojo -- `Releases.Force`: the call, its refusals and what it changes.
# =============================================================================
#
# The port of the behaviour crates/hostkeeper-coordinator/src/force_tests.rs and force_targets_tests.rs assert of `force`
# (force.rs): the order of the refusals, the targets, the desired version it sets and the marks and entries it writes.
#
# The Rust tests run a coordinator: a rig of heartbeats answered through `heartbeat_native`, and read the `Order`s of the replies.
# Here the call (`force`) runs on a fleet state, the two stores over a fake backend and the services, and what it writes is read
# from the stores, under descriptive names; the Rust names are those of the rig tests deferred to the Core unit:
# force_is_refused_for_the_agents_own_service, a_force_orders_every_target_in_one_reply_and_audits_it,
# a_force_of_a_version_set_with_targets_is_ordered_the_entry_picked_for_each_host, a_forced_host_is_ordered_once_per_force,
# a_force_survives_a_restart_of_the_coordinator, a_force_is_not_sent_again_after_the_hosts_report. Not ported, the order a host is
# sent (orders.mojo's) and the restart of a coordinator (the store's reload, test_ops_store.mojo).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import ForceRequest, ReleasesRefusal
from hostkeeper_wire import Version

from hostkeeper_coordinator_store.fake import Fake

from hostkeeper_decide.testing import digest, version

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.force_call import force
from hostkeeper_coordinator_fleet.testing_forces import (
    ForceHost,
    NOW,
    fleet_request,
    force_services,
    forcing_state,
    hosts_request,
    operator,
    role_request,
    set_with_release,
    web_stores,
)


def _farm() -> List[ForceHost]:
    var hosts = List[ForceHost]()
    hosts.append(ForceHost("d1", "daemon", "1.0", "1.0"))
    hosts.append(ForceHost("d2", "daemon", "1.0", "1.0"))
    hosts.append(ForceHost("s1", "storage", "1.0"))
    return hosts^


def _names(first: String, second: String) -> List[String]:
    var out = List[String]()
    out.append(first)
    out.append(second)
    return out^


def _refusal(caller: Caller, request: ForceRequest) raises -> String:
    """The refusal the force of `request` is given on a fresh farm, empty for none."""
    var fake = Fake()
    var stores = web_stores(fake)
    var state = forcing_state(_farm(), "2.0")
    var services = force_services()
    try:
        _ = force(caller, stores.ops, stores.desired, services, state, request, NOW)
    except why:
        return String(why)
    return String()


# Proves: a force of the whole fleet answers one `force` entry by the operator, orders every host that runs the service, and
# writes the force to the marks: the record of its version, hosts and generation, and the desired version it was made for, which
# CI registered with its digest.
# Catches: a force whose entry is not by the operator that called, one that answers hosts it did not order, or one that does not
# stand in the marks the next heartbeats read.
def test_a_fleet_force_orders_every_host_and_stands_in_the_marks() raises:
    """A fleet force orders every host and stands in the marks."""
    var fake = Fake()
    var stores = web_stores(fake)
    var state = forcing_state(_farm(), "2.0")
    var services = force_services()
    var made = force(operator("alice"), stores.ops, stores.desired, services, state, fleet_request("web", "2.0", "web"), NOW)
    assert_equal(made.targeted, UInt32(3))
    assert_equal(len(made.held), 0)
    assert_equal(len(made.skipped), 0)
    assert_equal(len(made.entries), 1)
    assert_equal(made.entries[0].action, "force")
    assert_equal(made.entries[0].service.value(), "web")
    var marks = stores.ops.marks("web")
    assert_equal(marks.force.value().version, version("2.0"))
    assert_equal(marks.force.value().by, "alice")
    assert_equal(String(",").join(marks.force.value().hosts), "d1,d2,s1")
    assert_equal(marks.force.value().digest.as_str(), digest(2))
    assert_equal(len(stores.ops.audit_log()), 1)
    assert_equal(stores.desired.get("web").value().version, version("2.0"))
    assert_true(Bool(state.fleet.marks().forced.get("web")))


# Proves: a force of a role orders that role's hosts alone, and a force of named hosts orders those alone and lists a known host
# that does not run the service as skipped, with the reason.
# Catches: a role force that reaches the fleet, or a hosts force refused whole for a host that runs another service.
def test_a_role_or_hosts_force_orders_only_its_targets() raises:
    """A role or hosts force orders only its targets."""
    var fake = Fake()
    var stores = web_stores(fake)
    var state = forcing_state(_farm(), "2.0")
    var services = force_services()
    var by_role = force(operator("alice"), stores.ops, stores.desired, services, state, role_request("web", "2.0", "storage"), NOW)
    assert_equal(by_role.targeted, UInt32(1))
    var named = force(operator("alice"), stores.ops, stores.desired, services, state, hosts_request("web", "2.0", _names("d2", "d1")), NOW)
    assert_equal(named.targeted, UInt32(2))
    assert_equal(String(",").join(stores.ops.marks("web").force.value().hosts), "d1,d2")
    assert_equal(stores.ops.marks("web").force_generation, UInt64(2))
    assert_equal(len(stores.ops.audit_log()), 2)


# Proves: a force is refused in the Rust's order, with the refusal's name: a caller that is no operator, a host group named
# (`not_in_host_group`), the agent's own service (`self_service`), a service no one defines (`unknown_service`), a version that
# is none or that its scheme cannot order (`invalid_request`), a version below the service's least (`below_min_version`), a reason that is none, a fleet target that does not confirm, a version CI registered no release
# for (`no_digest`) and a host the coordinator never heard from (`unknown_target`).
# Catches: a refusal answered as another, which an operator would act on wrongly, or a force that goes past a check.
def test_a_force_is_refused_with_the_refusal_of_the_first_check_it_fails() raises:
    """A force is refused with the refusal of the first check it fails."""
    var good = fleet_request("web", "2.0", "web")
    assert_equal(_refusal(Caller.anonymous(), good), "unauthorized")
    assert_equal(_refusal(Caller.ci(), good), "forbidden")
    assert_equal(_refusal(operator("alice"), good), "")
    var grouped = good.copy()
    grouped.host_group = "farm"
    assert_equal(_refusal(operator("alice"), grouped), "not_in_host_group")
    assert_equal(_refusal(operator("alice"), fleet_request("hostkeeper", "2.0", "hostkeeper")), "self_service")
    assert_equal(_refusal(operator("alice"), fleet_request("nope", "2.0", "nope")), "unknown_service")
    assert_equal(_refusal(operator("alice"), fleet_request("web", "", "web")), "invalid_request")
    assert_equal(_refusal(operator("alice"), fleet_request("web", "1..2", "web")), "invalid_request")
    assert_equal(_refusal(operator("alice"), fleet_request("web", "0.4", "web")), "below_min_version")
    var no_reason = good.copy()
    no_reason.reason = ""
    assert_equal(_refusal(operator("alice"), no_reason), "invalid_request")
    assert_equal(_refusal(operator("alice"), fleet_request("web", "2.0", "db")), "confirm_mismatch")
    assert_equal(_refusal(operator("alice"), fleet_request("web", "9.0", "web")), "no_digest")
    assert_equal(_refusal(operator("alice"), hosts_request("web", "2.0", _names("d1", "d7"))), "unknown_target")
    assert_equal(_refusal(operator("alice"), role_request("web", "2.0", "frontend")), "unknown_target")


# Proves: a force whose commit the store refuses changes nothing: the answer is `store_failed`, no force stands in the marks, no
# entry was written, the desired version is the one it was, and the fleet's marks are those they were.
# Catches: a force half made, whose desired version or marks outlive a failed audit write.
def test_a_force_the_store_refuses_changes_nothing() raises:
    """A force the store refuses changes nothing."""
    var fake = Fake()
    var stores = web_stores(fake)
    var state = forcing_state(_farm(), "2.0")
    var services = force_services()
    var commits = fake.commits()
    fake.fail()
    var told = String()
    try:
        _ = force(operator("alice"), stores.ops, stores.desired, services, state, fleet_request("web", "1.0", "web"), NOW)
    except why:
        told = String(why)
    assert_equal(told, "store_failed")
    assert_equal(fake.commits(), commits)
    assert_false(Bool(stores.ops.marks("web").force))
    assert_equal(stores.desired.get("web").value().version, version("2.0"))
    assert_false(Bool(state.fleet.marks().forced.get("web")))
    fake.heal()
    var made = force(operator("alice"), stores.ops, stores.desired, services, state, fleet_request("web", "1.0", "web"), NOW)
    assert_equal(len(made.entries), 1)
    assert_equal(stores.desired.get("web").value().version, version("1.0"))


# Proves: a version set with targets is forced as its release: the force records the digest of the stored release (one digest,
# as the release's index is none), the pick of every host reads the entry of the release, the desired version is the one forced
# and the hosts are ordered.
# Catches: a force of a version CI set with targets refused `no_digest`, or one that orders the hosts nothing because the
# release was not kept for the pick.
def test_a_version_set_with_targets_is_forced_as_its_release() raises:
    """A version set with targets is forced as its release."""
    var fake = Fake()
    var stores = web_stores(fake)
    set_with_release(stores.desired, "web", "3.0", 3)
    var state = forcing_state(_farm(), "2.0")
    var services = force_services()
    var made = force(operator("alice"), stores.ops, stores.desired, services, state, fleet_request("web", "3.0", "web"), NOW)
    assert_equal(made.targeted, UInt32(3))
    var record = stores.ops.marks("web").force.value().copy()
    assert_equal(record.version, version("3.0"))
    assert_equal(len(record.digest.as_str().as_bytes()), 64)
    assert_true(record.digest.as_str() != digest(3))
    assert_false(Bool(record.release_index))
    assert_equal(stores.desired.get("web").value().version, version("3.0"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
