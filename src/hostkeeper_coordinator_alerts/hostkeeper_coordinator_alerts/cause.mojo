# =============================================================================
# cause.mojo -- the likely cause of a service alert: the open hardware alert of its host and boot that it is the effect of.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_cause.rs: `link`. A `service_unhealthy` or `service_crash_loop` of a host names, as
# its likely cause, the alerts of its host that are capacity regressed, an unexpected reboot or a critical hardware fault with a record
# of the boot the host is in (or of the boot before it, at most `--alert-cause-window-secs` before this one began), and each such
# cause names the service alerts it is the likely cause of. An alert of a group, which names no host, gets no cause; nor does a host
# whose last health named no boot.
#
# Differences from the Rust: none in what it says; `BTreeMap`s of indices are `OrderedMap`s of lists.
# =============================================================================

from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_proto.operator import AlertSeverity

from hostkeeper_coordinator_alerts.alerts import Alert
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.log_alerts import HealthFacts


def _can_cause(alert: Alert) -> Bool:
    """Whether `alert` is of a kind that can be the likely cause of a service alert."""
    var kind = alert.subject.kind
    if kind == Kind.CAPACITY_REGRESSED or kind == Kind.UNEXPECTED_REBOOT:
        return True
    if kind == Kind.HARDWARE_FAULT:
        return Bool(alert.said.severity) and alert.said.severity.value().number() == AlertSeverity.ALERT_SEVERITY_CRITICAL
    return False


def _is_effect(alert: Alert) -> Bool:
    """Whether `alert` is a service alert of one host."""
    return (
        alert.subject.kind == Kind.SERVICE_UNHEALTHY or alert.subject.kind == Kind.SERVICE_CRASH_LOOP
    ) and alert.subject.host != ""


def link(mut alerts: List[Alert], facts: HealthFacts, window: UInt64):
    """Fills the `likely_cause` of the service alerts of `alerts` and of their causes, from `facts`, with `window` the seconds
    before a boot a record of the boot before may be."""
    # The causes of each host: the index of each alert that is one.
    var causes = OrderedMap[List[Int]]()
    for place in range(len(alerts)):
        if not _can_cause(alerts[place]):
            continue
        var host = alerts[place].subject.host.copy()
        var last = facts.last.get(host)
        if not last or last.value().boot_id == "":
            continue
        var boot = last.value().boot_id.copy()
        var began = last.value().boot_unix
        var kept = facts.records.get(host)
        var records = kept.take() if kept else List[Record]()
        var of_boot = False
        for i in range(len(records)):
            ref record = records[i]
            var named = False
            for j in range(len(alerts[place].said.events)):
                if alerts[place].said.events[j] == record.event_id:
                    named = True
                    break
            if not named or record.boot_id != boot:
                continue
            if not record.of_previous_boot or _saturating_add(record.time_unix, window) >= began:
                of_boot = True
                break
        if of_boot:
            var held = causes.get(host)
            var places = held.take() if held else List[Int]()
            places.append(place)
            _ = causes.insert(host, places^)
    var named = List[Tuple[Int, String]]()
    var effects_of = OrderedMap[List[String]]()
    for place in range(len(alerts)):
        if not _is_effect(alerts[place]):
            continue
        var found = causes.get(alerts[place].subject.host)
        if not found:
            continue
        var words = List[String]()
        var places = found.take()
        for i in range(len(places)):
            var cause = places[i]
            var key = _key(cause)
            var held = effects_of.get(key)
            var list = held.take() if held else List[String]()
            list.append(
                String(alerts[place].subject.kind.log_token()) + " of " + alerts[place].subject.service
            )
            _ = effects_of.insert(key, list^)
            words.append(String(alerts[cause].subject.kind.log_token()) + ": " + alerts[cause].message)
        named.append((place, "; ".join(words)))
    for i in range(len(named)):
        alerts[named[i][0]].said.likely_cause = named[i][1].copy()
    for i in range(len(effects_of)):
        var place = _place(effects_of.key_at(i))
        alerts[place].said.likely_cause = "likely cause of " + ", ".join(effects_of.value_at(i))


def _key(place: Int) -> String:
    """A key of the place of an alert that orders as the place does (zero padded to nine digits)."""
    var text = String(place)
    return String("0") * (9 - text.byte_length()) + text


def _place(key: String) -> Int:
    """The place a key of `_key` stands for."""
    var place = 0
    for digit in key.as_bytes():
        place = place * 10 + Int(digit) - 48
    return place


def _saturating_add(a: UInt64, b: UInt64) -> UInt64:
    if a > UInt64(0xFFFFFFFFFFFFFFFF) - b:
        return UInt64(0xFFFFFFFFFFFFFFFF)
    return a + b
