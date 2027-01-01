# =============================================================================
# test_alerts_failures.mojo -- the alerts of a host's failed update, of a host's own halt and of a host that keeps declining a version
# (failures.mojo), derived from a fleet of the rollout file's service (`kbf`), each with what the host said.
# =============================================================================
#
# Ports the nine tests of crates/hostkeeper-coordinator/src/alerts_failures_tests.rs: `a_failed_update_of_the_desired_version_is_an_alert_with_what_the_host_said`,
# `a_failed_update_clears_when_the_failure_no_longer_stands`, `a_halted_refusal_is_the_hosts_halt_and_no_failed_update`,
# `a_hosts_own_halt_is_an_alert_with_its_reason_and_age`, `the_age_of_a_halt_is_said_in_its_largest_units`,
# `both_kinds_go_out_critical_with_what_the_host_said`, `a_hosts_own_halt_with_no_reason_says_unspecified`,
# `a_service_the_host_no_longer_lists_raises_no_alert` and `a_verify_window_that_ended_deferring_is_an_alert_with_the_last_deferral`.
# Every one is ported.
#
# Not ported: the whole-coordinator tests of `failure_alerts_tests.rs` (a failed canary stops its own roll, the listing of a group's
# failures): test_alerts_failures_listed.mojo's listing tests.
#
# New: `test_a_host_that_declined_three_times_in_a_row_is_a_repeated_deferral` (the rule of `repeated_deferrals`, which the Rust
# tests through the whole coordinator), `test_a_failure_of_a_group_the_host_clears_by_itself_says_so` and
# `test_a_host_that_failed_the_version_of_a_group_says_its_group` (the group's wording of the messages), `test_the_packages_of_a_group_are_read_for_the_group_they_are_wanted_in`.
#
# Differences: the derivation is `of_hosts` (failures.mojo), the part of `derive` that reads the fleet; the alerts are those of a kind, as
# the Rust `of_kind` filters them. The verdict of the verify window is read from its JSON as the daemon sends it.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from json import parse_json_value

from hostkeeper_coordinator_store.host_groups import GroupDesired, HostGroup, HostGroups, Policy
from hostkeeper_coordinator_store.ops_state import Exclusion, OpsState, ServiceOps
from hostkeeper_coordinator_store.ordered import OrderedMap

from hostkeeper_coordinator_fleet.bridge import marks_of
from hostkeeper_coordinator_fleet.fleet_state import FleetState

from hostkeeper_decide.book import Order
from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.host import Node
from hostkeeper_decide.ordered import SMap, pair_key
from hostkeeper_decide.services import Services
from hostkeeper_decide.testing import LEGACY, beat, id, kbf_services, version
from hostkeeper_proto.operator import AlertKind, AlertSeverity
from hostkeeper_wire import (
    Class,
    DeferredReport,
    Health,
    Heartbeat,
    LocalHalt,
    Outcome,
    Phase,
    Platform,
    Token,
    UpdateResult,
    Version,
)

from hostkeeper_coordinator_alerts.alerts import Alert, At, Observed, Said, Subject, alert_proto
from hostkeeper_coordinator_alerts.failures import ago, of_hosts
from hostkeeper_coordinator_alerts.kind import Kind

comptime UNIX: UInt64 = 1_800_000_000
"""The unix time of the coordinator's clock at 0."""


def _node() -> Node:
    """A host noted as heard at 990, that lists kbf."""
    var out = Node("daemon", Platform.LINUX_X86_64, 990)
    out.announced.put(String(LEGACY), Health.HEALTHY)
    return out^


def _fleet_of(beats: List[Tuple[String, Heartbeat]]) raises -> FleetState:
    """A fleet in which each host heartbeated kbf at 990 as `beats` says."""
    var state = FleetState(0, QUIET_START)
    for i in range(len(beats)):
        state.note_node(id(beats[i][0]), _node())
        state.record_named_in(String(LEGACY), id(beats[i][0]), "daemon", beats[i][1].copy(), 990)
    return state^


def _one(host: String, var heartbeat: Heartbeat) raises -> FleetState:
    var list = List[Tuple[String, Heartbeat]]()
    list.append((host.copy(), heartbeat^))
    return _fleet_of(list^)


