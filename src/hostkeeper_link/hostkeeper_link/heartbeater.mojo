# =============================================================================
# heartbeater.mojo -- the loop: one heartbeat per period, one more as soon as a
# running order ends, and what the reply asks for.
# =============================================================================
#
# The port of the first half of crates/hostkeeper-link/src/heartbeater.rs (the
# reply, the orders and the verdicts are `heartbeater_take`; the features are
# `heartbeater_features`). The Rust file's long header is the contract of the
# loop, and it holds here word for word in what the functions do:
#
# Waits. After a heartbeat the loop waits one period. While an order runs on a
# worker it waits the same period a second at a time, and once the order has
# ended it beats at once, with the verdict (and, for an install, the service now
# listed), then waits a whole period again: a coordinator learns of an order's
# end within a second of it, and a host never beats more often than once per
# period plus one beat after each order that ends.
#
# Each heartbeat, in this order: (1) a deferral write that failed earlier is
# tried again, and the verdict of the order running on the worker, if it ended,
# joins the service's verdicts to send; (2) the certificate source is read, and
# with no pair the loop says once what it waits for and makes no call; (3) the
# facts are built from the step records and the observer (every installed
# service, its version, health and running update, its try, its newest verdict
# not yet acknowledged, its deferral when the last reply advertised
# `deferred-v1`; step records that name a service twice send nothing; a service
# listed again takes the verdict its step record kept unless that was
# acknowledged; a service the records do not list that has a verdict to send is
# listed absent at the verdict's target); (4) `fit` keeps the bound; (5) the
# heartbeat goes out through `CoordinatorLink.heartbeat`, the one outbound call;
# (6) the reply is taken (`heartbeater_take.take`).
#
# Deviations from the Rust (see `heartbeater_take` too):
#
#   * the Rust `Ports` struct of twenty `Arc<dyn Port>` is one type parameter,
#     `P: LoopPorts` (port_traits): a bundle that conforms to every trait of the
#     loop; an optional sink is a port whose `*_present()` says it is absent;
#   * `LoopFlags` reads the value of `--heartbeat-secs` only (the daemon's command
#     line is not this package's);
#   * the sinks and reports not ported in step H18 (operator keys, ssh, prerequisites,
#     maintenance, host health, probe, BMC, serial console, full disk access) are
#     not here, and neither is `private_repository` of the config.
# =============================================================================

from hostkeeper_config import ServiceName, Version
from hostkeeper_hook import is_reason_token
from hostkeeper_steps._sys import IoError
from hostkeeper_wire.wire import clip_renew_error

from hostkeeper_link.beat import (
    Fitted,
    Heartbeat,
    LocalHalt,
    Observed,
    Platform,
    Renewal,
    ServiceFacts,
    VerifyDeferrals,
    fit,
)
from hostkeeper_link.book import SortedMap
from hostkeeper_link.heartbeater_features import announced
from hostkeeper_link.heartbeater_take import LoopState, absent_facts, collect, recover, reported, take
from hostkeeper_link.order import DeferredReport, Reply, Verb
from hostkeeper_link.port_traits import BeatObserver, LoopPorts, Sleeper
from hostkeeper_link.ports import BeatOutcome, CertState, LinkError, Tick
from hostkeeper_link.repositories import RepositoriesReport
from hostkeeper_link.words import Feature

comptime DEFAULT_HEARTBEAT_SECS: UInt64 = 15
"""The period when the daemon is given none: 15 seconds."""
comptime ORDER_POLL_SECS: UInt64 = 1
"""The slice, in seconds, the wait after a heartbeat is cut into while an order runs: how long the verdict of an order that ended
waits for its heartbeat, at most."""


struct LoopFlagError(Copyable, Equatable, Movable, Writable):
    """Why the value of `--heartbeat-secs` is refused."""

    var text: String
    """What was given."""

    def __init__(out self, text: String):
        self.text = text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("--heartbeat-secs \"", self.text, "\" is not a whole number of seconds, at least 1")


