# =============================================================================
# alerts.mojo -- the types of an alert: what makes it the same alert (`Subject`), the alert (`Alert`), what the host said of it
# (`Said`), when an observation is made (`At`), an alert as an observation found it (`Observed`), its error log line and `Alerts.List`'s
# answer.
# =============================================================================
#
# Ports, of crates/hostkeeper-coordinator/src/alerts.rs: `OBSERVE_EVERY`, `Subject` (and its total order), `Alert`, `Said`, `At`,
# `Observed` (of book.rs), `log` (the `alert=` error line), `alert_proto`, and the words of a halt (`halt_holds`, `halted_by`).
#
# Differences from the Rust:
#   - `Subject.of(kind, service=..., host=..., ...)` takes the fields the Rust fills with struct-update syntax;
#   - the total order of a `Subject` is `compare`: by kind, then by each string in bytes, in the order of the fields; a `BTreeMap`
#     keyed by it is an `OrderedMap` of its `key` in other modules, so `sorted_alerts` (stable merge sort by subject, then the
#     first of the alerts of one subject) does what `sort_by` and `dedup_by` do;
#   - the error line's message is a field `message` of a line that says `an alert`, not the line itself: komira's log takes a
#     message known when the program is built.
#
# `alert_line` is the text of that line, for the book's record of what it logged (komira's log has no capture).
#
# Not here: the derivation of every other kind (derive.mojo and the modules it calls), the book (book.mojo), `Alerts.List` and the
# observation (observe.mojo); the loop that calls the observation is step H14's. `EnrollmentFacts`, which holds the facts of the
# enrollment store, is enrollment_facts.mojo.
# =============================================================================

from hostkeeper_config import debug_str
from hostkeeper_proto.operator import Alert as ProtoAlert
from hostkeeper_proto.operator import AlertSeverity
from log import ArgStr, Field, error

from hostkeeper_coordinator_store.halts import Halt, HaltOrigin
from hostkeeper_coordinator_store.ordered import key_less

from hostkeeper_coordinator_alerts.kind import Kind

comptime OBSERVE_EVERY: Int = 15
"""How often the running coordinator observes the alerts, in seconds: one heartbeat interval."""

comptime _MODULE = "hostkeeper_coordinator_alerts.alerts"


def _compare(a: String, b: String) -> Int:
    """-1, 0 or 1 as `a` sorts before, equals or sorts after `b`, in bytes."""
    if a == b:
        return 0
    if key_less(a, b):
        return -1
    return 1