def _failed(running: String, target: String, reason: String, detail: Optional[String]) raises -> Heartbeat:
    """A host that runs `running` of kbf and failed `target` with `reason`, its try 2, saying `detail`."""
    var heartbeat = beat(running)
    var report = UpdateResult(version(target), Outcome.FAILED)
    report.phase = Optional[Phase](Phase.BEFORE_COMMIT)
    report.class_ = Optional[Class](Class.ENVIRONMENT)
    report.reason = Token.parse(reason)
    report.order_try = Optional[UInt64](UInt64(2))
    report.detail = detail
    heartbeat.last_update = Optional[UpdateResult](report^)
    return heartbeat^


def _halted(generation: UInt64, age_secs: Optional[UInt64]) raises -> Heartbeat:
    """A host that runs 1.0 of kbf and holds a halt of it of its own, of generation `generation`, written `age_secs` ago when it
    says."""
    var heartbeat = beat("1.0")
    heartbeat.local_halt = Optional[LocalHalt](LocalHalt(Token.parse("tainted"), generation, age_secs))
    return heartbeat^


def _wanted(at: Optional[String]) raises -> SMap[Version]:
    var out = SMap[Version]()
    if at:
        out.put(String(LEGACY), version(at.value()))
    return out^


def _of_kind(
    state: FleetState, ops: OpsState, wanted: Optional[String], kind: Kind, groups: HostGroups = HostGroups()
) raises -> List[Alert]:
    """The alerts of `kind` at 1000, kbf wanted at `wanted` (none: no desired version)."""
    var all = of_hosts(state, ops, kbf_services(), groups, _wanted(wanted), At(1_000, UNIX + 1_000))
    var out = List[Alert]()
    for i in range(len(all)):
        if all[i].subject.kind == kind:
            out.append(all[i].copy())
    return out^


def _subject(kind: Kind, host: String, version: String) -> Subject:
    return Subject.of(kind, service=String(LEGACY), host=host, version=version)


def _said(reason: String, detail: String, tries: UInt64, since_unix: UInt64) -> Said:
    var out = Said()
    out.reason = reason.copy()
    out.detail = detail.copy()
    out.tries = tries
    out.since_unix = since_unix
    return out^


comptime RETRY = "; it is not ordered 2.0 again until an operator retries it (Hosts.Retry), holds or excludes it, or another version is set"


# Proves: a host whose last report of kbf is a failure of its desired version is one `failed_update` alert, with the full message, the
# report's reason and detail and its try, and a host that failed with no detail says none; a host that runs the version, or reports
# nothing, raises none.
# Catches: a failed update nobody is told of, or one whose reason the operator must look up host by host.
def test_a_failed_update_of_the_desired_version_is_an_alert_with_what_the_host_said() raises:
    var beats = List[Tuple[String, Heartbeat]]()
    beats.append(("d1", _failed("1.0", "2.0", "config_missing", Optional[String]("there is no tierstore.toml"))))
    beats.append(("d2", _failed("1.0", "2.0", "busy", Optional[String]())))
    beats.append(("d3", beat("2.0")))
    beats.append(("d4", beat("1.0")))
    var state = _fleet_of(beats^)
    var want = List[Alert]()
    want.append(
        Alert(
            _subject(Kind.FAILED_UPDATE, "d1", "2.0"),
            'd1 failed kbf 2.0: config_missing ("there is no tierstore.toml")' + RETRY,
            _said("config_missing", "there is no tierstore.toml", 2, 0),
        )
    )
    want.append(
        Alert(
            _subject(Kind.FAILED_UPDATE, "d2", "2.0"),
            "d2 failed kbf 2.0: busy" + RETRY,
            _said("busy", "", 2, 0),
        )
    )
    assert_equal(_of_kind(state, OpsState(), Optional[String]("2.0"), Kind.FAILED_UPDATE), want)


