# =============================================================================
# beat.mojo -- the heartbeat: what the daemon says of the host and of every service
# installed on it, the features it announces, and the bound a heartbeat keeps.
# =============================================================================
#
# The port of crates/hostkeeper-link/src/beat.rs (design 11, items 3 and 10).
#
# The bound. A heartbeat lists at most `MAX_SERVICES_PER_HEARTBEAT` services, the one
# limit of hostkeeper-proto, and is at most `MAX_HEARTBEAT_BYTES` as JSON with the
# wire's names (`Heartbeat.encoded_len`). `fit` keeps it: a heartbeat with more services
# is refused, never cut short; one with too many bytes loses its optional facts, a group
# at a time in the order of `DROP_ORDER` (the services' health bodies and restarts, then
# the health detail, then the deferral detail, then the observer's detail, then the last
# verdicts' log tails), and is refused when that is not enough. The service, its
# version, its health, the update running and the last verdict (but its log tail) are
# never dropped, nor are the host's clock and certificate facts, nor its trusted root.
# The trusted root goes out on the gRPC route only (the JSON route is frozen), but counts
# toward the bound on both, as `trusted_root_age_secs` and `trusted_root_reason`. The
# installers are counted the same way, as `installers`; a service's `installer`, drift,
# local halt, health reason, health body and restarts, the repositories report and the
# facts generation likewise.
#
# Not ported: the facts of the cut ports (the Remote Login probe, Full Disk Access, the
# operator keys, SSH, prerequisites, BMC, serial console, maintenance and host health
# reports of `Heartbeat`, and the `HealthDetail`-like groups of `DROP_ORDER` that hold
# them: step H18, design section 4).
#
# Deviations from the Rust: `Feature`, `Features`, `Health` and `Liveness` are defined in
# `words` (and imported here, so they are also reachable from this module) because `order`
# and `ports`, which `beat` imports, use them; `Oversize` and the two limits are in
# `ports`; `to_json` methods write compact text with the keys in byte order where Rust
# builds a `serde_json::Value`; `ANNOUNCED` and `DROP_ORDER` are functions; `fit` raises
# `Oversize`; an enum is a struct with `comptime` values.
# =============================================================================

from hostkeeper_config import ServiceName, Version
from hostkeeper_proto.host_health import ServiceRestarts
from hostkeeper_wire.wire import same_optional

from hostkeeper_link._json_out import JsonObject, array_of, strings_array
from hostkeeper_link.beat_json import drift_json, repositories_json, restarts_json
from hostkeeper_link.names import Reason
from hostkeeper_link.order import DeferredReport, OrderResult
from hostkeeper_link.ports import (
    Drift,
    HeldHalt,
    MAX_HEARTBEAT_BYTES,
    MAX_SERVICES_PER_HEARTBEAT,
    Oversize,
    RecordedDeferrals,
    same_restarts,
)
from hostkeeper_link.repositories import RepositoriesReport
from hostkeeper_link.words import (
    ANNOUNCED,
    FACTS,
    FORCE_ROLLBACK,
    Feature,
    Features,
    Health,
    Liveness,
    REPOSITORIES,
)

comptime AGENT_NAME = "hostkeeper"
"""The name the daemon gives itself in `agent`."""