struct LoopFlags(Copyable, Equatable, Movable):
    """The loop's flag on the daemon's command line."""

    var heartbeat_secs: UInt64
    """Seconds between two heartbeats while no order runs, at least 1; the end of an order is reported within a second."""

    def __init__(out self, heartbeat_secs: UInt64 = DEFAULT_HEARTBEAT_SECS):
        self.heartbeat_secs = heartbeat_secs

    @staticmethod
    def parse_secs(text: String) raises LoopFlagError -> Self:
        """The flags of the value of `--heartbeat-secs`: a whole number of seconds, at least 1, read as Rust reads a
        `NonZeroU64` (digits after an optional `+`, leading zeros allowed, at most `UInt64.MAX`)."""
        var bytes = text.as_bytes()
        var start = 0
        if len(bytes) > 0 and bytes[0] == UInt8(ord("+")):
            start = 1
        if len(bytes) == start:
            raise LoopFlagError(text)
        var value: UInt64 = 0
        for i in range(start, len(bytes)):
            if bytes[i] < UInt8(ord("0")) or bytes[i] > UInt8(ord("9")):
                raise LoopFlagError(text)
            var digit = UInt64(Int(bytes[i]) - ord("0"))
            if value > (UInt64.MAX - digit) // 10:
                raise LoopFlagError(text)
            value = value * 10 + digit
        if value == 0:
            raise LoopFlagError(text)
        return Self(value)

    def __eq__(self, other: Self) -> Bool:
        return self.heartbeat_secs == other.heartbeat_secs

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct LoopConfig(Copyable, Movable):
    """What the loop is told about the daemon."""

    var platform: Platform
    var agent_version: Version
    """The daemon's own version."""
    var state_dir: String
    """The directory of the services' step-record directories, where the deferrals live."""
    var period_secs: UInt64
    """Seconds between two heartbeats while no order runs; never 0, so the loop always waits."""
    var installers: List[String]
    """The installers the daemon can run, by name (`hostkeeper-archive`), given once at start and sent in every gRPC heartbeat."""

    def __init__(
        out self,
        platform: Platform,
        var agent_version: Version,
        state_dir: String,
        period_secs: UInt64,
        var installers: List[String],
    ):
        self.platform = platform
        self.agent_version = agent_version^
        self.state_dir = state_dir.copy()
        self.period_secs = period_secs
        self.installers = installers^


