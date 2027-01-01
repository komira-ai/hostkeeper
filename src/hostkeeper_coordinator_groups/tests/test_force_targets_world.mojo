# =============================================================================
# test_force_targets_world.mojo -- what a force marks, takes no slot for and records, over a coordinator with CI's set and the
# operator's calls.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/force_targets_tests.rs that the fleet package's test_force_rig.mojo could not run
# because they call `Releases.MarkBad` or CI's set: a_version_left_that_is_bad_already_is_not_marked_again,
# a_forced_host_that_is_updating_takes_no_update_slot, a_force_that_cannot_be_written_is_refused_as_store_failed,
# a_ci_set_that_cannot_end_the_force_answers_an_ops_error and
# a_force_of_a_version_set_over_an_index_is_recorded_and_orders_no_host.
#
# Not ported over a coordinator: a_force_of_a_release_records_one_digest_and_no_index (the shape of the record in the ops file;
# the store's test_types_force.mojo, in hostkeeper_coordinator_store, ports it to `ForceRecord`: its keys and an old record with
# an index). force_targets_are_described_as_the_audit_says_them is ported there too (the store's `describe`). The state that a
# refused force must leave is the world's `state()`, where the Rust compares the bytes of the ops file.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import ReleasesRefusal
from hostkeeper_wire import ServiceReply

from hostkeeper_coordinator_store.fake import store_failure
from hostkeeper_coordinator_store.registry import Digest

from hostkeeper_decide.testing import version

from hostkeeper_coordinator_fleet.orders import Order

from hostkeeper_coordinator_groups.service_errors import SetError
from hostkeeper_coordinator_groups.testing_assign import ask_typed, update_reply
from hostkeeper_coordinator_groups.testing_ci import digest_body, set_index, try_set
from hostkeeper_coordinator_groups.testing_farm import (
    DAEMON,
    Intro,
    WEB,
    both,
    ci_farm,
    force_at,
    force_fleet,
    force_request,
    force_made,
    hosts_of,
    introduce,
    joined,
    marks_of_web,
    mark_web_bad,
    refusal_of_force,
    registered,
    skipped,
    two_hosts,
    updating_beat,
    versions_of,
    web_only,
    entry_actions,
)
from hostkeeper_coordinator_fleet.testing_forces import hosts_request


# Proves: a version a targeted host leaves that is marked bad already is not marked again: the force writes no `mark_bad` entry for
# it, and does not count it among the versions it left.
# Catches: a second mark of a version already bad, or a version an operator marked taken for one the force left.
def test_a_version_left_that_is_bad_already_is_not_marked_again() raises:
    var world = ci_farm()
    var hosts = List[Intro]()
    hosts.append(Intro("d1", String(DAEMON), web_only("3.0")))
    hosts.append(Intro("d2", String(DAEMON), web_only("1.0")))
    introduce(world, hosts^)
    registered(world, versions_of(("1.0", 1), ("2.0", 2)))
    mark_web_bad(world, "3.0")

    var response = force_fleet(world, "2.0", False)

    assert_equal(joined(entry_actions(response)), "force")
    assert_equal(response.targeted, 2)
    var marks = marks_of_web(world)
    assert_equal(len(marks.bad), 1)
    assert_true(marks.bad[0] == version("3.0"))
    assert_equal(len(marks.bad_by_force), 0)


# Proves: a forced pair takes no update slot: while a force of `web` stands and the forced `d1` is updating, the gate still orders
# another host (`d2`), and then holds the third (`d3`) behind `d2`'s slot as usual.
# Catches: a forced update that blocks the rollout of the rest of the fleet, or a force that frees every slot.
def test_a_forced_host_that_is_updating_takes_no_update_slot() raises:
    var world = ci_farm()
    var hosts = List[Intro]()
    hosts.append(Intro("d1", String(DAEMON), web_only("1.0")))
    hosts.append(Intro("d2", String(DAEMON), web_only("1.0")))
    hosts.append(Intro("d3", String(DAEMON), web_only("1.0")))
    introduce(world, hosts^)
    registered(world, versions_of(("1.0", 1), ("2.0", 2)))
    _ = force_at(world, hosts_request(String(WEB), "2.0", hosts_of("d1"), False))

    var running = ask_typed(world, "d1", String(DAEMON), updating_beat(String(WEB), "2.0"))
    assert_false(Bool(running.order))

    assert_true(ask_typed(world, "d2", String(DAEMON), web_only("1.0")).reply == update_reply("web", "2.0"))
    assert_true(ask_typed(world, "d3", String(DAEMON), web_only("1.0")).reply == ServiceReply.nothing())


# Proves: a force whose operations state cannot be written is refused as `store_failed`, no force stands, no host is sent an order
# and nothing reaches the store.
# Catches: a force that is answered as accepted, or that orders hosts, when its record was not written.
def test_a_force_that_cannot_be_written_is_refused_as_store_failed() raises:
    var world = two_hosts()
    var written = world.state()
    world.rig.fake.refuse(store_failure())

    var refused = refusal_of_force(world, force_request(String(WEB), "1.0"))

    assert_equal(refused, ReleasesRefusal.RELEASES_REFUSAL_STORE_FAILED)
    assert_false(Bool(marks_of_web(world).force))
    var order = ask_typed(world, "d1", String(DAEMON), both("1.0", "1.0")).order.copy()
    assert_false(Bool(order) and order.value().kind == Order.FORCE)
    world.rig.fake.heal()
    assert_true(world.state().same(written))


# Proves: when the operations state cannot be written, CI's set of another version answers `SetError.OPS` and the force it could
# not end still stands.
# Catches: a force that ends in memory only, or a set that reports success when the end of the force was not written.
def test_a_ci_set_that_cannot_end_the_force_answers_an_ops_error() raises:
    var world = two_hosts()
    _ = ask_typed(world, "d1", String(DAEMON), both("1.0", "1.0"))
    _ = force_fleet(world, "2.0", False)
    assert_true(Bool(marks_of_web(world).force))

    world.rig.fake.refuse_ops(store_failure())
    var refused = Optional[SetError]()
    try:
        _ = try_set(world, digest_body("web", "4.0", 3))
    except why:
        refused = Optional[SetError](why^)

    assert_true(Bool(refused))
    assert_equal(refused.value().kind, SetError.OPS)
    assert_true(Bool(marks_of_web(world).force))


# Proves: a force of a version CI set over a release index is accepted and recorded with the digest of the index and the index
# record, as the release before wrote it, and it orders no host: a release index is not read, so no entry is picked
# (`no_build_for_host`).
# Catches: a force of such a version refused, or recorded without its index.
def test_a_force_of_a_version_set_over_an_index_is_recorded_and_orders_no_host() raises:
    var world = two_hosts()
    var packages = List[Tuple[String, Int]]()
    packages.append((String("linux-x86_64"), 1))
    var index_digest = set_index(world, String(WEB), "3.0", packages^)

    var response = force_fleet(world, "3.0", False)

    assert_equal(response.targeted, 0)
    assert_equal(joined(skipped(response)), "d1:no_build_for_host, d2:no_build_for_host")
    var record = marks_of_web(world).force.value().copy()
    assert_true(record.digest == Digest.parse(index_digest))
    assert_true(record.release_index.value().digest == Digest.parse(index_digest))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
