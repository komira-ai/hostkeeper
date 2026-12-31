# =============================================================================
# test_loop_repositories.mojo -- the repository sets and the host's facts of a
# reply, and the reports of a heartbeat: announced and applied only by a daemon
# that has the sink, and only while the coordinator advertises the feature.
# =============================================================================
#
# The port of crates/hostkeeper-link/tests/heartbeat/repositories.rs and
# host_facts.rs. Not ported: `the_private_repository_feature_is_announced_with_a_sink_or_by_the_flag`
# (the feature is not ported), and the private-repository feature in the announced
# lists the Rust tests expect: a daemon with a repository configuration
# announces `repositories-v1` and no more. The JSON the bound measures is read
# as text (Rust reads it as a value).
# =============================================================================

from hostkeeper_proto.release import Repository
from hostkeeper_wire.wire_report import MAX_FEATURES
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_link.fakes_dispatch import FakePorts, Rig, World
from hostkeeper_link.fakes_ports import (
    abort_of,
    recorded,
    reply_with,
    reply_without_order,
    update,
)
from hostkeeper_link.heartbeater import Heartbeater
from hostkeeper_link.host_facts import Label, PushedFacts
from hostkeeper_link.order import Order, Reply
from hostkeeper_link.repositories import PushedSet, RepositoriesReport, RepositoryRefusal
from hostkeeper_link.words import ANNOUNCED, FACTS, REPOSITORIES, Feature


def _beat(mut heartbeater: Heartbeater[FakePorts]):
    _ = heartbeater.beat_once()


def _repeat(text: String, times: Int) -> String:
    var out = String()
    for _ in range(times):
        out += text
    return out^


def _set(generation: UInt64) -> PushedSet:
    var suites: List[String] = ["stable"]
    var components: List[String] = ["main"]
    var fingerprints: List[String] = [_repeat("AB", 20)]
    var keyring: List[UInt8] = [UInt8(0x99), UInt8(0), UInt8(1), UInt8(4)]
    var entries = List[Repository]()
    entries.append(
        Repository(
            String("komira"),
            String("apt"),
            String("https://repo.example.com/debian"),
            suites^,
            components^,
            fingerprints^,
            keyring^,
            String(""),
            String(""),
            List[UInt8](),
            String(""),
        )
    )
    return PushedSet(generation, _repeat("ab", 32), entries^)


def _pushed(features: List[Feature], generation: UInt64) -> Reply:
    var reply = Reply()
    reply.features = features.copy()
    reply.repositories = Optional[PushedSet](_set(generation))
    return reply^


def _managing(name: String) raises -> Rig:
    return Rig.with_world(test_tmpdir(), name, World().managing_repositories())


def _facts(generation: UInt64) -> PushedFacts:
    var labels = List[Label]()
    labels.append(Label("rack", "r12"))
    return PushedFacts(generation, "web-04", "web", labels^)


def _sent(features: List[Feature], generation: UInt64) -> Reply:
    var reply = Reply()
    reply.features = features.copy()
    reply.facts = Optional[PushedFacts](_facts(generation))
    return reply^


def _keeping(name: String) raises -> Rig:
    return Rig.with_world(test_tmpdir(), name, World().keeping_facts())


# Proves a daemon with no repository configuration (a Mac) announces exactly the announced list, sends no report, and applies
# no set. Catches a repository report or a set applied by a host that has no configuration.
def test_a_host_with_no_repository_configuration_announces_none_and_sends_no_report() raises:
    var rig = Rig.new(test_tmpdir(), "repositories_none")
    var heartbeater = rig.heartbeater()
    rig.world.link.answer(_pushed([Feature.REPOSITORIES_V1], 3))
    _beat(heartbeater)
    _beat(heartbeater)
    var beats = rig.world.link.beats()
    assert_true(beats[0].features == ANNOUNCED())
    assert_false(beats[0].repositories)
    assert_false(beats[1].repositories)
    assert_equal(len(rig.world.repositories.applied()), 0)