struct Subject(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What makes an alert the same alert from one observation to the next: its kind and what it concerns, each empty when it
    concerns none. The order of the answer."""

    var kind: Kind
    """Its kind."""
    var service: String
    """The service."""
    var host: String
    """The host, by node id."""
    var version: String
    """The version."""
    var request: String
    """The pending enrollment request, by its id."""
    var other_host: String
    """The enrolled host a duplicate claim collides with."""
    var group: String
    """The host group: for the alerts that count its hosts, and for a maintenance alert the group the run took its host in."""
    var finding: String
    """For the alerts derived from a host's log, what within its kind the alert is about: the records' `code` and `subject`
    (`memory_uncorrectable/DIMM D1`), and for an unexpected reboot its boot; empty for every other kind."""

    def __init__(out self, kind: Kind):
        """A subject of `kind` that concerns nothing."""
        self.kind = kind
        self.service = String()
        self.host = String()
        self.version = String()
        self.request = String()
        self.other_host = String()
        self.group = String()
        self.finding = String()

    @staticmethod
    def of(
        kind: Kind,
        service: String = String(),
        host: String = String(),
        version: String = String(),
        request: String = String(),
        other_host: String = String(),
        group: String = String(),
        finding: String = String(),
    ) -> Self:
        """The subject of `kind` that concerns the service, host, version, request, other host, group and finding given."""
        var out = Self(kind)
        out.service = service.copy()
        out.host = host.copy()
        out.version = version.copy()
        out.request = request.copy()
        out.other_host = other_host.copy()
        out.group = group.copy()
        out.finding = finding.copy()
        return out^

    def compare(self, other: Self) -> Int:
        """-1, 0 or 1 as the subject sorts before, equals or sorts after `other`: by kind, then service, host, version, request,
        other host, group and finding, each in bytes."""
        if self.kind != other.kind:
            return -1 if self.kind < other.kind else 1
        var fields = List[Int]()
        fields.append(_compare(self.service, other.service))
        fields.append(_compare(self.host, other.host))
        fields.append(_compare(self.version, other.version))
        fields.append(_compare(self.request, other.request))
        fields.append(_compare(self.other_host, other.other_host))
        fields.append(_compare(self.group, other.group))
        fields.append(_compare(self.finding, other.finding))
        for i in range(len(fields)):
            if fields[i] != 0:
                return fields[i]
        return 0

    def __eq__(self, other: Self) -> Bool:
        return self.compare(other) == 0

    def __ne__(self, other: Self) -> Bool:
        return self.compare(other) != 0

    def __lt__(self, other: Self) -> Bool:
        return self.compare(other) < 0

    def write_to(self, mut writer: Some[Writer]):
        """Writes the kind and the fields the subject concerns."""
        writer.write("Subject(", self.kind, ", service ", self.service, ", host ", self.host, ", version ", self.version)
        writer.write(", request ", self.request, ", other_host ", self.other_host, ", group ", self.group)
        writer.write(", finding ", self.finding, ")")


struct Said(Copyable, Equatable, Movable, Writable):
    """What a host said of the condition of its alert; empty for the other kinds. Not part of the alert's identity: a new try of
    a failed update is the same alert."""

    var reason: String
    """The reason token of the host's failed report, or of the halt it holds."""
    var detail: String
    """What the host said of the failure in its report's `detail`."""
    var tries: UInt64
    """The try of the order that failed (1 for the first); 0 when the host's agent names none."""
    var since_unix: UInt64
    """When the host wrote the halt it holds, unix seconds by its own count of its age; 0 when it says nothing of it."""
    var severity: Optional[AlertSeverity]
    """The alert's own severity, when it is not its kind's (`hardware_fault`, `storage_failing`)."""
    var events: List[String]
    """The ids of the log records the alert is derived from, oldest first: the first is the alert's anchor, the record an
    acknowledgement is about. Empty for a kind of no record."""
    var component: String
    """The component of those records; empty for the host's own."""
    var acknowledged: Bool
    """Whether an operator acknowledged the alert for the boot the host is in and its severity."""
    var last_seen_unix: UInt64
    """When the host was last heard, unix seconds, for an alert that names a heard host; else the time of the observation. 0
    for an alert a derivation gives directly."""
    var likely_cause: String
    """For a service alert, the open hardware alerts of its host and boot that are its likely cause; for such a hardware alert,
    the service alerts it is the likely cause of; in plain words, empty for none."""

    def __init__(out self):
        """A word of nothing."""
        self.reason = String()
        self.detail = String()
        self.tries = 0
        self.since_unix = 0
        self.severity = Optional[AlertSeverity]()
        self.events = List[String]()
        self.component = String()
        self.acknowledged = False
        self.last_seen_unix = 0
        self.likely_cause = String()

    def __eq__(self, other: Self) -> Bool:
        var same_severity = Bool(self.severity) == Bool(other.severity)
        if same_severity and Bool(self.severity):
            same_severity = self.severity.value().number() == other.severity.value().number()
        return (
            self.reason == other.reason
            and self.detail == other.detail
            and self.tries == other.tries
            and self.since_unix == other.since_unix
            and same_severity
            and self.events == other.events
            and self.component == other.component
            and self.acknowledged == other.acknowledged
            and self.last_seen_unix == other.last_seen_unix
            and self.likely_cause == other.likely_cause
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the reason, the events and the flags."""
        writer.write("Said(reason ", self.reason, ", detail ", self.detail, ", tries ", self.tries)
        writer.write(", since ", self.since_unix, ", component ", self.component, ", acknowledged ", self.acknowledged)
        writer.write(", last_seen ", self.last_seen_unix, ", events ", ",".join(self.events), ", cause ", self.likely_cause)
        if self.severity:
            writer.write(", severity ", self.severity.value().number())
        writer.write(")")


struct Alert(Copyable, Equatable, Movable, Writable):
    """A condition that needs a person."""

    var subject: Subject
    """What it is about."""
    var message: String
    """What happened and what a person does about it."""
    var said: Said
    """What the host said of it, for the alerts of one host's update or halt."""

    def __init__(out self, var subject: Subject, var message: String, var said: Said):
        self.subject = subject^
        self.message = message^
        self.said = said^

    def __eq__(self, other: Self) -> Bool:
        return self.subject == other.subject and self.message == other.message and self.said == other.said

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the subject, the message and what the host said."""
        writer.write("Alert(", self.subject, ", ", debug_str(self.message), ", ", self.said, ")")


struct At(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """When an observation is made: by the coordinator's clock (seconds since its start, the clock the fleet keeps its
    heartbeats by) and in unix seconds."""

    var now: Int
    """The coordinator's clock."""
    var unix: UInt64
    """Unix seconds."""

    def __init__(out self, now: Int, unix: UInt64):
        self.now = now
        self.unix = unix

    def __eq__(self, other: Self) -> Bool:
        return self.now == other.now and self.unix == other.unix

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes both clocks."""
        writer.write("At(now ", self.now, ", unix ", self.unix, ")")


struct Observed(Copyable, Movable):
    """An alert as an observation found it: with the second it was first observed, unix."""

    var alert: Alert
    """The alert."""
    var first_unix: UInt64
    """When it was first observed."""

    def __init__(out self, var alert: Alert, first_unix: UInt64):
        self.alert = alert^
        self.first_unix = first_unix


def sorted_alerts(var alerts: List[Alert]) -> List[Alert]:
    """`alerts` by subject, in the order of `compare` of `Subject`, those of one subject in the order they were given and only the first
    of them kept (a stable sort and then `dedup`)."""
    var count = len(alerts)
    var order = List[Int]()
    for i in range(count):
        order.append(i)
    # A stable merge sort of the places, by subject.
    var width = 1
    while width < count:
        var merged = List[Int]()
        var start = 0
        while start < count:
            var middle = min(start + width, count)
            var stop = min(start + 2 * width, count)
            var left = start
            var right = middle
            while left < middle and right < stop:
                if alerts[order[right]].subject.compare(alerts[order[left]].subject) < 0:
                    merged.append(order[right])
                    right += 1
                else:
                    merged.append(order[left])
                    left += 1
            while left < middle:
                merged.append(order[left])
                left += 1
            while right < stop:
                merged.append(order[right])
                right += 1
            start += 2 * width
        order = merged^
        width *= 2
    var out = List[Alert]()
    for i in range(count):
        if len(out) > 0 and out[len(out) - 1].subject == alerts[order[i]].subject:
            continue
        out.append(alerts[order[i]].copy())
    return out^


def alert_line(alert: Alert) -> String:
    """The text of the error line of `alert`: its message and the fields of the line, the `alert` token quoted as tracing
    writes a string the line gives by its debug form, the others as they are."""
    ref subject = alert.subject
    return (
        alert.message
        + ' alert="'
        + String(subject.kind.log_token())
        + '" service='
        + subject.service
        + " node_id="
        + subject.host
        + " version="
        + subject.version
        + " request_id="
        + subject.request
        + " other_host_id="
        + subject.other_host
    )


def log_alert(alert: Alert):
    """The error log line of `alert`, with its `alert=` field."""
    var subject = alert.subject
    error["an alert", _MODULE](
        Field("alert", ArgStr(String(subject.kind.log_token()))),
        Field("service", ArgStr(subject.service)),
        Field("node_id", ArgStr(subject.host)),
        Field("version", ArgStr(subject.version)),
        Field("request_id", ArgStr(subject.request)),
        Field("other_host_id", ArgStr(subject.other_host)),
        Field("message", ArgStr(alert.message)),
    )


def alert_proto(observed: Observed) -> ProtoAlert:
    """`observed` as `Alerts.List` answers it: its own severity when it has one, else its kind's."""
    ref alert = observed.alert
    ref subject = alert.subject
    var severity = subject.kind.severity()
    if alert.said.severity:
        severity = alert.said.severity.value()
    return ProtoAlert(
        subject.kind.proto(),
        severity,
        subject.host.copy(),
        subject.service.copy(),
        subject.version.copy(),
        alert.message.copy(),
        observed.first_unix,
        subject.request.copy(),
        subject.other_host.copy(),
        subject.group.copy(),
        alert.said.reason.copy(),
        alert.said.detail.copy(),
        alert.said.tries,
        alert.said.since_unix,
        alert.said.last_seen_unix,
        alert.said.acknowledged,
        alert.said.likely_cause.copy(),
        alert.said.events.copy(),
        subject.finding.copy(),
    )


def halt_holds(halt: Halt, there: String) -> String:
    """What `halt` holds, as its alert says it, `there` naming where (empty, or ` there` for a host group): an operator's halt
    holds every host; a halt a host reported holds the hosts that reported it, and every host while a version it was reported at
    is desired."""
    if halt.origin == HaltOrigin.OPERATOR:
        return "nothing is ordered for it" + there + " until an operator clears the halt"
    return (
        "the hosts that reported it are ordered nothing of it"
        + there
        + ", and no host"
        + there
        + " is ordered a version it was reported at, until an operator clears the halt"
    )


def halted_by(halt: Halt) -> String:
    """Who raised `halt`: an operator, or the host and the check that reported it, with what the host said of it (the report's
    `detail`, quoted and escaped so a quote or a line break of the hook's stays inside the alert line) when it said anything."""
    if halt.origin == HaltOrigin.OPERATOR:
        return "an operator"
    if halt.report:
        var said = halt.report.value().detail
        if said and said.value() != "":
            return halt.node_id + ", check " + halt.check + " (" + debug_str(said.value()) + ")"
    return halt.node_id + ", check " + halt.check
