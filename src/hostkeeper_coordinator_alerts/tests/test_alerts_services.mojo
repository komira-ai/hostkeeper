# =============================================================================
# test_alerts_services.mojo -- the alerts of the hosts' services: `service_unhealthy` from when each service became unhealthy and
# `service_crash_loop` from its restarts (service_alerts.mojo).
# =============================================================================
#
# Ports the six tests of crates/hostkeeper-coordinator/src/alerts_services_tests.rs: `a_service_unhealthy_for_the_threshold_is_a_warning_that_says_why`,
# `a_service_unhealthy_for_30_minutes_is_critical`, `only_a_service_unhealthy_now_and_not_updating_is_counted`,
# `a_host_in_its_maintenance_turn_raises_no_service_unhealthy`, `an_outage_of_half_a_group_is_one_alert_of_the_group` and
# `more_restarts_than_the_threshold_in_10_minutes_are_a_critical_crash_loop`. Every one is ported.
#
# Not ported: `service_health_tests.rs::alerts_list_raises_an_outage_of_a_group_once`, which drives the whole coordinator (heartbeats,
# the seconds store and `Alerts.List`): ported in test_alerts_service_health.mojo.
#
# Differences: the Rust reaches the derivation through the whole `derive`; these call the services' derivation and sort it by subject
# (`derived_with`, testing_alerts.mojo).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.maintenance_runs import Step
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ordered import OrderedMap

from hostkeeper_coordinator_groups.service_health import ServiceSaid, Services

from hostkeeper_proto.agent import Health
from hostkeeper_proto.host_health import ServiceRestarts
from hostkeeper_proto.operator import AlertSeverity

from hostkeeper_coordinator_alerts.alerts import Alert, Said, Subject
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.log_alerts import HealthFacts
from hostkeeper_coordinator_alerts.service_alerts import CRITICAL_AFTER_SECS, GROUP_OUTAGE_HOSTS
from hostkeeper_coordinator_alerts.testing_alerts import (
    one_alert,
    UNIX,
    critical,
    derived_with,
    messages,
    said_with,
    turn,
    warning,
)
from hostkeeper_coordinator_alerts.thresholds import Thresholds

comptime AGENT = "js-agent"
"""The service the hosts run."""


def _said(health: Int) -> ServiceSaid:
    """A service that is `health`, with no reason, body or restarts, and not updating."""
    return ServiceSaid(health, Optional[String](), Optional[String](), Optional[ServiceRestarts](), False)


def _not_placeable() -> ServiceSaid:
    """The job agent unhealthy as the incident's was: its health URL answered `503 not placeable`."""
    return ServiceSaid(
        Health.HEALTH_UNHEALTHY,
        Optional[String]("health_url_status"),
        Optional[String]("503 not placeable: memory short"),
        Optional[ServiceRestarts](),
        False,
    )


def _restarting(recent: UInt32, count: UInt32, last_result: String, exit_status: Optional[Int32]) -> ServiceSaid:
    """A service whose units restarted `recent` times in the last 10 minutes, `count` in all."""
    return ServiceSaid(
        Health.HEALTH_UNHEALTHY,
        Optional[String](),
        Optional[String](),
        Optional[ServiceRestarts](ServiceRestarts(count, recent, last_result.copy(), exit_status)),
        False,
    )


struct _Heard(Movable):
    """What the hosts said of `AGENT`: each host, its word, and the second it became unhealthy (none when the store holds none)."""

    var facts: HealthFacts

    def __init__(out self):
        self.facts = HealthFacts()
        self.facts.read = True

    def host(mut self, name: String, word: ServiceSaid, since: Optional[UInt64]) -> None:
        """`name` said `word` of `AGENT`, unhealthy since `since`."""
        var services = Services()
        _ = services.insert(String(AGENT), word.copy())
        _ = self.facts.services.insert(name, services^)
        if since:
            var held = OrderedMap[UInt64]()
            _ = held.insert(String(AGENT), since.value())
            _ = self.facts.unhealthy_since.insert(name, held^)

    def in_group(mut self, name: String, group: String):
        """`name` is in the group `group`."""
        _ = self.facts.groups.insert(name, group.copy())


def _derived(heard: _Heard) raises -> List[Alert]:
    return derived_with(OpsState(), heard.facts, Thresholds())


def _on(kind: Kind, name: String) -> Subject:
    """The subject of an alert of `kind` about `AGENT` on `name`."""
    return Subject.of(kind, service=String(AGENT), host=name)


def _since(secs: UInt64) -> Optional[UInt64]:
    return Optional[UInt64](UNIX - secs)


def _is_severity(found: Optional[AlertSeverity], want: AlertSeverity) -> Bool:
    return Bool(found) and found.value().number() == want.number()


