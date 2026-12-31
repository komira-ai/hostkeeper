# =============================================================================
# test_facts.mojo -- the facts sent to a host: the generation of a host's facts and what raises it, the facts a heartbeat over gRPC
# is answered with, and the rules that decide whether they are sent.
# =============================================================================
#
# Ports the tests of crates/hostkeeper-coordinator/src/facts_tests.rs that do not need the operator's JSON route or the enrollment's
# approvals: `a_raising_entry_gives_its_node_its_number_and_no_other`, `other_entries_raise_nothing`,
# `a_store_opened_again_starts_every_host_at_or_above_every_generation_given`,
# `a_daemon_is_sent_its_facts_until_it_reports_their_generation`,
# `no_facts_go_to_a_daemon_that_did_not_announce_the_feature_or_when_it_is_not_advertised`,
# `the_labels_of_a_host_are_sent_and_an_emptied_set_is_sent_empty` (an exclusion is an audited change with another action) and, for
# `the_group_is_the_role_of_the_enrollment_record_and_an_approval_raises_the_generation` and
# `an_unreadable_enrollment_record_gives_no_facts_for_that_beat`, the group the facts name (`approved_group`) for a host the
# enrollment holds a group of, a role of, the placeholder role of, no record of, and one it cannot read. Not ported, for lack of the
# operator's JSON route (operate.rs, a later part of this row) and the enrollment's approvals (step H10):
# `a_set_labels_raises_its_host_and_a_refusal_or_an_exclusion_raises_nothing`, and the approvals of the group test.
# Differences: the labels of a host are set by an audited change of the operations state (`World.set_labels`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent import HeartbeatRequest, HostFacts, ServiceBeat

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.facts_generations import Generations

from hostkeeper_coordinator_fleet.testing import heartbeat_request, who

from hostkeeper_coordinator_groups.facts import approved_group, host_facts
from hostkeeper_coordinator_groups.testing_host_groups import World

comptime _FEATURE = "facts-v1"


def _entry(action: String, node: Optional[String], seq: UInt64) -> AuditEntry:
    var entry = AuditEntry.new("operator", action)
    entry.node_id = node.copy()
    entry.seq = seq
    return entry^


def _one(key: String, value: String) -> List[Tuple[String, String]]:
    var out = List[Tuple[String, String]]()
    out.append((key.copy(), value.copy()))
    return out^


def _said(features: List[String], generation: Optional[UInt64]) -> HeartbeatRequest:
    return heartbeat_request(features.copy(), List[String](), List[ServiceBeat](), generation)