# Proves: a failed update stops being an alert when it no longer stands: another version is wanted, none is, the host reports a
# success, or an operator excluded the host from the service. A failure that names no reason says `unspecified`.
# Catches: an alert that outlives its failure, or a failure of an old version alerting forever.
def test_a_failed_update_clears_when_the_failure_no_longer_stands() raises:
    var no_reason = _failed("1.0", "2.0", "busy", Optional[String]())
    no_reason.last_update.value().reason = Optional[Token]()
    var state = _one("d1", no_reason^)
    var ops = OpsState()
    var alerts = _of_kind(state, ops, Optional[String]("2.0"), Kind.FAILED_UPDATE)
    assert_equal(len(alerts), 1)
    assert_equal(alerts[0].said.reason, "unspecified")

    assert_equal(len(_of_kind(state, ops, Optional[String]("3.0"), Kind.FAILED_UPDATE)), 0)
    assert_equal(len(_of_kind(state, ops, Optional[String](), Kind.FAILED_UPDATE)), 0)

    var succeeded = beat("2.0")
    succeeded.last_update = Optional[UpdateResult](UpdateResult(version("2.0"), Outcome.SUCCEEDED))
    var reached = _one("d1", succeeded^)
    assert_equal(len(_of_kind(reached, ops, Optional[String]("2.0"), Kind.FAILED_UPDATE)), 0)

    var excluded = OpsState()
    excluded.excluded.append(Exclusion(String(LEGACY), "d1", "host gone"))
    state.fleet.set_marks(marks_of(excluded))
    assert_equal(len(_of_kind(state, excluded, Optional[String]("2.0"), Kind.FAILED_UPDATE)), 0)


# Proves: a `halted` refusal, which a host that holds a halt of its own answers every order with, is no failed update: the host's halt is
# the alert (`host_halt`).
# Catches: one stopped host listed twice, once as a failure it never ran.
def test_a_halted_refusal_is_the_hosts_halt_and_no_failed_update() raises:
    var refused = _halted(3, Optional[UInt64](UInt64(60)))
    var report = UpdateResult(version("2.0"), Outcome.FAILED)
    report.reason = Token.parse("halted")
    refused.last_update = Optional[UpdateResult](report^)
    var state = _one("d1", refused^)
    var ops = OpsState()
    assert_equal(len(_of_kind(state, ops, Optional[String]("2.0"), Kind.FAILED_UPDATE)), 0)
    assert_equal(len(_of_kind(state, ops, Optional[String]("2.0"), Kind.HOST_HALT)), 1)


def _issued(generation: UInt64) -> OpsState:
    """An ops state in which the coordinator issued halt generations of kbf up to `generation`."""
    var ops = OpsState()
    var marks = ServiceOps()
    marks.halt_generation = generation
    _ = ops.services.insert(String(LEGACY), marks^)
    return ops^


# Proves: a host that holds a halt of its own is one `host_halt` alert whether or not the service has a desired version, with the full
# message, the halt's reason, and when the host wrote it (the observation's unix time less the age it reports); one under a generation
# above any the coordinator issued says it is a halt of an earlier coordinator; one that reports no age says none and has no time.
# Catches: a halt a host keeps for hours after its cause is gone, which nobody is told of, or told of with no way to see how old it is.
def test_a_hosts_own_halt_is_an_alert_with_its_reason_and_age() raises:
    var beats = List[Tuple[String, Heartbeat]]()
    beats.append(("d1", _halted(3, Optional[UInt64](UInt64(9 * 3_600 + 120)))))
    beats.append(("d2", _halted(7, Optional[UInt64](UInt64(45)))))
    beats.append(("d3", _halted(1, Optional[UInt64]())))
    beats.append(("d4", beat("1.0")))
    var state = _fleet_of(beats^)
    var end = " it refuses every order of the service until an operator clears the halt (Releases.ClearHalt)"
    var want = List[Alert]()
    want.append(
        Alert(
            _subject(Kind.HOST_HALT, "d1", "1.0"),
            "d1 holds its own halt of kbf (tainted, generation 3, written 9 h 2 min ago):" + end,
            _said("tainted", "", 0, UNIX + 1_000 - (9 * 3_600 + 120)),
        )
    )
    want.append(
        Alert(
            _subject(Kind.HOST_HALT, "d2", "1.0"),
            "d2 holds its own halt of kbf (tainted, generation 7, written 45 s ago); its generation is above any this"
            " coordinator issued, so it is a halt of an earlier coordinator, whose cause may be gone:" + end,
            _said("tainted", "", 0, UNIX + 1_000 - 45),
        )
    )
    want.append(
        Alert(
            _subject(Kind.HOST_HALT, "d3", "1.0"),
            "d3 holds its own halt of kbf (tainted, generation 1):" + end,
            _said("tainted", "", 0, 0),
        )
    )
    assert_equal(_of_kind(state, _issued(5), Optional[String](), Kind.HOST_HALT), want)


