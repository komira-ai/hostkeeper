# =============================================================================
# test_alerts_journal.mojo -- the journal of the alerts of hosts (journal.mojo): an `alert_raised` record when an alert of a host is
# first observed and not again while it stands, an `alert_cleared` record when it ends, a new episode when it comes back, and nothing when
# a log could not be read or written.
# =============================================================================
#
# Ports ten of the eleven tests of crates/hostkeeper-coordinator/src/alerts_journal_tests.rs: `an_alert_of_a_host_is_raised_once_while_it_stands`,
# `the_raising_of_a_fault_says_its_component_severity_boot_and_first_record`, `an_alert_that_ends_is_cleared_once_and_the_end_is_logged`,
# `an_alert_that_comes_back_is_raised_again_as_a_new_episode`, `each_alert_has_its_own_raising_and_its_own_end`,
# `an_alert_that_names_no_host_is_not_journaled`, `a_host_only_an_alert_names_is_journaled_from_its_own_log`,
# `nothing_is_written_when_a_log_could_not_be_read`, `a_record_that_could_not_be_written_is_tried_again` and
# `the_kind_of_a_raising_is_the_words_before_the_first_colon`.
#
# Not ported here: `the_observation_of_the_alerts_writes_the_journal`, which drives heartbeats, `list_alerts` and `observe_alerts`: it is
# in test_alerts_observe.mojo and test_alerts_observe_more.mojo (the observation calls `journal_alerts` after it finds the alerts).
#
# Differences: no sink captures the log lines (komira's log has none), so the info line `alert=cleared` is not read back; the tests
# that read it assert the records instead, and that the end is written once (the line is logged where the record is written, which
# `journal_alerts` reaches only when `write_own_records` succeeded, as `a_record_that_could_not_be_written_is_tried_again` shows
# through the records). The raising is journaled through `World` (testing_world.mojo).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import HostHealth
from hostkeeper_proto.operator import AlertSeverity

from hostkeeper_coordinator_alerts.alerts import Alert, Observed, Said, Subject
from hostkeeper_coordinator_alerts.hardware_log import HardwareLog
from hostkeeper_coordinator_alerts.hardware_record import NO_LIMIT, Query, Record
from hostkeeper_coordinator_alerts.journal import journal_alerts, key_of, token_of
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.log_alerts import HealthFacts
from hostkeeper_coordinator_alerts.log_records import CODE_ALERT_CLEARED, CODE_ALERT_RAISED, digest_id
from hostkeeper_coordinator_alerts.testing_alerts import one_record, health_in, host
from hostkeeper_coordinator_alerts.testing_world import NOW, World
from hostkeeper_coordinator_groups.testing import FakeEnrolled


def _halt_of(host: String, first_unix: UInt64) -> Observed:
    """A halt of kbf that `host` reported, as an observation finds it, first observed at `first_unix`."""
    var said = Said()
    return Observed(Alert(Subject.of(Kind.HALT, service="kbf", host=host, version="2.0"), "kbf is halted", said^), first_unix)


def _fault_of_d1(first_unix: UInt64, events: List[String]) -> Observed:
    """A fault of `d1`'s memory, as the derivation from the log finds it, anchored at `sel:1`."""
    var said = Said()
    said.severity = Optional[AlertSeverity](AlertSeverity(AlertSeverity.ALERT_SEVERITY_WARNING))
    said.events = events.copy()
    said.component = "memory"
    return Observed(
        Alert(Subject.of(Kind.HARDWARE_FAULT, host="d1", finding="ecc/DIMM D1"), "d1: Uncorrectable ECC error", said^),
        first_unix,
    )


def _events(*ids: String) -> List[String]:
    var out = List[String]()
    for id in ids:
        out.append(id)
    return out^


def _journal(world: World, heard: List[String], observed: List[Observed]) raises:
    """The journal of `observed`, over the facts the coordinator reads now of the hosts `heard`."""
    journal_alerts(world.rig.c.core, FakeEnrolled(), world.log, observed, world.facts(heard))