# Proves a daemon with a repository configuration announces `repositories-v1` after the others, sends its report in every
# heartbeat, and lists the installers its configuration gives at that heartbeat in place of the list given at the start.
# Catches a report that is left out, and installers taken once at the start.
def test_a_host_with_a_repository_configuration_announces_the_feature_and_sends_its_report() raises:
    var rig = _managing("repositories_report")
    var heartbeater = rig.heartbeater()
    _beat(heartbeater)
    var refusal = RepositoryRefusal(5, _repeat("ef", 32), "no")
    var report = RepositoriesReport(4, _repeat("cd", 32), Optional[RepositoryRefusal](refusal^))
    rig.world.repositories.set_report(report.copy())
    var installers: List[String] = ["hostkeeper-archive", "apt"]
    rig.world.repositories.set_installers(installers)
    _beat(heartbeater)
    var beats = rig.world.link.beats()
    var features = ANNOUNCED()
    features.append(REPOSITORIES)
    assert_true(beats[0].features == features)
    # A daemon that holds no pushed set reports generation 0 and no digest.
    assert_true(beats[0].repositories.value() == RepositoriesReport())
    assert_equal(len(beats[0].installers), 0)
    assert_true(beats[1].repositories.value() == report)
    assert_true(beats[1].installers == installers)


# Proves the set of a reply goes to the daemon's configuration only while that reply advertises `repositories-v1`, whole and
# unchanged, once per reply, and that a later reply without the set applies none. Catches a set applied without the feature,
# changed on the way, or applied again.
def test_a_set_is_applied_only_when_the_reply_advertises_the_feature() raises:
    var rig = _managing("repositories_apply")
    var heartbeater = rig.heartbeater()
    rig.world.link.answer(_pushed(List[Feature](), 1))
    rig.world.link.answer(_pushed([Feature.HALT_V1, Feature.REPOSITORIES_V1], 2))
    rig.world.link.answer(reply_without_order(Feature.REPOSITORIES_V1))
    for _ in range(3):
        _beat(heartbeater)
    var applied = rig.world.repositories.applied()
    assert_equal(len(applied), 1)
    assert_true(applied[0] == _set(2))


# Proves a reply that carries a set and an order has both taken: the set goes to the daemon's configuration and the order is
# started. Catches an order or a set dropped when both come in one reply.
def test_a_reply_with_a_set_and_an_order_has_both_taken() raises:
    var rig = _managing("repositories_before_order")
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var answer = _pushed([Feature.REPOSITORIES_V1], 1)
    answer.order = Optional[Order](update("o-1", 1, "x", "2.0"))
    rig.world.link.answer(answer^)
    _beat(heartbeater)
    var applied = rig.world.repositories.applied()
    assert_equal(len(applied), 1)
    assert_true(applied[0] == _set(1))
    # The order of the reply was started.
    assert_equal(rig.world.dispatch.pending(), 1)


# Proves `repositories-v1` is a feature the daemon knows by its name, though it is not among those every daemon announces.
# Catches a feature read from a name it does not have, or announced by every daemon.
def test_the_repositories_feature_reads_back_from_its_name_and_is_not_always_announced() raises:
    assert_equal(String(Feature.REPOSITORIES_V1.as_str()), "repositories-v1")
    var read = Feature.parse("repositories-v1")
    assert_true(read and read.value() == Feature.REPOSITORIES_V1)
    for known in ANNOUNCED():
        assert_true(known != Feature.REPOSITORIES_V1)
    assert_true(len(ANNOUNCED()) < MAX_FEATURES)


# Proves the report counts toward the heartbeat's bound: its JSON has it with a refusal's reason, and the heartbeat of a host
# with no configuration has none. Catches a report left out of what the bound measures.
def test_the_report_is_in_the_json_the_bound_measures() raises:
    var rig = _managing("repositories_json")
    var heartbeater = rig.heartbeater()
    var refusal = RepositoryRefusal(3, _repeat("ef", 32), "bad keyring")
    rig.world.repositories.set_report(RepositoriesReport(2, _repeat("cd", 32), Optional[RepositoryRefusal](refusal^)))
    _beat(heartbeater)
    var beat = rig.world.link.beats()[0].copy()
    var json = beat.to_json()
    var expected = (
        '"repositories":{"digest":"'
        + _repeat("cd", 32)
        + '","generation":2,"refused":{"digest":"'
        + _repeat("ef", 32)
        + '","generation":3,"reason":"bad keyring"}}'
    )
    assert_true(expected in json, json)
    var plain = beat.copy()
    plain.repositories = Optional[RepositoriesReport]()
    assert_false('"repositories"' in plain.to_json())
    assert_true(beat.encoded_len() > plain.encoded_len())
    var unrefused = beat.copy()
    unrefused.repositories.value().refused = Optional[RepositoryRefusal]()
    assert_true('"refused":null' in unrefused.to_json())