# Proves: the age of a host's halt is said in its two largest units, from seconds to days.
# Catches: a nine-hour halt said as 32400 seconds, or an age cut to the wrong unit.
def test_the_age_of_a_halt_is_said_in_its_largest_units() raises:
    var ages = List[UInt64]()
    var said = List[String]()
    ages.append(0)
    said.append("0 s")
    ages.append(59)
    said.append("59 s")
    ages.append(60)
    said.append("1 min")
    ages.append(3_599)
    said.append("59 min")
    ages.append(3_600)
    said.append("1 h 0 min")
    ages.append(86_399)
    said.append("23 h 59 min")
    ages.append(86_400)
    said.append("1 d 0 h")
    ages.append(3 * 86_400 + 5 * 3_600 + 7)
    said.append("3 d 5 h")
    for i in range(len(ages)):
        assert_equal(ago(ages[i]), said[i])
        var state = _one("d1", _halted(1, Optional[UInt64](ages[i])))
        var alerts = _of_kind(state, OpsState(), Optional[String](), Kind.HOST_HALT)
        assert_true(("written " + said[i] + " ago") in alerts[0].message, String(ages[i]) + ": " + alerts[0].message)


# Proves: the three kinds of a host off its desired version are critical and go out with their log tokens, and `Alerts.List` answers
# what the host said in the alert's own fields.
# Catches: a failed update listed as a warning that a pager filters out, or its reason only in the message's text.
def test_both_kinds_go_out_critical_with_what_the_host_said() raises:
    assert_equal(Kind.FAILED_UPDATE.log_token(), "failed_update")
    assert_equal(Kind.HOST_HALT.log_token(), "host_halt")
    var state = _one("d1", _failed("1.0", "2.0", "busy", Optional[String]("held")))
    var found = _of_kind(state, OpsState(), Optional[String]("2.0"), Kind.FAILED_UPDATE)
    var alert = found.pop()
    var listed = alert_proto(Observed(alert^, UNIX + 900))
    assert_equal(listed.kind.number(), AlertKind.ALERT_KIND_FAILED_UPDATE)
    assert_equal(listed.severity.number(), AlertSeverity.ALERT_SEVERITY_CRITICAL)
    assert_equal(listed.host_id, "d1")
    assert_equal(listed.version, "2.0")
    assert_equal(listed.reason, "busy")
    assert_equal(listed.detail, "held")
    assert_equal(listed.tries, 2)
    assert_equal(listed.since_unix, 0)
    assert_equal(listed.first_observed_unix, UNIX + 900)
    assert_equal(Kind.HOST_HALT.proto().number(), AlertKind.ALERT_KIND_HOST_HALT)
    assert_equal(Kind.HOST_HALT.severity().number(), AlertSeverity.ALERT_SEVERITY_CRITICAL)
    assert_equal(Kind.REPEATED_DEFERRAL.log_token(), "repeated_deferral")
    assert_equal(Kind.REPEATED_DEFERRAL.proto().number(), AlertKind.ALERT_KIND_REPEATED_DEFERRAL)
    assert_equal(Kind.REPEATED_DEFERRAL.severity().number(), AlertSeverity.ALERT_SEVERITY_CRITICAL)


# Proves: a host's own halt that names no reason is listed with the reason `unspecified`.
# Catches: a halt with no reason dropped from the alerts, or listed with an empty reason a pager cannot match.
def test_a_hosts_own_halt_with_no_reason_says_unspecified() raises:
    var heartbeat = _halted(0, Optional[UInt64](UInt64(5)))
    heartbeat.local_halt.value().reason = Optional[Token]()
    var state = _one("d1", heartbeat^)
    var alerts = _of_kind(state, OpsState(), Optional[String](), Kind.HOST_HALT)
    assert_equal(len(alerts), 1)
    assert_equal(alerts[0].said.reason, "unspecified")
    assert_equal(
        alerts[0].message,
        "d1 holds its own halt of kbf (unspecified, generation 0, written 5 s ago): it refuses every order of the service until an"
        " operator clears the halt (Releases.ClearHalt)",
    )


