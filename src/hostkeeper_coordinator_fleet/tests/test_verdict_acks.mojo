# =============================================================================
# test_verdict_acks.mojo -- the verdicts an agent that asks is acknowledged (verdict_acks.mojo).
# =============================================================================
#
# The coordinator-side tests of the acknowledgements of crates/hostkeeper-coordinator/src/verdict_file.rs and service.rs: what
# `fill` gives an entry that carries no verdict (the standing one), which verdicts a heartbeat supersedes, and what
# `acknowledge` answers once the file is written. The file itself (its store, its failures, its copy) is tested in the store
# package (test_verdict_store.mojo). New tests: the Rust's are the rig tests of a coordinator over a verdicts file, whose
# behaviour is asserted here at the functions and, for the heartbeat that supersedes a verdict, through the coordinator.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import (
    Heartbeat,
    HostId,
    OrderId,
    Outcome,
    ServiceBeat,
    UpdateResult,
    VERDICT_ACKS_FEATURE,
)

from hostkeeper_coordinator_store.fake import Fake, store_failure
from hostkeeper_coordinator_store.verdict_store import Heard, ServiceCounted, VerdictFile
from hostkeeper_coordinator_store.verdicts import Held as VerdictsHeld

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.testing import beat, id, version

from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.testing import (
    DB,
    WEB,
    ask,
    beat_of,
    kbf_rig,
    new_daemon,
    runs,
    set_native,
    web_rig,
)
from hostkeeper_coordinator_fleet.verdict_acks import Wanted, acknowledge, asks, fill, stands_for_nothing_of, to_proto

comptime STATE: StaticString = '{"version":"2.0","max_updating":{"daemon":2},"min_up":{"storage":0,"frontend":0}}'
comptime LATER: StaticString = '{"version":"3.0","max_updating":{"daemon":2},"min_up":{"storage":0,"frontend":0}}'


def _verdict(target: String, order: String) raises -> UpdateResult:
    """A failed update to `target` of the order `order`, try 1."""
    var report = UpdateResult(version(target), Outcome.FAILED)
    report.order_id = Optional[OrderId](OrderId(_checked=order))
    report.order_try = Optional[UInt64](1)
    return report^


def _file(fake: Fake) -> VerdictFile[Fake]:
    return VerdictFile[Fake].over(fake.copy(), VerdictsHeld())


def _web(running: String, last: Optional[UpdateResult] = Optional[UpdateResult]()) raises -> Heartbeat:
    """A heartbeat that lists `web` at `running` with `last` as its verdict."""
    var one = runs(String(WEB), running)
    one.last_update = last.copy()
    var services = List[ServiceBeat]()
    services.append(one^)
    return beat_of(new_daemon(), services^)


def _heard(service: String, last: Optional[UpdateResult]) -> List[Heard]:
    var out = List[Heard]()
    out.append(Heard(service.copy(), last.copy(), False))
    return out^


# Proves: an agent asks for acks exactly when it announced the verdict-acks feature.
# Catches: acks answered to an agent whose strict reader refuses the field, or withheld from one that asked.
def test_an_agent_asks_for_acks_when_it_announced_the_feature() raises:
    """An agent asks for acks when it announced the feature."""
    var plain = beat("1.0")
    assert_false(asks(plain))
    plain.agent_features.append(String(VERDICT_ACKS_FEATURE))
    assert_true(asks(plain))


# Proves: an entry that carries no verdict is filled with the verdict standing for the host, and what the heartbeat itself said is
# reported as heard: nothing.
# Catches: a standing verdict not read back to the rules that count it, and the heartbeat's own words lost.
def test_a_standing_verdict_fills_an_entry_that_carries_none() raises:
    """A standing verdict fills an entry that carries none."""
    var fake = Fake()
    var file = _file(fake)
    var host = id("d1")
    file.record(host, _heard(String(WEB), Optional[UpdateResult](_verdict("2.0", "o-1"))), List[ServiceCounted]())
    var heartbeat = _web("1.0")
    var filled = fill(file, Optional[String](), host, heartbeat, List[Wanted]())
    assert_equal(heartbeat.services.value()[0].last_update.value().target.as_str(), "2.0")
    assert_equal(len(filled.heard), 1)
    assert_false(Bool(filled.heard[0].last))
    assert_equal(len(filled.superseded), 0)


# Proves: a standing verdict of an update to a version other than the one the host now runs and the desired version is
# superseded, and not read back; a standing verdict of the version asked for stands.
# Catches: a verdict of an old failure counted against a host that has since reached the desired version.
def test_a_verdict_of_another_version_is_superseded_once_the_host_reached_the_desired_one() raises:
    """A verdict of another version is superseded once the host reached the desired one."""
    var fake = Fake()
    var file = _file(fake)
    var host = id("d1")
    file.record(host, _heard(String(WEB), Optional[UpdateResult](_verdict("2.0", "o-1"))), List[ServiceCounted]())
    var wanted = List[Wanted]()
    wanted.append(Wanted(String(WEB), version("3.0")))
    var reached = _web("3.0")
    var filled = fill(file, Optional[String](), host, reached, wanted)
    assert_equal(len(filled.superseded), 1)
    assert_equal(filled.superseded[0], "web")
    assert_false(Bool(reached.services.value()[0].last_update))
    var behind = _web("1.0")
    var kept = fill(file, Optional[String](), host, behind, wanted)
    assert_equal(len(kept.superseded), 0)
    assert_true(Bool(behind.services.value()[0].last_update))