# Proves a daemon with no facts file announces exactly the announced list, reports no generation, and writes no facts, even
# from a reply that advertises `facts-v1` and carries them. Catches facts written or reported by a host that keeps no file.
def test_a_host_with_no_facts_file_announces_none_and_reports_no_generation() raises:
    var rig = Rig.new(test_tmpdir(), "host_facts_none")
    var heartbeater = rig.heartbeater()
    rig.world.link.answer(_sent([Feature.FACTS_V1], 3))
    _beat(heartbeater)
    _beat(heartbeater)
    var beats = rig.world.link.beats()
    assert_true(beats[0].features == ANNOUNCED())
    assert_false(beats[0].facts_generation)
    assert_false(beats[1].facts_generation)
    assert_equal(len(rig.world.facts.applied()), 0)


# Proves a daemon with a facts file announces `facts-v1` after the others (after `repositories-v1` when it announces that
# too), reports no generation before its file holds any, and from the heartbeat after a write reports the generation it wrote.
# Catches a feature announced out of order, and a generation reported before it is written.
def test_a_host_with_a_facts_file_announces_the_feature_and_reports_what_it_wrote() raises:
    var rig = _keeping("host_facts_report")
    var heartbeater = rig.heartbeater()
    rig.world.link.answer(_sent([Feature.FACTS_V1], 7))
    _beat(heartbeater)
    _beat(heartbeater)
    var beats = rig.world.link.beats()
    var features = ANNOUNCED()
    features.append(FACTS)
    assert_true(beats[0].features == features)
    assert_false(beats[0].facts_generation)
    assert_equal(beats[1].facts_generation.value(), 7)

    var both = Rig.with_world(test_tmpdir(), "host_facts_and_repositories", World().managing_repositories().keeping_facts())
    var second = both.heartbeater()
    _beat(second)
    var expected = ANNOUNCED()
    expected.append(REPOSITORIES)
    expected.append(FACTS)
    assert_true(both.world.link.beats()[0].features == expected)


# Proves the facts of a reply go to the facts file only while that reply advertises `facts-v1`, whole and unchanged, once per
# reply, and that a later reply without facts writes none. Catches facts written without the feature, or written twice.
def test_facts_are_written_only_when_the_reply_advertises_the_feature() raises:
    var rig = _keeping("host_facts_apply")
    var heartbeater = rig.heartbeater()
    rig.world.link.answer(_sent(List[Feature](), 1))
    rig.world.link.answer(_sent([Feature.HALT_V1, Feature.FACTS_V1], 2))
    rig.world.link.answer(reply_without_order(Feature.FACTS_V1))
    for _ in range(3):
        _beat(heartbeater)
    var applied = rig.world.facts.applied()
    assert_equal(len(applied), 1)
    assert_true(applied[0].facts == _facts(2))
    assert_equal(applied[0].jobs, 0)
    var beats = rig.world.link.beats()
    # Facts not advertised were dropped.
    assert_false(beats[1].facts_generation)
    assert_equal(beats[2].facts_generation.value(), 2)


# Proves the facts of a reply that also carries an order are written before the order is acted on: when the file took them, no
# job was started yet, and the order was started after. Catches a loop that starts the order first, so a config package's
# cutover could read the facts before them.
def test_facts_are_written_before_the_order_of_the_same_reply() raises:
    var rig = _keeping("host_facts_before_order")
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var answer = _sent([Feature.FACTS_V1], 4)
    answer.order = Optional[Order](update("o-1", 1, "x", "2.0"))
    rig.world.link.answer(answer^)
    _beat(heartbeater)
    var applied = rig.world.facts.applied()
    assert_equal(len(applied), 1)
    assert_true(applied[0].facts == _facts(4))
    # The file took the facts while no job had been started.
    assert_equal(applied[0].jobs, 0)
    # Then the order was started.
    assert_equal(rig.world.dispatch.pending(), 1)