# Proves: a host whose last heartbeat no longer lists the service raises neither kind for it, whatever the fleet kept of the service from
# an earlier beat.
# Catches: an alert of a service the host dropped, which nobody can clear.
def test_a_service_the_host_no_longer_lists_raises_no_alert() raises:
    var heartbeat = _failed("1.0", "2.0", "busy", Optional[String]())
    heartbeat.local_halt = _halted(0, Optional[UInt64](UInt64(5))).local_halt.copy()
    var state = _one("d1", heartbeat^)
    var gone = _node()
    gone.announced = SMap[Health]()
    state.note_node(id("d1"), gone^)
    var ops = OpsState()
    assert_equal(len(_of_kind(state, ops, Optional[String]("2.0"), Kind.FAILED_UPDATE)), 0)
    assert_equal(len(_of_kind(state, ops, Optional[String]("2.0"), Kind.HOST_HALT)), 0)


def _reported(detail: String) raises -> Alert:
    """The one `failed_update` alert of a host whose verify window ended deferring, as the daemon's verdict says it (`detail`)."""
    var heartbeat = beat("1.0")
    var verdict = String(
        '{"target": "2.0", "outcome": "failed", "phase": "gate_environment", "class": "environment", "reason": "provider_busy",'
        ' "order_try": 2, "detail": '
    ) + String(_quoted(detail)) + "}"
    heartbeat.last_update = Optional[UpdateResult](UpdateResult.from_json(parse_json_value(verdict), True))
    var alerts = _of_kind(_one("d1", heartbeat^), OpsState(), Optional[String]("2.0"), Kind.FAILED_UPDATE)
    assert_equal(len(alerts), 1)
    return alerts.pop()


def _quoted(text: String) -> String:
    return '"' + text + '"'


# Proves: a host whose verify window ended with the hook still deferring is a `failed_update` alert that names the last deferral's
# reason and quotes the daemon's words (how often it deferred over how long, the last reason and detail), and a detail longer than the
# coordinator keeps is quoted cut to 256 bytes ending in the mark `...`.
# Catches: the farm's alert that said `unspecified` although the hook had said why.
def test_a_verify_window_that_ended_deferring_is_an_alert_with_the_last_deferral() raises:
    var words = String(
        "verify deferred 12 times over 1800 seconds; last reason: provider_busy; last detail: read of /Volumes/build/js.job:"
        " Operation not permitted"
    )
    var alert = _reported(words)
    assert_equal(alert.said.reason, "provider_busy")
    assert_equal(alert.said.detail, words)
    assert_equal(alert.message, 'd1 failed kbf 2.0: provider_busy ("' + words + '")' + RETRY)
    var long = words + "; " + String("z") * 300
    var cut = _reported(long).said.detail
    assert_equal(len(cut.as_bytes()), 256)
    assert_equal(cut, String(long[byte = 0:253]) + "\u2026")


def _group_named(group: String, package: String, wanted: Optional[String]) raises -> HostGroups:
    """One host group `group`, running `package`, wanting `wanted` of it (none: no desired version)."""
    var packages = List[String]()
    packages.append(package.copy())
    var desired = OrderedMap[GroupDesired]()
    if wanted:
        _ = desired.insert(package, GroupDesired(version(wanted.value()), 1, Optional[String](), Optional[Version]()))
    var groups = OrderedMap[HostGroup]()
    _ = groups.insert(group, HostGroup(packages^, Policy(), 1, "test", 0, desired^))
    return HostGroups(groups^)


# Proves: a failure of the version a host group wants of a package, of a reason the host clears by itself, is an alert that names the
# group and says how many failures in a row the host had and that it is ordered again after the group's backoff; the host is read in the
# group of its role alone, and a package no group lists raises nothing.
# Catches: a group's failure told as one only an operator can clear, and a host of another group alerted for a package it is not given.
def test_a_failure_of_a_group_the_host_clears_by_itself_says_so() raises:
    var state = _one("d1", _failed("1.0", "2.0", "busy", Optional[String]()))
    var groups = _group_named("daemon", String(LEGACY), Optional[String]("2.0"))
    var alerts = _of_kind(state, OpsState(), Optional[String](), Kind.FAILED_UPDATE, groups.copy())
    assert_equal(len(alerts), 1)
    assert_equal(
        alerts[0].message,
        "d1 failed kbf 2.0 in host group daemon: busy; the host can clear it by itself (1 in a row): it is ordered 2.0 again"
        " after the group's defer_backoff, longer after each failure",
    )
    var other = _group_named("storage", String(LEGACY), Optional[String]("2.0"))
    assert_equal(len(_of_kind(state, OpsState(), Optional[String](), Kind.FAILED_UPDATE, other^)), 0)