struct Heartbeater[P: LoopPorts](Movable):
    """The heartbeat loop of one daemon."""

    var config: LoopConfig
    var ports: Self.P
    """Everything the loop talks to."""
    var state: LoopState
    """What it knows between two heartbeats."""

    def __init__(out self, var config: LoopConfig, var ports: Self.P):
        self.state = LoopState(config.state_dir)
        self.config = config^
        self.ports = ports^

    def run[S: Sleeper, V: BeatObserver](mut self, mut sleeper: S, mut seen: V):
        """Beats now and after every wait (`wait`), until `sleeper` says stop, giving `seen` what each heartbeat came to before
        the wait that follows it. An order running on a worker when it stops goes on; its verdict is in its step record."""
        while True:
            seen.seen(self.beat_once())
            if self.wait(sleeper) == Tick.STOP:
                return

    def wait[S: Sleeper](mut self, mut sleeper: S) -> Tick:
        """The wait after a heartbeat: one period on `sleeper`. While an order runs, the period is waited `ORDER_POLL_SECS` at
        a time, and the wait ends after the slice in which the order ended, so its verdict, and the service an install lists,
        go out at once rather than at the end of the period. `Tick.STOP` from any slice ends the wait."""
        var period = self.config.period_secs
        if not self.state.running:
            return sleeper.sleep(period)
        var left = period
        while left > 0:
            var slice = left
            if slice > ORDER_POLL_SECS:
                slice = ORDER_POLL_SECS
            if sleeper.sleep(slice) == Tick.STOP:
                return Tick.STOP
            left -= slice
            collect(self.state, self.ports)
            if not self.state.running:
                break
        return Tick.BEAT

    def beat_once(mut self) -> BeatOutcome:
        """One heartbeat, and what its reply asks for."""
        self.state.book.flush(self.ports)
        collect(self.state, self.ports)
        var cert = self.ports.current()
        if cert.kind == CertState.ENROLLED:
            self.state.waiting_for = Optional[String]()
        else:
            if not self.state.waiting_for or self.state.waiting_for.value() != cert.waiting_for:
                self.ports.line("not enrolled: waiting for " + cert.waiting_for)
                self.state.waiting_for = Optional[String](cert.waiting_for.copy())
            return BeatOutcome.not_enrolled()
        var beat: Heartbeat
        try:
            beat = self._facts()
        except e:
            self.ports.line("error: no heartbeat: the installed services cannot be read: " + String(e))
            return BeatOutcome.no_facts()
        var fitted: Fitted
        try:
            fitted = fit(beat^)
        except oversize:
            var refusal = LinkError.too_large(oversize^)
            self.ports.line("error: " + String(refusal))
            return BeatOutcome.not_sent(refusal^)
        var reply: Reply
        try:
            reply = self.ports.heartbeat(cert.identity.value(), fitted.beat)
        except e:
            self.ports.line("error: " + String(e))
            return BeatOutcome.not_sent(e^)
        take(self.state, self.ports, reply^)
        return BeatOutcome.sent()

    def _facts(mut self) raises IoError -> Heartbeat:
        """The heartbeat: every installed service, from its step record and the observer."""
        var installed = self.ports.installed()
        var names = SortedMap[Version]()
        for i in range(len(installed)):
            var name = String(installed[i].name.as_str())
            if names.contains(name):
                raise IoError.own(IoError.INVALID_DATA, "the step records name " + name + " twice")
            names.put(name, installed[i].version.copy())
        var seen = SortedMap[Bool]()
        for i in range(self.state.seen.size()):
            if names.contains(self.state.seen.keys[i]):
                seen.put(self.state.seen.keys[i].copy(), True)
        self.state.seen.replace_with(seen^)
        self.state.installed.replace_with(names^)
        var absent = SortedMap[Version]()
        var absent_keys = self.state.absent.keys.copy()
        var absent_values = self.state.absent.values.copy()
        for i in range(len(absent_keys)):
            if not self.state.installed.contains(absent_keys[i]):
                absent.put(absent_keys[i].copy(), absent_values[i].copy())
        self.state.absent.replace_with(absent^)
        var now = self.ports.unix_secs()
        var services = List[ServiceFacts]()
        for i in range(len(installed)):
            ref recorded = installed[i]
            var name = recorded.name.copy()
            var key = String(name.as_str())
            var fresh = not self.state.seen.contains(key)
            self.state.seen.put(key, True)
            if fresh and recorded.last_result:
                recover(self.state, self.ports, name, recorded.last_result.value().copy(), now)
            var observation = self.ports.observe(name)
            var health_reason = Optional[String]()
            if observation.health_detail and is_reason_token(observation.health_detail.value()):
                health_reason = observation.health_detail.copy()
            var running = Optional[Version]()
            if (
                self.state.running
                and self.state.running.value().service == name
                and self.state.running.value().order.verb.kind != Verb.CLEAR_RECORD
            ):
                running = Optional[Version](self.state.running.value().target.copy())
            var deferred = Optional[DeferredReport]()
            if self.state.advertised.has(Feature.DEFERRED_V1):
                var held = self.state.book.get(name, now, self.ports)
                if held:
                    deferred = held.value().report(now)
            var updating = recorded.updating.copy()
            if running:
                updating = running.copy()
            var local_halt = Optional[LocalHalt]()
            var held_halt = self.ports.holding(name)
            if held_halt:
                local_halt = Optional[LocalHalt](LocalHalt.at(held_halt.value(), now))
            var deferring = Optional[VerifyDeferrals]()
            if recorded.deferring:
                deferring = Optional[VerifyDeferrals](VerifyDeferrals.at(recorded.deferring.value().copy(), now))
            services.append(
                ServiceFacts(
                    name=name^,
                    version=recorded.version.copy(),
                    health=observation.health.copy(),
                    updating=updating^,
                    last_update=reported(self.state, recorded.name),
                    deferred=deferred^,
                    health_detail=observation.health_detail.copy(),
                    observed=Optional[Observed](Observed(liveness=observation.liveness.copy(), version=observation.version.copy())),
                    record_try=recorded.record_try.copy(),
                    installer=recorded.installer.copy(),
                    drift=observation.drift.copy(),
                    local_halt=local_halt^,
                    health_reason=health_reason^,
                    health_body=observation.health_body.copy(),
                    restarts=observation.restarts.copy(),
                    deferring=deferring^,
                )
            )
        # A service the step records do not list whose order ended (an install that ended before it placed anything, or a
        # service that left the records while its order ran) is listed absent at the order's target, with its verdict while
        # one is to be sent and with none once the coordinator has acknowledged it, which then reads the entry as still
        # reporting that verdict (`verdict-acks-v1`): it does not order the same target again as if it had never heard of the
        # service.
        var unlisted_names = List[ServiceName]()
        var unlisted_targets = List[Version]()
        for i in range(self.state.absent.size()):
            try:
                unlisted_names.append(ServiceName.parse(self.state.absent.keys[i]))
                unlisted_targets.append(self.state.absent.values[i].copy())
            except:
                pass
        for i in range(len(unlisted_names)):
            services.append(
                absent_facts(self.state, self.ports, unlisted_names[i].copy(), unlisted_targets[i].copy(), now)
            )
        var renewal = self.ports.renewal()
        var clipped = Optional[String]()
        if renewal.last_renew_error:
            var text = clip_renew_error(renewal.last_renew_error.value())
            if text.byte_length() > 0:
                clipped = Optional[String](String(text))
        var installers = self.config.installers.copy()
        var repositories = Optional[RepositoriesReport]()
        if self.ports.repositories_present():
            installers = self.ports.installers()
            repositories = Optional[RepositoriesReport](self.ports.report_repositories())
        var facts_generation = Optional[UInt64]()
        if self.ports.facts_present():
            facts_generation = self.ports.generation()
        return Heartbeat(
            platform=self.config.platform.copy(),
            agent_version=self.config.agent_version.copy(),
            features=announced(self.ports, self.state.advertised),
            services=services^,
            sent_unix=now,
            renewal=Renewal(cert_not_after_unix=renewal.cert_not_after_unix.copy(), last_renew_error=clipped^),
            trusted_root=self.ports.trusted_root(),
            installers=installers^,
            repositories=repositories^,
            facts_generation=facts_generation^,
        )
