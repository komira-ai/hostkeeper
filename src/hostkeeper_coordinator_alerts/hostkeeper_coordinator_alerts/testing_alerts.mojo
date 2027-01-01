# =============================================================================
# testing_alerts.mojo -- what the tests of the alert derivations are written with.
# =============================================================================
#
# The helpers of crates/hostkeeper-coordinator/src/alerts_log_tests.rs, alerts_services_tests.rs, alerts_cause_tests.rs and
# alerts_failures_tests.rs (`event`, `stated`, `deasserted`, `note`, `facts`, `health_in`, `filesystem`, `derived`, `findings`,
# `said_of`, `fleet_of`, ...). No production module imports this one. It is a public module, since a test file cannot import a
# sibling test file.
#
# Differences from the Rust: the derivations the Rust reaches through `derive` (which also reads the fleet, the enrollment store and
# the rollout file) are reached here through `derived`, which runs the derivations of this step (the log's, the services' and the
# cause's) in the order `derive` runs them, sorts by subject and joins the likely causes; the whole `derive` is step H12's
# observation (observe.mojo).
# =============================================================================

from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.maintenance_runs import Run, RunHost, Step

from hostkeeper_proto.host_health import Baseline, FilesystemUse, HardwareEvent, HostHealth, SourceState
from hostkeeper_proto.operator import AlertSeverity
from hostkeeper_wire import HostId

from hostkeeper_coordinator_alerts.alerts import Alert, At, Said, Subject, sorted_alerts
from hostkeeper_coordinator_alerts.cause import link
from hostkeeper_coordinator_alerts.hardware_record import NO_LIMIT, Query, Record
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.log_alerts import HealthFacts, derive as derive_log
from hostkeeper_coordinator_alerts.service_alerts import derive as derive_services
from hostkeeper_coordinator_alerts.thresholds import Thresholds

comptime UNIX: UInt64 = 1_800_000_000
"""The unix time of the observations of the tests."""


def host(name: String) raises -> HostId:
    """The host `name`."""
    return HostId.parse(name)


def critical() -> AlertSeverity:
    """The severity `critical`."""
    return AlertSeverity(AlertSeverity.ALERT_SEVERITY_CRITICAL)


def warning() -> AlertSeverity:
    """The severity `warning`."""
    return AlertSeverity(AlertSeverity.ALERT_SEVERITY_WARNING)


def at_unix() -> At:
    """The observation of the tests: the coordinator's clock at 1000 s and the unix time `UNIX`."""
    return At(1_000, UNIX)


def subject_of(kind: Kind, host: String, finding: String = String()) -> Subject:
    """The subject of an alert of `kind` about `host` with `finding`."""
    return Subject.of(kind, host=host, finding=finding)


def said_with(
    severity: Optional[AlertSeverity] = Optional[AlertSeverity](),
    component: String = String(),
    events: List[String] = List[String](),
    acknowledged: Bool = False,
) -> Said:
    """What an alert says: `severity`, `component`, `events` and whether it is `acknowledged`, the rest empty."""
    var out = Said()
    out.severity = severity.copy()
    out.component = component.copy()
    out.events = events.copy()
    out.acknowledged = acknowledged
    return out^


def ids(*names: String) -> List[String]:
    """The ids `names` as a list."""
    var out = List[String]()
    for name in names:
        out.append(name)
    return out^


# ---- the records of a host's log ---------------------------------------------------------------------------------------


def event(id: String, code: String, subject: String, time: UInt64) -> Record:
    """An `event` record of `d1`'s log with `id`, of memory at warning, from the source `sel`, `time` unix seconds, whose code is
    `code` and subject `subject`."""
    var out = Record()
    out.host_id = "d1"
    out.event_id = id.copy()
    out.time_unix = time
    out.observed_unix = time
    out.boot_id = "b1"
    out.component = "memory"
    out.subject = subject.copy()
    out.severity = "warning"
    out.state = "event"
    out.source = "sel"
    out.code = code.copy()
    out.message = code + " on " + subject + " (" + id + ")"
    return out^


def stated(var record: Record, state: String) -> Record:
    """`record` with the state `state`."""
    record.state = state.copy()
    return record^