def _features(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(String(name))
    return out^


def _facts_for(
    mut world: World, host: String, role: String, generation: Optional[UInt64]
) raises -> Optional[HostFacts]:
    """The facts the coordinator sends the host `host` of the role `role` that announces the feature and reports `generation`."""
    return host_facts(
        world.rig.c, world.seams, world.enrolled, who(host, role), _said(_features("heartbeat-v2", _FEATURE), generation)
    )


# Proves: every host's generation is the base until a change raises it; an entry of a raising action (`set_labels`,
# `enroll_approve`, `enroll_replace`, `enrollment.auto_approved`) takes its own number for its node, and a later number of another
# host leaves this one alone.
# Catches: a raise that moves every host, one that ignores an action that changes the facts, or one that goes back to a lower number.
def test_a_raising_entry_gives_its_node_its_number_and_no_other() raises:
    var generations = Generations.starting_at(7)
    assert_equal(generations.of("a"), 7)
    assert_equal(generations.of("b"), 7)
    var actions = _features("set_labels", "enroll_approve", "enroll_replace", "enrollment.auto_approved")
    for i in range(len(actions)):
        var seq = UInt64(10 + i)
        var one = List[AuditEntry]()
        one.append(_entry(actions[i], Optional[String]("a"), seq))
        generations.raise_for(one)
        assert_equal(generations.of("a"), seq, actions[i])
        assert_equal(generations.of("b"), 7, actions[i])
    var other = List[AuditEntry]()
    other.append(_entry("set_labels", Optional[String]("b"), 20))
    generations.raise_for(other)
    assert_equal(generations.of("a"), 13)
    assert_equal(generations.of("b"), 20)
    var lower = List[AuditEntry]()
    lower.append(_entry("set_labels", Optional[String]("a"), 5))
    generations.raise_for(lower)
    assert_equal(generations.of("a"), 13)


# Proves: an entry of another action (an exclusion) and an entry that names no node raise nothing.
# Catches: an exclusion or a node-less entry that resends every host its facts.
def test_other_entries_raise_nothing() raises:
    var generations = Generations.starting_at(3)
    var entries = List[AuditEntry]()
    entries.append(_entry("exclude", Optional[String]("a"), 9))
    entries.append(_entry("set_labels", Optional[String](), 10))
    entries.append(_entry("enroll_approve", Optional[String](), 11))
    generations.raise_for(entries)
    assert_equal(generations.of("a"), 3)
    assert_equal(generations.of("b"), 3)


# Proves: a store opened again on the same backend starts every host at the last audit number, which is at least every generation a
# host was given before, so a generation a host holds is never above the coordinator's after a restart.
# Catches: a generation that goes back to 0 at a start, so that a host holding a higher number is sent nothing, or never again
# until the number catches up.
def test_a_store_opened_again_starts_every_host_at_or_above_every_generation_given() raises:
    var world = World()
    world.set_labels("d1", _one("zone", "a"))
    world.set_labels("d2", _one("zone", "b"))
    var last = world.audit()[len(world.audit()) - 1].seq
    var given1 = world.rig.c.core.ops.facts_generation("d1")
    var given2 = world.rig.c.core.ops.facts_generation("d2")
    world.rig.restart()
    for host in ["d1", "d2", "d3"]:
        assert_equal(world.rig.c.core.ops.facts_generation(String(host)), last, host)
    assert_true(given1 <= world.rig.c.core.ops.facts_generation("d1"))
    assert_true(given2 <= world.rig.c.core.ops.facts_generation("d1"))
    world.set_labels("d1", _one("zone", "c"))
    var next = world.audit()[len(world.audit()) - 1].seq
    assert_equal(world.rig.c.core.ops.facts_generation("d1"), next)
    assert_true(next > last)


# Proves: a daemon that announces the feature and reports no generation is sent its facts: the generation, its host id, its group
# (the role of its certificate, with no enrollment), and no labels; one that reports the current generation is sent none; one that
# reports another is sent them again.
# Catches: facts that are never sent, sent at every heartbeat, or not resent to a host whose number is not the current one.
def test_a_daemon_is_sent_its_facts_until_it_reports_their_generation() raises:
    var world = World()
    var current = world.rig.c.core.ops.facts_generation("d1")
    var facts = _facts_for(world, "d1", "daemon", Optional[UInt64]()).value().copy()
    assert_equal(facts.generation, current)
    assert_equal(facts.host_id, "d1")
    assert_equal(facts.host_group, "daemon")
    assert_equal(len(facts.labels), 0)
    assert_false(Bool(_facts_for(world, "d1", "daemon", Optional[UInt64](current))))
    world.set_labels("d2", _one("zone", "a"))
    var newer = world.rig.c.core.ops.facts_generation("d2")
    assert_true(newer > current)
    var again = _facts_for(world, "d2", "daemon", Optional[UInt64](current)).value().copy()
    assert_equal(again.generation, newer)
    assert_equal(_facts_for(world, "d2", "daemon", Optional[UInt64](newer + 1)).value().copy().generation, newer)


# Proves: a daemon that does not announce the feature (an old daemon) is sent none, and so is one when the coordinator does not
# advertise it, whatever the daemon announces.
# Catches: a field an older daemon reads strictly and refuses, or one sent for a feature the coordinator does not offer.
def test_no_facts_go_to_a_daemon_that_did_not_announce_the_feature_or_when_it_is_not_advertised() raises:
    var world = World()
    var plain = _said(_features("heartbeat-v2"), Optional[UInt64]())
    assert_false(Bool(host_facts(world.rig.c, world.seams, world.enrolled, who("d1", "daemon"), plain)))
    var silent = _said(_features(), Optional[UInt64]())
    assert_false(Bool(host_facts(world.rig.c, world.seams, world.enrolled, who("d1", "daemon"), silent)))
    assert_true(Bool(_facts_for(world, "d1", "daemon", Optional[UInt64]())))
    world.rig.c.core.features = _features("heartbeat-v2")
    assert_false(Bool(_facts_for(world, "d1", "daemon", Optional[UInt64]())))


def _label(facts: HostFacts, key: String) -> String:
    var found = facts.labels.get(key)
    if found:
        return found.value()
    return "unset"


# Proves: the labels an operator set appear in the facts with a raised generation; a second set replaces them; an emptied set gives
# empty labels with a generation raised again; the labels of another host are not in them; an exclusion is not a fact.
# Catches: labels read from the wrong host, a stale set after a change, or an emptied set that is not told to the host (its
# generation not raised).
def test_the_labels_of_a_host_are_sent_and_an_emptied_set_is_sent_empty() raises:
    var world = World()
    var before = _facts_for(world, "d1", "daemon", Optional[UInt64]()).value().copy()
    var zone_rack = List[Tuple[String, String]]()
    zone_rack.append(("zone", "a"))
    zone_rack.append(("rack", "r1"))
    world.set_labels("d1", zone_rack^)
    world.set_labels("d2", _one("zone", "z"))
    var set = _facts_for(world, "d1", "daemon", Optional[UInt64](before.generation)).value().copy()
    assert_equal(len(set.labels), 2)
    assert_equal(_label(set, "zone"), "a")
    assert_equal(_label(set, "rack"), "r1")
    assert_true(set.generation > before.generation)
    world.set_labels("d1", _one("zone", "b"))
    var replaced = _facts_for(world, "d1", "daemon", Optional[UInt64](set.generation)).value().copy()
    assert_equal(len(replaced.labels), 1)
    assert_equal(_label(replaced, "zone"), "b")
    assert_true(replaced.generation > set.generation)
    world.set_labels("d1", List[Tuple[String, String]]())
    var emptied = _facts_for(world, "d1", "daemon", Optional[UInt64](replaced.generation)).value().copy()
    assert_equal(len(emptied.labels), 0)
    assert_true(emptied.generation > replaced.generation)
    world.exclude("web", "d1")
    assert_false(Bool(_facts_for(world, "d1", "daemon", Optional[UInt64](emptied.generation))))


# Proves: the group the facts name is the group the host's enrollment record holds, not the role of its certificate; a host
# approved in no group (the placeholder role) is in none; one whose record names a role and no group is in the group of that name;
# one the store holds no record of, or a coordinator with no enrollment, takes the role of its certificate; and a record the store
# cannot read gives no facts this heartbeat, and once it reads again the facts are sent.
# Catches: a group taken from the certificate once the record says otherwise, facts sent with a group guessed from the
# certificate when the record is unreadable, or an unreadable record that fails the heartbeat.
def test_the_group_is_the_role_of_the_enrollment_record_and_an_unreadable_record_gives_no_facts() raises:
    var world = World()
    world.enrolled.enroll("s1", "storage", "alpha")
    world.enrolled.enroll("s2", "ungrouped", "")
    world.enrolled.enroll("s3", "frontend", "")
    assert_equal(approved_group(world.enrolled, who("s1", "frontend")).value(), "alpha")
    assert_equal(approved_group(world.enrolled, who("s2", "frontend")).value(), "")
    assert_equal(approved_group(world.enrolled, who("s3", "storage")).value(), "frontend")
    assert_equal(approved_group(world.enrolled, who("farm-1", "daemon")).value(), "daemon")
    var facts = _facts_for(world, "s1", "frontend", Optional[UInt64]()).value().copy()
    assert_equal(facts.host_group, "alpha")
    world.enrolled.break_reads()
    assert_false(Bool(approved_group(world.enrolled, who("s1", "frontend"))))
    assert_false(Bool(_facts_for(world, "s1", "storage", Optional[UInt64]())))
    world.enrolled.mend()
    assert_true(Bool(_facts_for(world, "s1", "storage", Optional[UInt64]())))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