def _these(*items: Observed) -> List[Observed]:
    var out = List[Observed]()
    for item in items:
        out.append(item.copy())
    return out^


def _names(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item)
    return out^


def _records_of(world: World, name: String) raises -> List[Record]:
    """The records of `name`'s log, oldest first."""
    var read = world.log.page(Query.of_limit(NO_LIMIT))
    var mine = List[Record]()
    for i in range(len(read)):
        if read[i].host_id == name:
            mine.append(read[i].copy())
    mine.reverse()
    return mine^


def _codes(records: List[Record]) -> List[String]:
    var out = List[String]()
    for i in range(len(records)):
        out.append(records[i].code.copy())
    return out^


# Proves: an alert that names a heard host is raised in its log once: a record of the coordinator's, `alert_raised`, asserted, with the
# alert's severity, the component `host` for an alert of no records, `<kind token>: <message>`, the line `alert <key>` that tells the
# alert, the second it was first observed and the time now; a later observation of the same alert, even with another first-observed
# time (another coordinator's), writes nothing.
# Catches: an alert raised at every observation (the log would grow by one record every 15 seconds), one raised under a time that
# changes, and a record that does not say which alert it raised.
def test_an_alert_of_a_host_is_raised_once_while_it_stands() raises:
    var world = World()
    var halt = _halt_of("d1", NOW - 50)
    _journal(world, _names("d1"), _these(halt))
    var key = key_of(halt.alert)
    var raised = _records_of(world, "d1")
    var want = Record()
    want.host_id = "d1"
    var parts = List[String]()
    parts.append(key.copy())
    parts.append(String(NOW - 50))
    want.event_id = digest_id("alert_raised", parts)
    want.time_unix = NOW - 50
    want.observed_unix = NOW
    want.component = "host"
    want.severity = "critical"
    want.state = "asserted"
    want.source = "coordinator"
    want.code = String(CODE_ALERT_RAISED)
    want.message = "halt: kbf is halted"
    want.raw = "alert " + key
    assert_equal(raised, one_record(want^))
    assert_equal(raised[0].raw.byte_length(), "alert ".byte_length() + "key:".byte_length() + 32)
    world.unix(NOW + 15)
    _journal(world, _names("d1"), _these(_halt_of("d1", NOW - 35)))
    _journal(world, _names("d1"), _these(_halt_of("d1", NOW + 15)))
    assert_equal(_records_of(world, "d1"), raised)


# Proves: the raising of an alert with records names their first as its episode, takes the component and the severity the alert carries
# and the boot the host's last health says, and cuts a long message to the 120 bytes of a record.
# Catches: a hardware fault raised under the wrong component or at the kind's severity, an episode that moves with the clock, a boot
# lost, and a message over the bound.
def test_the_raising_of_a_fault_says_its_component_severity_boot_and_first_record() raises:
    var world = World()
    world.reports.note(host("d1"), health_in("b7"))
    var fault = _fault_of_d1(NOW - 5, _events("sel:1", "sel:2"))
    fault.alert.message = "d1: " + String("\u00e9") * 100
    _journal(world, _names("d1"), _these(fault))
    var records = _records_of(world, "d1")
    assert_equal(len(records), 1)
    var raised = records[0].copy()
    var parts = List[String]()
    parts.append(key_of(fault.alert))
    parts.append("sel:1")
    assert_equal(raised.event_id, digest_id("alert_raised", parts))
    assert_equal(raised.component, "memory")
    assert_equal(raised.severity, "warning")
    assert_equal(raised.boot_id, "b7")
    assert_equal(raised.time_unix, NOW - 5)
    assert_true(raised.message.startswith("hardware_fault: d1: \u00e9"))
    assert_true(raised.message.byte_length() <= 120)