def deasserted(id: String, about: String, time: UInt64) -> Record:
    """The record of `d1`'s log that ends the assertion `about`: a `deasserted` record at info."""
    var out = stated(event(id, "memory_uncorrectable", "DIMM D1", time), "deasserted")
    out.severity = "info"
    out.about = about.copy()
    return out^


def note(id: String, about: String, raw: String) -> Record:
    """An operator's acknowledgement of `about`, in the words `Alerts.Acknowledge` writes them: `raw` is its line."""
    var out = event(id, "note", "", UNIX - 10)
    out.about = about.copy()
    out.raw = raw.copy()
    out.source = "operator"
    out.code = "note"
    out.component = "memory"
    out.severity = "info"
    out.by = "operator"
    out.message = "looked at it"
    return out^


def newest_first(records: List[Record]) -> List[Record]:
    """`records` as the log lists them: newest first."""
    return Query.of_limit(NO_LIMIT).page_of(records)


def health_in(boot: String) -> HostHealth:
    """The health of `d1` in the boot `boot`."""
    var out = HostHealth(
        List[HardwareEvent](),
        Optional[Baseline](),
        boot.copy(),
        0,
        False,
        List[SourceState](),
        List[FilesystemUse](),
    )
    return out^


def filesystem(mount: String, available: UInt64) -> FilesystemUse:
    """A filesystem of `mount` of 100 bytes with `available` of them available."""
    return FilesystemUse(mount.copy(), 100, available)


def facts_of(records: List[Record], health: Optional[HostHealth]) raises -> HealthFacts:
    """The facts of a coordinator that has heard `d1`, whose log holds `records` and whose last health is `health`: the log newest
    first, as the log lists it."""
    var out = HealthFacts()
    out.records.put("d1", newest_first(records))
    if health:
        out.last.put("d1", health.value().copy())
    out.read = True
    return out^


# ---- the derivation ----------------------------------------------------------------------------------------------------


def derived_with(ops: OpsState, facts: HealthFacts, thresholds: Thresholds) raises -> List[Alert]:
    """The alerts of host health and of the hosts' services at `UNIX` over `ops` and `facts`, sorted by subject with the likely
    causes joined: what `derive` makes of them."""
    var alerts = derive_log(ops, facts, at_unix())
    alerts.extend(derive_services(ops, facts, at_unix(), thresholds))
    var sorted = sorted_alerts(alerts^)
    link(sorted, facts, thresholds.cause_window_secs)
    return sorted^


def derived_over(ops: OpsState, facts: HealthFacts) raises -> List[Alert]:
    """`derived_with` the default thresholds."""
    return derived_with(ops, facts, Thresholds())


def derived(records: List[Record]) raises -> List[Alert]:
    """The alerts of the log `records` of `d1` at `UNIX`."""
    return derived_over(OpsState(), facts_of(records, Optional[HostHealth]()))


def findings(alerts: List[Alert]) -> List[String]:
    """The kind token and the finding of each of `alerts`, `kind finding`."""
    var out = List[String]()
    for i in range(len(alerts)):
        out.append(alerts[i].subject.kind.log_token() + " " + alerts[i].subject.finding)
    return out^


def messages(alerts: List[Alert]) -> List[String]:
    """The message of each of `alerts`."""
    var out = List[String]()
    for i in range(len(alerts)):
        out.append(alerts[i].message.copy())
    return out^


def turn(host: String, step: Step) -> OpsState:
    """An ops state with one run `run-1` that holds `host` at `step`."""
    var ops = OpsState()
    var run = Run("run-1", "test", "alice", 1)
    var row = RunHost(host.copy(), step, 0)
    row.host_group = "alpha"
    run.hosts.append(row^)
    ops.maintenance_runs.append(run^)
    return ops^


def one_alert(var alert: Alert) -> List[Alert]:
    """A list of the one alert `alert`."""
    var out = List[Alert]()
    out.append(alert^)
    return out^


def one_record(var record: Record) -> List[Record]:
    """A list of the one record `record`."""
    var out = List[Record]()
    out.append(record^)
    return out^