# Proves that when the facts file cannot take the facts of a reply, the order of that reply is not started and the loop says
# why, the generation reported stays the one before, and the next reply, whose write succeeds, has its order started. Catches
# an order started over facts that are not there.
def test_an_order_waits_while_its_facts_cannot_be_written() raises:
    var rig = _keeping("host_facts_unwritten")
    rig.install([recorded("x", "1.0")])
    rig.world.facts.set_generation(Optional[UInt64](3))
    rig.world.facts.set_failing(True)
    var heartbeater = rig.heartbeater()
    var first = _sent([Feature.FACTS_V1], 4)
    first.order = Optional[Order](update("o-1", 1, "x", "2.0"))
    rig.world.link.answer(first.copy())
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 0)
    var lines: List[String] = ["order o-1 try 1 of x waits: the facts file does not hold the facts of its reply"]
    assert_true(rig.world.log.lines() == lines)

    rig.world.facts.set_failing(False)
    rig.world.link.answer(first^)
    _beat(heartbeater)
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 1)
    var beats = rig.world.link.beats()
    assert_equal(beats[0].facts_generation.value(), 3)
    # The failed write reported nothing new.
    assert_equal(beats[1].facts_generation.value(), 3)
    assert_equal(beats[2].facts_generation.value(), 4)


# Proves an `abort` is acted on even when the facts of its reply cannot be written: it starts nothing that reads the file, and
# it is the operator's way to stop what runs. Catches an abort held back by a facts file that cannot be written.
def test_an_abort_is_acted_on_though_its_facts_cannot_be_written() raises:
    var rig = _keeping("host_facts_abort")
    rig.install([recorded("x", "1.0")])
    rig.world.facts.set_failing(True)
    var heartbeater = rig.heartbeater()
    var answer = _sent([Feature.FACTS_V1], 4)
    answer.order = Optional[Order](abort_of("a-1", "x"))
    rig.world.link.answer(answer^)
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 1)
    for line in rig.world.log.lines():
        assert_false("waits" in line)


# Proves a reply with no facts leaves the order of a reply as it was: started, with nothing written, from a coordinator that
# advertises `facts-v1` as from one that does not. Catches an order held back, or facts made up, when the reply carries none.
def test_a_reply_without_facts_has_its_order_started() raises:
    var rig = _keeping("host_facts_absent")
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    rig.world.link.answer(reply_with(update("o-1", 1, "x", "2.0"), Feature.FACTS_V1))
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 1)
    assert_equal(len(rig.world.facts.applied()), 0)


# Proves a reply's `facts-v1` is a feature the daemon knows by its name, though it is not among those every daemon announces,
# and every feature a daemon may announce fits the wire's limit. Catches a feature read from a name it does not have.
def test_the_facts_feature_reads_back_from_its_name_and_is_not_always_announced() raises:
    assert_equal(String(Feature.FACTS_V1.as_str()), "facts-v1")
    var read = Feature.parse("facts-v1")
    assert_true(read and read.value() == Feature.FACTS_V1)
    for known in ANNOUNCED():
        assert_true(known != Feature.FACTS_V1)
    assert_true(len(ANNOUNCED()) + 2 <= MAX_FEATURES)


# Proves the generation counts toward the heartbeat's bound: the JSON the bound measures has it once the file holds facts, and
# has no key for it before. Catches a generation left out of what the bound measures.
def test_the_generation_is_in_the_json_the_bound_measures() raises:
    var rig = _keeping("host_facts_bound")
    var heartbeater = rig.heartbeater()
    rig.world.link.answer(_sent([Feature.FACTS_V1], 9))
    _beat(heartbeater)
    _beat(heartbeater)
    var beats = rig.world.link.beats()
    assert_false('"facts_generation"' in beats[0].to_json())
    assert_true('"facts_generation":9' in beats[1].to_json())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