# Proves: a group's package is read in the group it is wanted in: a host of the group that holds its own halt is named with its group.
# Catches: a halt of a group's package worded as one of the rollout file's.
def test_a_host_that_failed_the_version_of_a_group_says_its_group() raises:
    var state = _one("d1", _halted(0, Optional[UInt64]()))
    var groups = _group_named("daemon", String(LEGACY), Optional[String]("2.0"))
    var alerts = _of_kind(state, OpsState(), Optional[String](), Kind.HOST_HALT, groups^)
    assert_equal(len(alerts), 1)
    assert_equal(
        alerts[0].message,
        "d1 holds its own halt of kbf in host group daemon (tainted, generation 0): it refuses every order of the service until"
        " an operator clears the halt (Releases.ClearHalt)",
    )


# Proves: a group that has no desired version of a package raises no failed update for it.
# Catches: a failed update judged against another group's desired version of the package.
def test_the_packages_of_a_group_are_read_for_the_group_they_are_wanted_in() raises:
    var groups = _group_named("daemon", String(LEGACY), Optional[String]())
    var state = _one("d1", _failed("1.0", "2.0", "busy", Optional[String]()))
    assert_equal(len(_of_kind(state, OpsState(), Optional[String](), Kind.FAILED_UPDATE, groups^)), 0)


def _declining(times: Int, reason: String) raises -> FleetState:
    """A fleet in which the host `d1` declined 2.0 of kbf `times` times in a row for `reason`, an order to 2.0 standing at each."""
    var state = FleetState(0, QUIET_START)
    state.note_node(id("d1"), _node())
    for n in range(times):
        var orders = SMap[Order]()
        orders.put(pair_key("d1", String(LEGACY)), Order(version("2.0"), n, Optional[String](), 1))
        state.fleet.set_orders(orders^)
        var heartbeat = beat("1.0")
        heartbeat.deferred = Optional[DeferredReport](
            DeferredReport(version("2.0"), Token.parse(reason).value().copy(), UInt64(0))
        )
        state.record_named_in(String(LEGACY), id("d1"), "daemon", heartbeat^, 990 + n)
    return state^


# Proves: a host that declined the version its group wants three times in a row for one reason, and does not run it, is one critical
# `repeated_deferral` alert that says the reason and how many times; two declines raise nothing, and neither does a host that runs the
# version.
# Catches: a host that keeps declining an update for a reason that will not clear, which nobody is told of, and an alert at the second
# decline that a busy moment would raise.
def test_a_host_that_declined_three_times_in_a_row_is_a_repeated_deferral() raises:
    var ops = OpsState()
    var alerts = _of_kind(_declining(3, "provider_busy"), ops, Optional[String]("2.0"), Kind.REPEATED_DEFERRAL)
    assert_equal(len(alerts), 1)
    assert_equal(alerts[0].said.reason, "provider_busy")
    assert_equal(alerts[0].said.tries, 3)
    assert_true(alerts[0].subject == _subject(Kind.REPEATED_DEFERRAL, "d1", "2.0"))
    assert_equal(
        alerts[0].message,
        "d1 declined kbf 2.0 3 times in a row: provider_busy; it is offered the version again after each wait, longer each time,"
        " and holds no other host or service, but its reason may not clear by itself",
    )
    assert_equal(len(_of_kind(_declining(2, "provider_busy"), ops, Optional[String]("2.0"), Kind.REPEATED_DEFERRAL)), 0)
    var running = _declining(3, "provider_busy")
    running.record_named_in(String(LEGACY), id("d1"), "daemon", beat("2.0"), 995)
    assert_equal(len(_of_kind(running, ops, Optional[String]("2.0"), Kind.REPEATED_DEFERRAL)), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
