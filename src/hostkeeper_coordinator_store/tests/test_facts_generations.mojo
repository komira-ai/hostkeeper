# =============================================================================
# test_facts_generations.mojo -- the generation of each host's facts, as the operations store keeps it.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/facts_tests.rs's tests of `Generations` that need no fleet: a host's generation is
# the number of the newest change that raised it, and a host none raised is at the number of the last audit entry when the
# store was opened. The tests of the facts calls (`Hosts.GetFacts`, the move) are the fleet's.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.edit import Facts
from hostkeeper_coordinator_store.facts_generations import Generations


def _entry(action: String, node: String, seq: UInt64) -> AuditEntry:
    var entry = AuditEntry.new("operator", action)
    entry.node_id = Optional[String](node)
    entry.seq = seq
    return entry^


def _one(var entry: AuditEntry) -> List[AuditEntry]:
    var entries = List[AuditEntry]()
    entries.append(entry^)
    return entries^


# Proves: a host no change raised is at the base; a change that raises a host's facts moves that host alone to its number, and
# one that does not (an exclusion, a change of no node) moves nobody.
# Catches: every host moving when one changes, and a change that cannot move a host's facts moving it.
def test_a_change_raises_the_generation_of_its_host_alone() raises:
    var generations = Generations.starting_at(7)
    assert_equal(generations.of("n1"), 7)
    generations.raise_for(_one(_entry("set_labels", "n1", 9)))
    assert_equal(generations.of("n1"), 9)
    assert_equal(generations.of("n2"), 7)
    generations.raise_for(_one(_entry("exclude", "n2", 10)))
    assert_equal(generations.of("n2"), 7)
    var nodeless = AuditEntry.new("operator", "set_labels")
    nodeless.seq = 11
    generations.raise_for(_one(nodeless^))
    assert_equal(generations.of("n1"), 9)


# Proves: a generation never moves down: an older number raises nothing, and a base above every raise wins.
# Catches: a replayed or renumbered entry lowering the generation a host's facts were read at.
def test_a_generation_never_moves_down() raises:
    var generations = Generations.starting_at(20)
    generations.raise_for(_one(_entry("host_move", "n1", 12)))
    assert_equal(generations.of("n1"), 20)
    var kept = Generations.kept(Facts())
    kept.raise_for(_one(_entry("enroll_approve", "n1", 12)))
    kept.raise_for(_one(_entry("enroll_replace", "n1", 8)))
    assert_equal(kept.of("n1"), 12)


# Proves: `replace` takes the generations read afresh, `copied` gives them back, and a copy of the handle sees the same map.
# Catches: a copy that holds a map of its own, so a refresh in one store handle is lost to the other.
def test_replace_and_copied_move_the_generations_as_read() raises:
    var generations = Generations.kept(Facts())
    var shared = generations.copy()
    var facts = Facts()
    _ = facts.insert(String("n1"), UInt64(4))
    generations.replace(facts^)
    assert_equal(shared.of("n1"), 4)
    assert_equal(shared.of("n3"), 0)
    assert_equal(len(shared.copied()), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