# Proves: a service unhealthy for exactly `--alert-unhealthy-secs` (600 s by default) is one `service_unhealthy` alert of its host and
# service, a warning whose message says for how long, the observer's reason and the health URL's reply; one second less raises nothing.
# Catches: an alert raised on the first unhealthy beat (every restart of a service would page), a threshold compared with `>` that
# waits one observation more, and a message that drops the reply that says why the job agent is not placeable.
def test_a_service_unhealthy_for_the_threshold_is_a_warning_that_says_why() raises:
    var heard = _Heard()
    heard.host("d1", _not_placeable(), _since(600))
    var want = Alert(
        _on(Kind.SERVICE_UNHEALTHY, "d1"),
        'd1: js-agent has been unhealthy for 10 minutes (health_url_status): "503 not placeable: memory short"',
        said_with(Optional[AlertSeverity](warning())),
    )
    assert_equal(_derived(heard), one_alert(want^))
    var early = _Heard()
    early.host("d1", _not_placeable(), _since(599))
    assert_equal(len(_derived(early)), 0)


# Proves: a service unhealthy for 30 minutes is critical, and for one second less a warning; one unhealthy for a minute with no reason
# and no body says only for how long.
# Catches: a severity that never rises, one that rises early, and a message with an empty reason's parentheses.
def test_a_service_unhealthy_for_30_minutes_is_critical() raises:
    var at_bound = _Heard()
    at_bound.host("d1", _not_placeable(), _since(CRITICAL_AFTER_SECS))
    var alerts = _derived(at_bound)
    assert_equal(len(alerts), 1)
    assert_true(_is_severity(alerts[0].said.severity, critical()))
    var before = _Heard()
    before.host("d1", _not_placeable(), _since(CRITICAL_AFTER_SECS - 1))
    var warned = _derived(before)
    assert_equal(len(warned), 1)
    assert_true(_is_severity(warned[0].said.severity, warning()))

    var quick = Thresholds()
    quick.unhealthy_secs = 60
    var bare = _Heard()
    bare.host("d1", _said(Health.HEALTH_UNHEALTHY), _since(61))
    assert_equal(messages(derived_with(OpsState(), bare.facts, quick)), ["d1: js-agent has been unhealthy for 1 minute"])


# Proves: nothing is raised for a service the store holds a second of but whose last word is healthy, absent or not given, or that is
# updating; nor for an unhealthy service the store holds no second of.
# Catches: an alert that outlives the service's recovery until the store catches up, an update's own window raised as an outage, and an
# alert with no start to count from.
def test_only_a_service_unhealthy_now_and_not_updating_is_counted() raises:
    var words = List[ServiceSaid]()
    words.append(_said(Health.HEALTH_HEALTHY))
    words.append(_said(Health.HEALTH_ABSENT))
    words.append(_said(Health.HEALTH_UNSPECIFIED))
    var moving = _not_placeable()
    moving.moving = True
    words.append(moving^)
    for i in range(len(words)):
        var heard = _Heard()
        heard.host("d1", words[i], _since(3_600))
        assert_equal(len(_derived(heard)), 0, String(i))
    var unstamped = _Heard()
    unstamped.host("d1", _not_placeable(), Optional[UInt64]())
    assert_equal(len(_derived(unstamped)), 0)


# Proves: a host in its turn of a maintenance run (draining, a repair cordon's stop included) raises no `service_unhealthy`, and one
# whose turn is done, or another host, does; a crash loop is raised in a turn all the same.
# Catches: a drained job agent's planned unhealth paged as an outage, and a suppression that leaks to the hosts of the run that are not
# in their turn.
def test_a_host_in_its_maintenance_turn_raises_no_service_unhealthy() raises:
    var heard = _Heard()
    heard.host("d1", _not_placeable(), _since(900))
    heard.host("d2", _not_placeable(), _since(900))
    var draining = derived_with(turn("d1", Step.DRAINING), heard.facts, Thresholds())
    assert_equal(len(draining), 1)
    assert_true(draining[0].subject == _on(Kind.SERVICE_UNHEALTHY, "d2"))
    var done = derived_with(turn("d1", Step.DONE), heard.facts, Thresholds())
    assert_equal(len(done), 2)
    assert_true(done[0].subject == _on(Kind.SERVICE_UNHEALTHY, "d1"))
    assert_true(done[1].subject == _on(Kind.SERVICE_UNHEALTHY, "d2"))
    var looping = _Heard()
    looping.host("d1", _restarting(6, 6, "", Optional[Int32]()), Optional[UInt64]())
    var found = derived_with(turn("d1", Step.DRAINING), looping.facts, Thresholds())
    assert_equal(len(found), 1)
    assert_true(found[0].subject == _on(Kind.SERVICE_CRASH_LOOP, "d1"))