# Proves: the legacy service's verdict is the top-level one: it is filled from the file when the heartbeat carries none, and what
# the heartbeat said of it is heard under the legacy service's name.
# Catches: the legacy service's verdict filled into a service entry, or left out of what was heard.
def test_the_legacy_service_is_filled_from_its_standing_verdict() raises:
    """The legacy service is filled from its standing verdict."""
    var fake = Fake()
    var file = _file(fake)
    var host = id("d1")
    file.record(host, _heard(String("kbf"), Optional[UpdateResult](_verdict("2.0", "o-2"))), List[ServiceCounted]())
    var top = beat("1.0")
    var filled = fill(file, Optional[String](String("kbf")), host, top, List[Wanted]())
    assert_equal(top.last_update.value().target.as_str(), "2.0")
    assert_equal(len(filled.heard), 1)
    assert_equal(filled.heard[0].service, "kbf")
    var said = beat("1.0")
    said.last_update = Optional[UpdateResult](_verdict("2.5", "o-3"))
    var own = fill(file, Optional[String](String("kbf")), host, said, List[Wanted]())
    assert_equal(own.heard[0].last.value().target.as_str(), "2.5")


# Proves: a verdict of the heartbeat that names its order and try is stored and acknowledged once, however many times it was heard; a
# verdict that names no order is stored for nothing and acknowledged by none.
# Catches: an ack for a verdict the file does not hold, a duplicate ack, and an ack of a verdict with no order to name.
def test_the_acks_are_the_verdicts_that_name_an_order_and_are_stored() raises:
    """The acks are the verdicts that name an order and are stored."""
    var fake = Fake()
    var file = _file(fake)
    var state = FleetState(0, QUIET_START)
    var heard = _heard(String(WEB), Optional[UpdateResult](_verdict("2.0", "o-1")))
    heard.append(Heard(String(WEB), Optional[UpdateResult](_verdict("2.0", "o-1")), False))
    var no_order = UpdateResult(version("2.0"), Outcome.FAILED)
    heard.append(Heard(String(DB), Optional[UpdateResult](no_order^), False))
    var names = List[String]()
    names.append(String(WEB))
    names.append(String(DB))
    var acks = acknowledge(file, state, id("d1"), heard, names)
    assert_equal(len(acks), 1)
    assert_equal(acks[0].service, "web")
    assert_equal(acks[0].order_id.as_str(), "o-1")
    assert_equal(acks[0].order_try, UInt64(1))
    var proto = to_proto(acks)
    assert_equal(len(proto), 1)
    assert_equal(proto[0].service, "web")
    assert_equal(proto[0].order_id, "o-1")
    assert_equal(proto[0].order_try, UInt64(1))


# Proves: when the verdicts cannot be written nothing is acknowledged, and the heartbeat is still answered.
# Catches: an ack of a verdict the file does not hold, which would have the agent stop sending it.
def test_a_verdict_that_cannot_be_written_is_not_acknowledged() raises:
    """A verdict that cannot be written is not acknowledged."""
    var fake = Fake()
    var file = _file(fake)
    var state = FleetState(0, QUIET_START)
    fake.refuse(store_failure())
    var names = List[String]()
    names.append(String(WEB))
    var acks = acknowledge(file, state, id("d1"), _heard(String(WEB), Optional[UpdateResult](_verdict("2.0", "o-1"))), names)
    assert_equal(len(acks), 0)
    fake.heal()
    assert_equal(len(acknowledge(file, state, id("d1"), _heard(String(WEB), Optional[UpdateResult](_verdict("2.0", "o-1"))), names)), 1)


# Proves: what a heartbeat says of a verdict is flagged when it is a clear-record's, and not otherwise.
# Catches: a clear-record's verdict stored as the failure it clears.
def test_a_verdict_that_clears_the_record_is_flagged() raises:
    """A verdict that clears the record is flagged."""
    var plain = stands_for_nothing_of(String(WEB), Optional[UpdateResult](_verdict("2.0", "o-1")))
    assert_false(plain.stands_for_nothing)
    assert_false(stands_for_nothing_of(String(WEB), Optional[UpdateResult]()).stands_for_nothing)


# Proves: a heartbeat of an agent that asks, from a host that reached the desired version, ends the standing verdict of an
# update to another one; the host's next heartbeat finds none.
# Catches: an old failure that stands for ever against a host that recovered.
def test_a_host_that_reached_the_desired_version_forgets_its_old_failure() raises:
    """A host that reached the desired version forgets its old failure."""
    var rig = web_rig()
    set_native(rig, String(WEB), String(STATE))
    var failing = _web("1.0", Optional[UpdateResult](_verdict("2.0", "o-1")))
    failing.agent_features.append(String(VERDICT_ACKS_FEATURE))
    _ = ask(rig, "d1", "daemon", failing^)
    assert_true(Bool(rig.core.verdicts.standing(String(WEB), id("d1"))))
    set_native(rig, String(WEB), String(LATER))
    var reached = _web("3.0")
    reached.agent_features.append(String(VERDICT_ACKS_FEATURE))
    _ = ask(rig, "d1", "daemon", reached^)
    assert_false(Bool(rig.core.verdicts.standing(String(WEB), id("d1"))))


# Proves: the legacy service of a coordinator, whose beat is the top level, has its verdict stored and acknowledged like a
# service's: the agent that asks is not sent the verdict again.
# Catches: a legacy service's verdict dropped from what is stored.
def test_the_legacy_services_verdict_is_stored_for_an_agent_that_asks() raises:
    """The legacy service's verdict is stored for an agent that asks."""
    var rig = kbf_rig()
    var top = beat("1.0")
    top.agent_features.append(String(VERDICT_ACKS_FEATURE))
    top.last_update = Optional[UpdateResult](_verdict("2.0", "o-9"))
    _ = ask(rig, "d1", "daemon", top^)
    assert_true(Bool(rig.core.verdicts.standing(String("kbf"), id("d1"))))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