# Proves: an alert that is no longer found ends in the log: an `alert_cleared` record about its raising, deasserted, at info, with the
# time now and the same line; a later observation writes nothing more.
# Catches: an alert that never ends in the log, and one that ends at every observation.
def test_an_alert_that_ends_is_cleared_once_and_the_end_is_logged() raises:
    var world = World()
    var halt = _halt_of("d1", NOW)
    _journal(world, _names("d1"), _these(halt))
    var raised = _records_of(world, "d1")
    world.unix(NOW + 60)
    _journal(world, _names("d1"), List[Observed]())
    var after = _records_of(world, "d1")
    assert_equal(len(after), 2)
    assert_equal(after[0], raised[0])
    var want = Record()
    want.host_id = "d1"
    var parts = List[String]()
    parts.append(after[0].event_id.copy())
    want.event_id = digest_id("alert_cleared", parts)
    want.time_unix = NOW + 60
    want.observed_unix = NOW + 60
    want.component = "host"
    want.severity = "info"
    want.state = "deasserted"
    want.source = "coordinator"
    want.code = String(CODE_ALERT_CLEARED)
    want.message = "halt: ended"
    want.raw = after[0].raw.copy()
    want.about = after[0].event_id.copy()
    assert_equal(after[1], want)
    world.unix(NOW + 75)
    _journal(world, _names("d1"), List[Observed]())
    assert_equal(_records_of(world, "d1"), after)


# Proves: an alert that ends and comes back is a new episode: its second raising is a record of its own (under another first record),
# after the clearing of the first, and the log lists raised, cleared, raised; the first raising stays ended.
# Catches: a returning alert that stays unwritten because its first raising is in the log, and a second episode that reuses the first
# one's id (the log would keep the first record and drop the second).
def test_an_alert_that_comes_back_is_raised_again_as_a_new_episode() raises:
    var world = World()
    _journal(world, _names("d1"), _these(_fault_of_d1(NOW, _events("sel:1"))))
    world.unix(NOW + 30)
    _journal(world, _names("d1"), List[Observed]())
    world.unix(NOW + 60)
    _journal(world, _names("d1"), _these(_fault_of_d1(NOW + 60, _events("sel:2"))))
    var records = _records_of(world, "d1")
    assert_equal(_codes(records), [String(CODE_ALERT_RAISED), String(CODE_ALERT_CLEARED), String(CODE_ALERT_RAISED)])
    assert_true(records[0].event_id != records[2].event_id)
    assert_equal(records[0].raw, records[2].raw)
    assert_equal(records[1].about, records[0].event_id)
    world.unix(NOW + 90)
    _journal(world, _names("d1"), _these(_fault_of_d1(NOW + 60, _events("sel:2"))))
    assert_equal(_records_of(world, "d1"), records)


# Proves: two alerts of one host are two raisings, each cleared when its own alert ends, and the alert of another host is journaled in
# that host's log alone.
# Catches: two findings of one kind sharing a raising, and one alert's end clearing another's.
def test_each_alert_has_its_own_raising_and_its_own_end() raises:
    var world = World()
    var first = _fault_of_d1(NOW, _events("sel:1"))
    var second = _fault_of_d1(NOW, _events("sel:2"))
    second.alert.subject.finding = "ecc/DIMM D2"
    var other = _halt_of("d2", NOW)
    _journal(world, _names("d1", "d2"), _these(first, second, other))
    assert_equal(len(_records_of(world, "d1")), 2)
    assert_equal(len(_records_of(world, "d2")), 1)
    world.unix(NOW + 15)
    _journal(world, _names("d1", "d2"), _these(second, other))
    var d1 = _records_of(world, "d1")
    assert_equal(len(d1), 3)
    assert_equal(d1[2].code, CODE_ALERT_CLEARED)
    assert_equal(d1[2].raw, "alert " + key_of(first.alert))
    assert_equal(len(_records_of(world, "d2")), 1)


# Proves: an alert that names no host, or a name that is no host id, is journaled nowhere.
# Catches: a halt of an operator (no host) written to a log of no host, and a name that is no node id taken for one.
def test_an_alert_that_names_no_host_is_not_journaled() raises:
    var world = World()
    _journal(world, List[String](), _these(_halt_of("", NOW), _halt_of("Not A Host", NOW)))
    assert_equal(len(world.log.page(Query.of_limit(10))), 0)