def _group(count: Int, of: Int) -> _Heard:
    """`of` hosts `w0`... of the group `web`, `count` of them unhealthy (the first 30 minutes, the others 11 minutes), and `x1`
    unhealthy in no group."""
    var heard = _Heard()
    for n in range(of):
        var name = "w" + String(n)
        var word = _not_placeable() if n < count else _said(Health.HEALTH_HEALTHY)
        var since = Optional[UInt64]()
        if n < count:
            since = _since(UInt64(1_800 if n == 0 else 700))
        heard.host(name, word, since)
        heard.in_group(name, "web")
    heard.host("x1", _not_placeable(), _since(700))
    return heard^


# Proves: when 3 hosts of a group, half or more of those of the group that run the service, are unhealthy past the threshold, one alert
# of the group stands in place of theirs, naming the count, critical when any of them is; 2 such hosts, or 3 of 7, are raised one by
# one; hosts in no group are counted together.
# Catches: a lease-server outage that floods the console with one alert per job agent, a group alert raised for a few bad hosts of a
# large group, and two groups' hosts counted together.
def test_an_outage_of_half_a_group_is_one_alert_of_the_group() raises:
    var alerts = _derived(_group(GROUP_OUTAGE_HOSTS, 6))
    assert_equal(len(alerts), 2)
    var group_subject = Subject.of(Kind.SERVICE_UNHEALTHY, service=String(AGENT), group="web")
    assert_true(alerts[0].subject == group_subject)
    assert_equal(
        alerts[0].message,
        'js-agent is unhealthy on 3 of the 6 hosts of web that run it (health_url_status): "503 not placeable: memory short"',
    )
    assert_true(_is_severity(alerts[0].said.severity, critical()))
    assert_true(alerts[1].subject == _on(Kind.SERVICE_UNHEALTHY, "x1"))
    assert_equal(
        alerts[1].message,
        'x1: js-agent has been unhealthy for 11 minutes (health_url_status): "503 not placeable: memory short"',
    )
    assert_true(_is_severity(alerts[1].said.severity, warning()))

    var two = _derived(_group(2, 2))
    assert_equal(len(two), 3)
    assert_true(two[0].subject == _on(Kind.SERVICE_UNHEALTHY, "w0"))
    assert_true(two[1].subject == _on(Kind.SERVICE_UNHEALTHY, "w1"))
    assert_true(two[2].subject == _on(Kind.SERVICE_UNHEALTHY, "x1"))
    assert_equal(len(_derived(_group(3, 7))), 4)

    var nowhere = _Heard()
    nowhere.host("y1", _said(Health.HEALTH_UNHEALTHY), _since(700))
    nowhere.host("y2", _said(Health.HEALTH_UNHEALTHY), _since(700))
    nowhere.host("y3", _said(Health.HEALTH_UNHEALTHY), _since(700))
    var together = _derived(nowhere)
    assert_equal(len(together), 1)
    assert_true(together[0].subject == Subject.of(Kind.SERVICE_UNHEALTHY, service=String(AGENT)))
    assert_equal(together[0].message, "js-agent is unhealthy on 3 of the 3 hosts in no host group that run it")


# Proves: a service whose units restarted more than `--alert-restarts` (5 by default) times in the last 10 minutes is one critical
# `service_crash_loop`, whose message gives the count, the counter, the last result and the exit status it has; 5 restarts raise
# nothing, nor does a service whose manager gives no count; with the threshold at 0 a single restart is a loop.
# Catches: a loop counted from the lifetime counter (a host up for months with a few restarts would page), a threshold compared with
# `>=`, and a message that drops why the unit died.
def test_more_restarts_than_the_threshold_in_10_minutes_are_a_critical_crash_loop() raises:
    var loop = _Heard()
    loop.host("d1", _restarting(6, 89, "exit-code", Optional[Int32](1)), Optional[UInt64]())
    var want = Alert(
        _on(Kind.SERVICE_CRASH_LOOP, "d1"),
        "d1: js-agent restarted 6 times in the last 10 minutes (89 in all; last result exit-code, exit status 1)",
        Said(),
    )
    assert_equal(_derived(loop), one_alert(want^))
    var five = _Heard()
    five.host("d1", _restarting(5, 89, "exit-code", Optional[Int32](1)), Optional[UInt64]())
    assert_equal(len(_derived(five)), 0)
    var uncounted = _Heard()
    uncounted.host("d1", _not_placeable(), Optional[UInt64]())
    assert_equal(len(_derived(uncounted)), 0)

    var any = Thresholds()
    any.restarts = 0
    var once = _Heard()
    once.host("d1", _restarting(1, 1, "", Optional[Int32]()), Optional[UInt64]())
    assert_equal(
        messages(derived_with(OpsState(), once.facts, any)),
        ["d1: js-agent restarted 1 time in the last 10 minutes (1 in all)"],
    )
    var signalled = _Heard()
    signalled.host("d1", _restarting(7, 7, "", Optional[Int32](-1)), Optional[UInt64]())
    assert_equal(
        messages(_derived(signalled)),
        ["d1: js-agent restarted 7 times in the last 10 minutes (7 in all, exit status -1)"],
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