struct Platform(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The platforms releases are built for."""

    var _value: Int

    comptime LINUX_X86_64 = Platform(0)
    comptime LINUX_ARM64 = Platform(1)
    comptime DARWIN_ARM64 = Platform(2)

    def __init__(out self, value: Int):
        self._value = value

    def as_str(self) -> StaticString:
        """Its wire name."""
        if self._value == 0:
            return "linux-x86_64"
        if self._value == 1:
            return "linux-arm64"
        return "darwin-arm64"

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


struct Observed(Copyable, Equatable, Movable):
    """What the observer saw beyond the health: the optional observer detail of a heartbeat."""

    var liveness: Liveness
    var version: Optional[Version]
    """The version the observer confirmed running; none when it could not tell."""

    def __init__(out self, liveness: Liveness, var version: Optional[Version] = None):
        self.liveness = liveness
        self.version = version^

    def to_json(self) -> String:
        """The detail as compact JSON."""
        var json = JsonObject()
        json.put_string("liveness", String(self.liveness.as_str()))
        if self.version:
            json.put_string("version", self.version.value().as_str())
        else:
            json.put("version", "null")
        return json.text()

    def __eq__(self, other: Self) -> Bool:
        return self.liveness == other.liveness and same_optional(self.version.copy(), other.version.copy())

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct VerifyDeferrals(Copyable, Equatable, Movable):
    """What the host waits for while its update's `verify` defers: the run it is at, how many runs deferred, the last one's
    reason and detail, and since when. The coordinator shows it in the host's view while the update runs."""

    var attempt: UInt32
    """The run of `verify` the update is at, from 1."""
    var count: UInt32
    """How many runs of it deferred."""
    var reason: Optional[Reason]
    """The reason the last of them gave; none when it gave none."""
    var detail: Optional[String]
    """The detail the last of them gave; none when it gave none."""
    var since_unix: Optional[UInt64]
    """When the first of them ended, in unix seconds; none when that cannot be told."""

    def __init__(
        out self,
        attempt: UInt32,
        count: UInt32,
        var reason: Optional[Reason] = None,
        var detail: Optional[String] = None,
        var since_unix: Optional[UInt64] = None,
    ):
        self.attempt = attempt
        self.count = count
        self.reason = reason^
        self.detail = detail^
        self.since_unix = since_unix^

    @staticmethod
    def at(var recorded: RecordedDeferrals, now: UInt64) -> VerifyDeferrals:
        """The report of `recorded` at `now`, in unix seconds: the first deferral `age_secs` before it (at the epoch when the
        age is greater than `now`)."""
        var since = Optional[UInt64]()
        if recorded.age_secs:
            var age = recorded.age_secs.value()
            since = Optional[UInt64](UInt64(0) if age > now else now - age)
        return VerifyDeferrals(
            recorded.attempt, recorded.count, recorded.reason.copy(), recorded.detail.copy(), since^
        )

    def to_json(self) -> String:
        """The report as compact JSON, with the wire's names: the step `verify`, its run, and the deferrals."""
        var deferrals = JsonObject()
        deferrals.put_u64("count", UInt64(self.count))
        if self.reason:
            deferrals.put_string("reason", self.reason.value().as_str())
        else:
            deferrals.put("reason", "null")
        deferrals.put_opt_string("detail", self.detail.copy())
        deferrals.put_opt_u64("since_unix", self.since_unix.copy())
        var json = JsonObject()
        json.put_string("name", "verify")
        json.put_u64("attempt", UInt64(self.attempt))
        json.put("deferrals", deferrals.text())
        return json.text()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.attempt == other.attempt
            and self.count == other.count
            and same_optional(self.reason.copy(), other.reason.copy())
            and same_optional(self.detail.copy(), other.detail.copy())
            and same_optional(self.since_unix.copy(), other.since_unix.copy())
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct LocalHalt(Copyable, Equatable, Movable):
    """A halt the host holds of a service, as the heartbeat reports it: the coordinator shows the host halted with this cause,
    and tells a generation it has never issued as stale."""

    var reason: Optional[Reason]
    """The halt's reason; none when it has none."""
    var generation: UInt64
    """The halt generation the host holds: only a greater one lifts the halt."""
    var age_secs: Optional[UInt64]
    """Seconds since that generation was written; none when it is not written, or the time of the write cannot be read."""

    def __init__(out self, generation: UInt64, var reason: Optional[Reason] = None, var age_secs: Optional[UInt64] = None):
        self.reason = reason^
        self.generation = generation
        self.age_secs = age_secs^

    @staticmethod
    def at(held: HeldHalt, now: UInt64) -> LocalHalt:
        """The report of `held` at `now`, in unix seconds; a write stamped after `now` is 0 seconds old."""
        var age = Optional[UInt64]()
        if held.written_unix:
            var written = held.written_unix.value()
            age = Optional[UInt64](UInt64(0) if written > now else now - written)
        return LocalHalt(held.generation, held.reason.copy(), age^)

    def to_json(self) -> String:
        """The report as compact JSON, with the wire's names."""
        var json = JsonObject()
        if self.reason:
            json.put_string("reason", self.reason.value().as_str())
        else:
            json.put("reason", "null")
        json.put_u64("generation", self.generation)
        json.put_opt_u64("age_secs", self.age_secs.copy())
        return json.text()

    def __eq__(self, other: Self) -> Bool:
        return (
            same_optional(self.reason.copy(), other.reason.copy())
            and self.generation == other.generation
            and same_optional(self.age_secs.copy(), other.age_secs.copy())
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct ServiceFacts(Copyable, Equatable, Movable):
    """What the heartbeat says of one installed service."""

    var name: ServiceName
    var version: Version
    """The version the host runs, from the step record."""
    var health: Health
    var updating: Optional[Version]
    """The target of the update running now; none when none runs."""
    var last_update: Optional[OrderResult]
    """The verdict not yet acknowledged."""
    var deferred: Optional[DeferredReport]
    """Optional: the deferral, while its retry time is ahead and the coordinator advertised `deferred-v1`."""
    var health_detail: Optional[String]
    """Optional: why the health is what it is."""
    var observed: Optional[Observed]
    """Optional: the observer's detail."""
    var record_try: Optional[UInt64]
    """The try the service's step record holds, sent in every heartbeat; none when the service has no step record, or its
    record names no try."""
    var installer: Optional[String]
    """The installer the service's installed release came through; none for `hostkeeper-archive`, and for a service with no
    step record. Sent as `installer` on the gRPC route only, and counted toward the bound on both."""
    var drift: Optional[Drift]
    """The drift the installer found at this heartbeat; none when it found none. Sent over gRPC only, counted on both."""
    var local_halt: Optional[LocalHalt]
    """The halt the host holds of the service; none while it holds none. Sent over gRPC only (`ServiceBeat.local_halt`), and
    counted toward the bound on both."""
    var health_reason: Optional[String]
    """The observer's reason token for the health; none when it gives none. Sent over gRPC only, counted on both."""
    var health_body: Optional[String]
    """The first bytes of a non-2xx reply of the service's health URL; none when there is none. Sent over gRPC only, counted
    toward the bound on both, and dropped with `restarts` in the first service group of `DROP_ORDER`."""
    var restarts: Optional[ServiceRestarts]
    """How the service's units have restarted; none where the service manager gives no count. Sent over gRPC only, counted
    toward the bound on both, and dropped with `health_body`."""
    var deferring: Optional[VerifyDeferrals]
    """The deferrals of `verify` while the running update waits in its verify window; none otherwise. Sent over gRPC only
    (`ServiceBeat.step`), counted toward the bound on both, and dropped with `deferred`."""

    def __init__(
        out self,
        var name: ServiceName,
        var version: Version,
        health: Health,
        var updating: Optional[Version] = None,
        var last_update: Optional[OrderResult] = None,
        var deferred: Optional[DeferredReport] = None,
        var health_detail: Optional[String] = None,
        var observed: Optional[Observed] = None,
        var record_try: Optional[UInt64] = None,
        var installer: Optional[String] = None,
        var drift: Optional[Drift] = None,
        var local_halt: Optional[LocalHalt] = None,
        var health_reason: Optional[String] = None,
        var health_body: Optional[String] = None,
        var restarts: Optional[ServiceRestarts] = None,
        var deferring: Optional[VerifyDeferrals] = None,
    ):
        self.name = name^
        self.version = version^
        self.health = health
        self.updating = updating^
        self.last_update = last_update^
        self.deferred = deferred^
        self.health_detail = health_detail^
        self.observed = observed^
        self.record_try = record_try^
        self.installer = installer^
        self.drift = drift^
        self.local_halt = local_halt^
        self.health_reason = health_reason^
        self.health_body = health_body^
        self.restarts = restarts^
        self.deferring = deferring^

    def to_json(self) -> String:
        """The facts as compact JSON, with the wire's names."""
        var json = JsonObject()
        json.put_string("name", self.name.as_str())
        json.put_string("version", self.version.as_str())
        json.put_string("health", String(self.health.as_str()))
        if self.updating:
            json.put_string("updating", self.updating.value().as_str())
        else:
            json.put("updating", "null")
        if self.last_update:
            json.put("last_update", self.last_update.value().to_json())
        else:
            json.put("last_update", "null")
        if self.deferred:
            json.put("deferred", self.deferred.value().to_json())
        else:
            json.put("deferred", "null")
        json.put_opt_string("health_detail", self.health_detail.copy())
        if self.observed:
            json.put("observed", self.observed.value().to_json())
        else:
            json.put("observed", "null")
        json.put_opt_u64("record_try", self.record_try.copy())
        json.put_opt_string("installer", self.installer.copy())
        if self.drift:
            json.put("drift", drift_json(self.drift.value()))
        if self.local_halt:
            json.put("local_halt", self.local_halt.value().to_json())
        if self.health_reason:
            json.put_string("health_reason", self.health_reason.value())
        if self.health_body:
            json.put_string("health_body", self.health_body.value())
        if self.restarts:
            json.put("restarts", restarts_json(self.restarts.value()))
        if self.deferring:
            json.put("step", self.deferring.value().to_json())
        return json.text()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.name == other.name
            and self.version == other.version
            and self.health == other.health
            and same_optional(self.updating.copy(), other.updating.copy())
            and same_optional(self.last_update.copy(), other.last_update.copy())
            and same_optional(self.deferred.copy(), other.deferred.copy())
            and same_optional(self.health_detail.copy(), other.health_detail.copy())
            and same_optional(self.observed.copy(), other.observed.copy())
            and same_optional(self.record_try.copy(), other.record_try.copy())
            and same_optional(self.installer.copy(), other.installer.copy())
            and same_optional(self.drift.copy(), other.drift.copy())
            and same_optional(self.local_halt.copy(), other.local_halt.copy())
            and same_optional(self.health_reason.copy(), other.health_reason.copy())
            and same_optional(self.health_body.copy(), other.health_body.copy())
            and same_restarts(self.restarts.copy(), other.restarts.copy())
            and same_optional(self.deferring.copy(), other.deferring.copy())
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Renewal(Copyable, Equatable, Movable):
    """What the enrollment loop last said of the host's certificate, which every heartbeat reports."""

    var cert_not_after_unix: Optional[UInt64]
    """The last second the host's current certificate is valid, in seconds since the epoch; none while the host holds no
    certificate."""
    var last_renew_error: Optional[String]
    """Why the last step of enrollment or renewal failed, at most `MAX_RENEW_ERROR` bytes of the wire; none once a step
    succeeds."""

    def __init__(out self, var cert_not_after_unix: Optional[UInt64] = None, var last_renew_error: Optional[String] = None):
        self.cert_not_after_unix = cert_not_after_unix^
        self.last_renew_error = last_renew_error^

    def __eq__(self, other: Self) -> Bool:
        return same_optional(self.cert_not_after_unix.copy(), other.cert_not_after_unix.copy()) and same_optional(
            self.last_renew_error.copy(), other.last_renew_error.copy()
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct RootReason(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why the host's Sigstore trusted root needs attention, as the daemon's report of it says."""

    var _value: Int

    comptime STALE = RootReason(0)
    """Older than the daemon's limit."""
    comptime MISSING = RootReason(1)
    """No file of the root is present."""
    comptime UNPARSEABLE = RootReason(2)
    """The file cannot be read, or is not trusted roots."""

    def __init__(out self, value: Int):
        self._value = value

    def as_str(self) -> StaticString:
        """Its word in a heartbeat's bound: the reason's name in lowercase."""
        if self._value == 0:
            return "stale"
        if self._value == 1:
            return "missing"
        return "unparseable"

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


struct TrustedRootFacts(Copyable, Equatable, Movable):
    """What the daemon's report says of the Sigstore trusted root it checks packages with, which every gRPC heartbeat
    carries."""

    var age_secs: Optional[UInt64]
    """The seconds since the root's file was last written; none when no file is present."""
    var reason: Optional[RootReason]
    """Why the root needs attention; none when it needs none."""

    def __init__(out self, var age_secs: Optional[UInt64] = None, var reason: Optional[RootReason] = None):
        self.age_secs = age_secs^
        self.reason = reason^

    def __eq__(self, other: Self) -> Bool:
        return same_optional(self.age_secs.copy(), other.age_secs.copy()) and same_optional(
            self.reason.copy(), other.reason.copy()
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct OptionalFact(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A group of optional facts a heartbeat loses, every service's at once, to fit its bound."""

    var _value: Int

    comptime SERVICE_HEALTH_BODY = OptionalFact(0)
    """`ServiceFacts.health_body` and `ServiceFacts.restarts`."""
    comptime HEALTH_DETAIL = OptionalFact(1)
    """`ServiceFacts.health_detail`."""
    comptime DEFERRAL_DETAIL = OptionalFact(2)
    """`ServiceFacts.deferred` and `ServiceFacts.deferring`."""
    comptime OBSERVER_DETAIL = OptionalFact(3)
    """`ServiceFacts.observed`."""
    comptime UPDATE_LOG_TAIL = OptionalFact(4)
    """The `log_tail` of each `ServiceFacts.last_update`: the end of the standard error of the step that decided it. Dropped
    last of `DROP_ORDER`, as it says why an update failed."""

    def __init__(out self, value: Int):
        self._value = value

    def as_str(self) -> StaticString:
        if self._value == 0:
            return "ServiceHealthBody"
        if self._value == 1:
            return "HealthDetail"
        if self._value == 2:
            return "DeferralDetail"
        if self._value == 3:
            return "ObserverDetail"
        return "UpdateLogTail"

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


def DROP_ORDER() -> List[OptionalFact]:
    """The order in which `fit` drops the optional facts."""
    var out = List[OptionalFact]()
    out.append(OptionalFact.SERVICE_HEALTH_BODY)
    out.append(OptionalFact.HEALTH_DETAIL)
    out.append(OptionalFact.DEFERRAL_DETAIL)
    out.append(OptionalFact.OBSERVER_DETAIL)
    out.append(OptionalFact.UPDATE_LOG_TAIL)
    return out^


struct Heartbeat(Copyable, Equatable, Movable, Writable):
    """One heartbeat."""

    var platform: Platform
    var agent_version: Version
    """The daemon's own version; its name is `AGENT_NAME`."""
    var features: List[Feature]
    """The features announced: `ANNOUNCED`, and what the loop adds."""
    var services: List[ServiceFacts]
    """Every service installed on the host, one entry each."""
    var sent_unix: UInt64
    """The host's unix clock when the heartbeat was made, which the coordinator holds against its own."""
    var renewal: Renewal
    """The host's certificate, as the enrollment loop last said it."""
    var trusted_root: Optional[TrustedRootFacts]
    """The trusted root, as the daemon reported it when the heartbeat was made; none from a daemon that keeps no root to
    report, which the coordinator reads as unknown."""
    var installers: List[String]
    """The installers the daemon can run, by name, as given at start, or as the daemon's repository sink lists them at this
    heartbeat: sent as `installers` on the gRPC route only. The JSON route is frozen and sends none, but the bound counts them
    on both."""
    var repositories: Optional[RepositoriesReport]
    """What the daemon's repository configuration holds; none from a daemon that has none to manage. Sent over gRPC only, and
    counted toward the bound on both."""
    var facts_generation: Optional[UInt64]
    """The generation of the facts the daemon's facts file holds; none from a daemon that has no facts file or has written none
    yet. Sent over gRPC only, and counted toward the bound on both."""

    def __init__(
        out self,
        platform: Platform,
        var agent_version: Version,
        var features: List[Feature],
        var services: List[ServiceFacts],
        sent_unix: UInt64,
        var renewal: Renewal = Renewal(),
        var trusted_root: Optional[TrustedRootFacts] = None,
        var installers: List[String] = List[String](),
        var repositories: Optional[RepositoriesReport] = None,
        var facts_generation: Optional[UInt64] = None,
    ):
        self.platform = platform
        self.agent_version = agent_version^
        self.features = features^
        self.services = services^
        self.sent_unix = sent_unix
        self.renewal = renewal^
        self.trusted_root = trusted_root^
        self.installers = installers^
        self.repositories = repositories^
        self.facts_generation = facts_generation^

    def to_json(self) -> String:
        """The heartbeat as compact JSON, with the wire's names: what the bound measures. The trusted root is in it, though the
        JSON route sends none (`wire_map`)."""
        var names = List[String]()
        for i in range(len(self.features)):
            names.append(String(self.features[i].as_str()))
        var services = List[String]()
        for i in range(len(self.services)):
            services.append(self.services[i].to_json())
        var agent = JsonObject()
        agent.put_string("name", String(AGENT_NAME))
        agent.put_string("version", self.agent_version.as_str())
        var json = JsonObject()
        json.put_string("platform", String(self.platform.as_str()))
        json.put("agent", agent.text())
        json.put("agent_features", strings_array(names))
        json.put("services", array_of(services))
        json.put_u64("sent_unix", self.sent_unix)
        if self.renewal.cert_not_after_unix:
            json.put_u64("cert_not_after_unix", self.renewal.cert_not_after_unix.value())
        if self.renewal.last_renew_error:
            json.put_string("last_renew_error", self.renewal.last_renew_error.value())
        if self.trusted_root:
            var root = self.trusted_root.value().copy()
            if root.age_secs:
                json.put_u64("trusted_root_age_secs", root.age_secs.value())
            if root.reason:
                json.put_string("trusted_root_reason", String(root.reason.value().as_str()))
            else:
                json.put_string("trusted_root_reason", "none")
        if len(self.installers) > 0:
            json.put("installers", strings_array(self.installers))
        if self.repositories:
            json.put("repositories", repositories_json(self.repositories.value()))
        if self.facts_generation:
            json.put_u64("facts_generation", self.facts_generation.value())
        return json.text()

    def encoded_len(self) -> Int:
        """Its size: the bytes of `to_json`."""
        return self.to_json().byte_length()

    def holds(self, fact: OptionalFact) -> Bool:
        """Whether the heartbeat holds anything of the group `fact`: the groups of the services' health bodies and of the
        updates' log tails are passed over, not listed, when it holds none; every other group is always dropped and listed."""
        if fact == OptionalFact.SERVICE_HEALTH_BODY:
            for i in range(len(self.services)):
                if self.services[i].health_body or self.services[i].restarts:
                    return True
            return False
        if fact == OptionalFact.UPDATE_LOG_TAIL:
            for i in range(len(self.services)):
                if self.services[i].last_update and len(self.services[i].last_update.value().log_tail) > 0:
                    return True
            return False
        return True

    def drop_fact(mut self, fact: OptionalFact):
        """The heartbeat without the group `fact`."""
        for i in range(len(self.services)):
            if fact == OptionalFact.SERVICE_HEALTH_BODY:
                self.services[i].health_body = None
                self.services[i].restarts = None
            elif fact == OptionalFact.HEALTH_DETAIL:
                self.services[i].health_detail = None
            elif fact == OptionalFact.DEFERRAL_DETAIL:
                self.services[i].deferred = None
                self.services[i].deferring = None
            elif fact == OptionalFact.OBSERVER_DETAIL:
                self.services[i].observed = None
            elif fact == OptionalFact.UPDATE_LOG_TAIL and self.services[i].last_update:
                self.services[i].last_update.value().log_tail = List[String]()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.platform == other.platform
            and self.agent_version == other.agent_version
            and self.features == other.features
            and self.services == other.services
            and self.sent_unix == other.sent_unix
            and self.renewal == other.renewal
            and same_optional(self.trusted_root.copy(), other.trusted_root.copy())
            and self.installers == other.installers
            and same_optional(self.repositories.copy(), other.repositories.copy())
            and same_optional(self.facts_generation.copy(), other.facts_generation.copy())
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.to_json())


struct Fitted(Copyable, Movable):
    """A heartbeat within its bound, and the groups of optional facts it lost to get there, in the order they were dropped."""

    var beat: Heartbeat
    var dropped: List[OptionalFact]

    def __init__(out self, var beat: Heartbeat, var dropped: List[OptionalFact]):
        self.beat = beat^
        self.dropped = dropped^


def fit(var beat: Heartbeat) raises Oversize -> Fitted:
    """`beat` within its bound: as it is, or without its optional facts, dropped a group at a time in the order of `DROP_ORDER`
    until it fits. The groups of the services' health bodies and of the updates' log tails are dropped, and listed, only when
    the heartbeat holds something of them. Raises `Oversize` for more services than `MAX_SERVICES_PER_HEARTBEAT`, or more than
    `MAX_HEARTBEAT_BYTES` with every optional fact dropped."""
    var count = len(beat.services)
    if count > MAX_SERVICES_PER_HEARTBEAT:
        raise Oversize.services(count)
    var dropped = List[OptionalFact]()
    var order = DROP_ORDER()
    for i in range(len(order)):
        if beat.encoded_len() <= MAX_HEARTBEAT_BYTES:
            return Fitted(beat^, dropped^)
        # A heartbeat that holds nothing of the group has none to lose: it is passed over, not listed.
        if not beat.holds(order[i]):
            continue
        beat.drop_fact(order[i])
        dropped.append(order[i])
    var size = beat.encoded_len()
    if size <= MAX_HEARTBEAT_BYTES:
        return Fitted(beat^, dropped^)
    raise Oversize.bytes(size)