# Proves: a host an alert names but the coordinator has not heard is journaled too: its log is read for the observation and the raising
# is written in it, once however often the alert is observed; when that log cannot be read nothing is written for it, and the next
# observation does.
# Catches: a halt of a host that never beat that is raised nowhere or at every observation, and a log that fails to read taking the
# journal down.
def test_a_host_only_an_alert_names_is_journaled_from_its_own_log() raises:
    var world = World()
    var facts = HealthFacts()
    facts.read = True
    world.log.fail_reads(True)
    journal_alerts(world.rig.c.core, FakeEnrolled(), world.log, _these(_halt_of("d9", NOW)), facts)
    world.log.fail_reads(False)
    assert_equal(len(_records_of(world, "d9")), 0)
    journal_alerts(world.rig.c.core, FakeEnrolled(), world.log, _these(_halt_of("d9", NOW)), facts)
    var raised = _records_of(world, "d9")
    assert_equal(len(raised), 1)
    assert_equal(raised[0].code, CODE_ALERT_RAISED)
    journal_alerts(world.rig.c.core, FakeEnrolled(), world.log, _these(_halt_of("d9", NOW + 15)), facts)
    assert_equal(_records_of(world, "d9"), raised)


# Proves: nothing is written when the facts say a log was not read (the alerts were derived from less than the logs hold): not the
# raising of an alert, and not the end of one that stands; and when the coordinator reads every log again the journal goes on from what
# the logs hold.
# Catches: an alert cleared because its host's log could not be read, which would write a false end and raise it again at the next
# observation.
def test_nothing_is_written_when_a_log_could_not_be_read() raises:
    var world = World()
    _journal(world, _names("d1"), _these(_halt_of("d1", NOW)))
    var standing = _records_of(world, "d1")
    assert_equal(len(standing), 1)

    world.log.fail_reads(True)
    var facts = world.facts(_names("d1"))
    assert_false(facts.read)
    journal_alerts(world.rig.c.core, FakeEnrolled(), world.log, _these(_halt_of("d1", NOW), _halt_of("d2", NOW)), facts)
    journal_alerts(world.rig.c.core, FakeEnrolled(), world.log, List[Observed](), facts)
    world.log.fail_reads(False)
    assert_equal(_records_of(world, "d1"), standing)
    assert_equal(len(_records_of(world, "d2")), 0)

    var healed = world.facts(_names("d1"))
    assert_true(healed.read)
    journal_alerts(world.rig.c.core, FakeEnrolled(), world.log, List[Observed](), healed)
    assert_equal(len(_records_of(world, "d1")), 2)


# Proves: a log that cannot be written leaves the journal as it was: the raising is tried again at the next observation and written
# then, and the end of an alert is not written until the log takes it.
# Catches: a raising lost for good when the first write failed, and an end counted as written at every try.
def test_a_record_that_could_not_be_written_is_tried_again() raises:
    var world = World()
    world.log.fail_writes(True)
    _journal(world, _names("d1"), _these(_halt_of("d1", NOW)))
    assert_equal(len(_records_of(world, "d1")), 0)
    world.log.fail_writes(False)
    _journal(world, _names("d1"), _these(_halt_of("d1", NOW)))
    assert_equal(len(_records_of(world, "d1")), 1)

    world.log.fail_writes(True)
    _journal(world, _names("d1"), List[Observed]())
    _journal(world, _names("d1"), List[Observed]())
    assert_equal(len(_records_of(world, "d1")), 1)
    world.log.fail_writes(False)
    _journal(world, _names("d1"), List[Observed]())
    assert_equal(len(_records_of(world, "d1")), 2)


# Proves: the kind of a raised alert is read back from its record's message (the words before the first `: `), whole when the message
# has no `: `.
# Catches: a kind token that takes the message's own colons.
def test_the_kind_of_a_raising_is_the_words_before_the_first_colon() raises:
    var with_message = Record()
    with_message.message = "silent_host: d1: not heard: for 400 s"
    assert_equal(token_of(with_message), "silent_host")
    with_message.message = "halt"
    assert_equal(token_of(with_message), "halt")
    with_message.message = ""
    assert_equal(token_of(with_message), "")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
