# =============================================================================
# proto_map.mojo -- the loop's heartbeat as the heartbeat request of the
# agent's protobuf wire, and its response as the loop's reply.
# =============================================================================
#
# The port of the kept parts of crates/hostkeeper-link/src/proto_map.rs:
# every conversion between the loop's types and the generated messages of
# the agent module of `hostkeeper_proto`, in one place, for `GrpcMtlsLink`. It keeps the
# semantics of `wire_map`, which does the same for the JSON route.
#
# Out. The request names the platform and the agent (`hostkeeper` and its
# version), announces the features, and lists every installed service, which
# is sent even when there is none. Of a service, the name, version, health,
# running update, verdict and deferral go out; the installer goes out as
# `installer` when there is one; the repositories report goes out as
# `repositories`; the observer's detail and the health detail have no field
# and do not. A drift goes out as `drift`; one whose string is outside a
# package version's grammar is left out, and the beat is sent without it. Of a
# verdict, the target, outcome, phase, class, reason, order id and try go out,
# and so do the forced flag and the detail, which this message has fields for.
# A deferred verdict has no outcome here: the service's `deferred` report says
# it, so its `last_update` is left out. A service name or a version outside the
# wire's grammars cannot be sent, and the heartbeat is refused by name
# (`Unsendable`), never sent without it. The daemon's trusted root goes out as
# its age and reason (`TRUSTED_ROOT_REASON_NONE` for a root that needs no
# attention); a heartbeat with no report of the root leaves the age out and the
# reason unspecified, which the coordinator reads as unknown. The installers go
# out as `installers`. The generation of the facts the daemon's facts file
# holds goes out as `facts_generation` when there is one. A service's halt goes
# out as `local_halt`, its deferring `verify` as `step`, and its restarts as
# `restarts`.
#
# In. The advertised features the daemon knows, and the halt clear generations
# of the services the daemon could run (a name outside its grammar names none),
# in the order of the service names. The `acks` are the verdicts the
# coordinator stored, each kept when the daemon's grammars read its service
# name and order id and dropped otherwise. An order is the loop's when its verb
# is `update`, `force_rollback`, `force`, `install`, `uninstall`, `abort` or
# `clear_record` and the daemon's grammars read every word of it. The
# `repositories` set is kept as decoded, with no check of it: the daemon judges
# it. An `update`, `force_rollback`, `force` or `install` carries the `target`
# entry as decoded (see `Entry`), with no check of it. Any other order (a verb
# the daemon does not run, no verb, or a word the daemon cannot read) is not
# run: it is returned beside the reply (`ProtoMapped`), with why, for the link
# to log. The `facts` are kept as decoded, their labels by key, with no check
# of them: the daemon writes them.
#
# Not ported (README, "Not ported"): the reports and sinks of the capability
# words the first Mojo daemon does not announce (operator keys, ssh,
# prerequisites, maintenance, host health, the remote login probe, full disk
# access, the BMC and the serial console).
# =============================================================================

from hostkeeper_config import ServiceName, Version, debug_str
from hostkeeper_hook import Class, Phase
from hostkeeper_proto.agent import (
    AgentInfo,
    CommitState,
    DeferredReport as PbDeferred,
    DriftReport,
    FailureClass,
    FailurePhase,
    FullDiskAccess,
    Health as PbHealth,
    HeartbeatRequest,
    HeartbeatResponse,
    LocalHalt as PbLocalHalt,
    Order as PbOrder,
    Outcome as PbOutcome,
    Platform as PbPlatform,
    RepositoriesReport as PbRepositoriesReport,
    RepositoryRefusal as PbRepositoryRefusal,
    ServiceBeat as PbServiceBeat,
    StepDeferrals,
    StepRun,
    TrustedRootReason,
    UpdateResult as PbUpdateResult,
)
from hostkeeper_proto.release import Target as PbTarget
from hostkeeper_wire.version import Version as WireVersion
from hostkeeper_wire.wire_report import is_drift_version, is_service_name

from hostkeeper_link.beat import (
    AGENT_NAME,
    Heartbeat,
    LocalHalt,
    Platform,
    RootReason,
    ServiceFacts,
    VerifyDeferrals,
)
from hostkeeper_link.host_facts import Label, PushedFacts
from hostkeeper_link.names import PackageDigest
from hostkeeper_link.order import (
    DeferredReport,
    Entry,
    Order,
    OrderResult,
    Outcome,
    Reply,
    Target,
    Verb,
)
from hostkeeper_link.ports import Drift, Unsendable
from hostkeeper_link.repositories import PushedSet, RepositoriesReport
from hostkeeper_link.words import Feature, Health
from hostkeeper_link.wire_map import (
    acknowledged,
    digest_of,
    order_id_of,
    service_of,
    version_of,
)


comptime NOT_RUN: StaticString = (
    "the daemon runs only update, force, install, uninstall, abort, clear_record and maintain orders"
)
"""Why an order whose verb the daemon does not run, or that has none, is not run. The sentence is the Rust one: it
names `maintain` as the Rust daemon does, though the first Mojo daemon does not run that order."""
comptime NOT_READ: StaticString = "its service, version, order id or digest is not one the daemon reads"
"""Why an order whose words the daemon's grammars refuse is not run."""

comptime _VERB_UPDATE: Int = 1
comptime _VERB_INSTALL: Int = 2
comptime _VERB_FORCE_ROLLBACK: Int = 3
comptime _VERB_FORCE: Int = 4
comptime _VERB_UNINSTALL: Int = 5
comptime _VERB_ABORT: Int = 6
comptime _VERB_CLEAR_RECORD: Int = 8


# =============================================================================
# Out: the loop's heartbeat as the protobuf request.
# =============================================================================


def heartbeat(beat: Heartbeat) raises Unsendable -> HeartbeatRequest:
    """The heartbeat `beat` as the protobuf request.

    Raises `Unsendable` for a service name or a version outside the wire's grammars.
    """
    var agent_version = _version(beat.agent_version)
    var services = List[PbServiceBeat]()
    for i in range(len(beat.services)):
        services.append(_service(beat.services[i]))
    var features = List[String]()
    for i in range(len(beat.features)):
        features.append(String(beat.features[i].as_str()))
    var repositories = Optional[PbRepositoriesReport]()
    if beat.repositories:
        repositories = Optional[PbRepositoriesReport](_repositories_report(beat.repositories.value()))
    var root_age = Optional[UInt64]()
    var root_reason = TrustedRootReason(TrustedRootReason.TRUSTED_ROOT_REASON_UNSPECIFIED)
    if beat.trusted_root:
        root_age = beat.trusted_root.value().age_secs.copy()
        root_reason = TrustedRootReason(TrustedRootReason.TRUSTED_ROOT_REASON_NONE)
        if beat.trusted_root.value().reason:
            root_reason = _root_reason(beat.trusted_root.value().reason.value())
    return HeartbeatRequest(
        _platform(beat.platform),
        Optional[AgentInfo](AgentInfo(String(AGENT_NAME), agent_version^)),
        features^,
        services^,
        Optional[UInt64](beat.sent_unix),
        beat.renewal.cert_not_after_unix.copy(),
        beat.renewal.last_renew_error.copy(),
        root_age^,
        root_reason,
        beat.installers.copy(),
        repositories^,
        beat.facts_generation.copy(),
        None,  # remote_login_probe: not ported
        None,  # operator_keys: not ported
        None,  # prerequisites: not ported
        None,  # ssh: not ported
        None,  # bmc: not ported
        None,  # maintenance: not ported
        FullDiskAccess(FullDiskAccess.FULL_DISK_ACCESS_UNSPECIFIED),
        None,  # serial_console: not ported
        None,  # health: not ported
    )


def _repositories_report(report: RepositoriesReport) -> PbRepositoriesReport:
    """The repositories report as `repositories`."""
    var refused = Optional[PbRepositoryRefusal]()
    if report.refused:
        ref refusal = report.refused.value()
        refused = Optional[PbRepositoryRefusal](
            PbRepositoryRefusal(refusal.generation, refusal.digest.copy(), refusal.reason.copy())
        )
    return PbRepositoriesReport(report.generation, report.digest.copy(), refused^)


def _root_reason(reason: RootReason) -> TrustedRootReason:
    """A trusted root's reason."""
    if reason == RootReason.STALE:
        return TrustedRootReason(TrustedRootReason.TRUSTED_ROOT_REASON_STALE)
    if reason == RootReason.MISSING:
        return TrustedRootReason(TrustedRootReason.TRUSTED_ROOT_REASON_MISSING)
    return TrustedRootReason(TrustedRootReason.TRUSTED_ROOT_REASON_UNPARSEABLE)


def _service(facts: ServiceFacts) raises Unsendable -> PbServiceBeat:
    """One installed service."""
    var name = facts.name.as_str()
    if not is_service_name(name):
        raise Unsendable.service_name(name)
    var last_update = Optional[PbUpdateResult]()
    if facts.last_update:
        last_update = _verdict(facts.last_update.value())
    var deferred = Optional[PbDeferred]()
    if facts.deferred:
        deferred = Optional[PbDeferred](_deferral(facts.deferred.value()))
    var version = _version(facts.version)
    var updating = Optional[String]()
    if facts.updating:
        updating = Optional[String](_version(facts.updating.value()))
    var drift = Optional[DriftReport]()
    if facts.drift:
        drift = _drift(facts.drift.value())
    var local_halt = Optional[PbLocalHalt]()
    if facts.local_halt:
        local_halt = Optional[PbLocalHalt](_local_halt(facts.local_halt.value()))
    var step = Optional[StepRun]()
    if facts.deferring:
        step = Optional[StepRun](_deferring(facts.deferring.value()))
    return PbServiceBeat(
        name^,
        version^,
        _health(facts.health),
        last_update^,
        updating^,
        step^,
        CommitState(CommitState.COMMIT_STATE_UNSPECIFIED),
        Dict[String, UInt64](),
        False,  # promotion_pending
        deferred^,
        None,  # pinned
        facts.record_try.copy(),
        facts.installer.copy(),
        drift^,
        local_halt^,
        facts.health_reason.copy(),
        facts.health_body.copy(),
        facts.restarts.copy(),
    )


def _deferring(deferring: VerifyDeferrals) -> StepRun:
    """The deferrals of a running `verify` as `step`: the step `verify`, its run, and `deferrals`."""
    var reason = Optional[String]()
    if deferring.reason:
        reason = Optional[String](deferring.reason.value().as_str())
    return StepRun(
        String("verify"),
        deferring.attempt,
        Optional[StepDeferrals](
            StepDeferrals(deferring.count, reason^, deferring.detail.copy(), deferring.since_unix.copy())
        ),
    )


def _local_halt(halt: LocalHalt) -> PbLocalHalt:
    """A halt the host holds as `local_halt`."""
    var reason = Optional[String]()
    if halt.reason:
        reason = Optional[String](halt.reason.value().as_str())
    return PbLocalHalt(reason^, halt.generation, halt.age_secs.copy())


def _drift(drift: Drift) -> Optional[DriftReport]:
    """A drift as `drift`; none for one whose string is outside the grammar of a package version, which is dropped as
    the beat drops its other optional facts, never refusing the heartbeat."""
    if not _good(drift.found) or not _good(drift.recorded):
        return Optional[DriftReport]()
    return Optional[DriftReport](DriftReport(drift.found.copy(), drift.recorded.copy()))


def _good(text: Optional[String]) -> Bool:
    """Whether `text` is absent or a package version."""
    if not text:
        return True
    return is_drift_version(text.value())


def _verdict(result: OrderResult) raises Unsendable -> Optional[PbUpdateResult]:
    """A verdict as `last_update`: none for a deferral, which `deferred` says."""
    if result.outcome.kind == Outcome.DEFERRED:
        return Optional[PbUpdateResult]()
    var outcome = PbOutcome(PbOutcome.OUTCOME_FAILED)
    if result.outcome.kind == Outcome.SUCCEEDED:
        outcome = PbOutcome(PbOutcome.OUTCOME_SUCCEEDED)
    var phase = FailurePhase(FailurePhase.FAILURE_PHASE_UNSPECIFIED)
    if result.phase:
        phase = _phase(result.phase.value())
    var class_ = FailureClass(FailureClass.FAILURE_CLASS_UNSPECIFIED)
    if result.class_:
        class_ = _class(result.class_.value())
    var reason = String("")
    if result.reason:
        reason = result.reason.value().as_str()
    var target = _version(result.target)
    return Optional[PbUpdateResult](
        PbUpdateResult(
            target^,
            outcome,
            phase,
            class_,
            reason^,
            None,  # started_unix
            Optional[UInt64](result.order.order_try),
            Optional[String](result.order.id.as_str()),
            result.forced,
            result.detail.copy(),
            result.log_tail.copy(),
        )
    )


def _deferral(report: DeferredReport) raises Unsendable -> PbDeferred:
    """A deferral while its retry time is ahead."""
    return PbDeferred(_version(report.target), report.reason.as_str(), report.retry_after_secs)


def _version(version: Version) raises Unsendable -> String:
    """A version in the wire's grammar, which is narrower than the daemon's."""
    try:
        _ = WireVersion.parse(version.as_str())
    except:
        raise Unsendable.version(version.as_str())
    return version.as_str()


def _platform(platform: Platform) -> PbPlatform:
    if platform == Platform.LINUX_X86_64:
        return PbPlatform(PbPlatform.PLATFORM_LINUX_X86_64)
    if platform == Platform.LINUX_ARM64:
        return PbPlatform(PbPlatform.PLATFORM_LINUX_ARM64)
    return PbPlatform(PbPlatform.PLATFORM_DARWIN_ARM64)


def _health(health: Health) -> PbHealth:
    if health == Health.HEALTHY:
        return PbHealth(PbHealth.HEALTH_HEALTHY)
    if health == Health.UNHEALTHY:
        return PbHealth(PbHealth.HEALTH_UNHEALTHY)
    return PbHealth(PbHealth.HEALTH_ABSENT)


def _phase(phase: Phase) -> FailurePhase:
    if phase == Phase.BEFORE_COMMIT:
        return FailurePhase(FailurePhase.FAILURE_PHASE_BEFORE_COMMIT)
    if phase == Phase.GATE_RELEASE:
        return FailurePhase(FailurePhase.FAILURE_PHASE_GATE_RELEASE)
    if phase == Phase.GATE_ENVIRONMENT:
        return FailurePhase(FailurePhase.FAILURE_PHASE_GATE_ENVIRONMENT)
    if phase == Phase.AFTER_COMMIT:
        return FailurePhase(FailurePhase.FAILURE_PHASE_AFTER_COMMIT)
    return FailurePhase(FailurePhase.FAILURE_PHASE_HALT)


def _class(class_: Class) -> FailureClass:
    if class_ == Class.RELEASE:
        return FailureClass(FailureClass.FAILURE_CLASS_RELEASE)
    return FailureClass(FailureClass.FAILURE_CLASS_ENVIRONMENT)


# =============================================================================
# In: the protobuf response as the loop's reply.
# =============================================================================


struct Dropped(Copyable, Equatable, Movable):
    """An order of the response that the loop is not given, and why."""

    var what: String
    """What it is, for the log: the verb and the order id."""
    var why: String
    """`NOT_RUN` or `NOT_READ`."""

    def __init__(out self, var what: String, var why: String):
        self.what = what^
        self.why = why^

    def __eq__(self, other: Self) -> Bool:
        return self.what == other.what and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct ProtoMapped(Movable):
    """The loop's reply of a response, and the order of the response the loop is not given."""

    var reply: Reply
    var dropped: Optional[Dropped]

    def __init__(out self, var reply: Reply, var dropped: Optional[Dropped]):
        self.reply = reply^
        self.dropped = dropped^


def reply(response: HeartbeatResponse) -> ProtoMapped:
    """The response as the loop's reply."""
    var out = Reply()
    for i in range(len(response.features)):
        var feature = Feature.parse(response.features[i])
        if feature:
            out.features.append(feature.value().copy())
    var names = List[String]()
    for item in response.halt_generations.items():
        names.append(item.key.copy())
    names = _sorted(names^)
    for i in range(len(names)):
        var service = service_of(names[i])
        if service:
            try:
                var generation = response.halt_generations[names[i]]
                out.halt_generations.append((service.value().copy(), generation))
            except:
                pass
    for i in range(len(response.acks)):
        var ack = acknowledged(response.acks[i].service, response.acks[i].order_id, response.acks[i].order_try)
        if ack:
            out.acknowledged.append(ack.value().copy())
    if response.repositories:
        ref pushed = response.repositories.value()
        out.repositories = Optional[PushedSet](
            PushedSet(pushed.generation, pushed.digest.copy(), pushed.entries.copy())
        )
    if response.facts:
        ref facts = response.facts.value()
        # The labels come in the byte order of their keys, by key.
        var keys = List[String]()
        for item in facts.labels.items():
            keys.append(item.key.copy())
        keys = _sorted(keys^)
        var labels = List[Label]()
        for i in range(len(keys)):
            try:
                labels.append(Label(keys[i], facts.labels[keys[i]]))
            except:
                pass
        out.facts = Optional[PushedFacts](
            PushedFacts(facts.generation, facts.host_id, facts.host_group, labels^)
        )
    out.health_written = response.health_written.copy()
    var dropped = Optional[Dropped]()
    if response.order:
        var order_of_response = _order_of(response.order.value())
        out.order = order_of_response[0].copy()
        dropped = order_of_response[1].copy()
    return ProtoMapped(out^, dropped^)


def _sorted(var names: List[String]) -> List[String]:
    """`names` in byte order."""
    for i in range(1, len(names)):
        var j = i
        while j > 0 and names[j] < names[j - 1]:
            var held = names[j].copy()
            names[j] = names[j - 1].copy()
            names[j - 1] = held^
            j -= 1
    return names^


struct _Terms(Copyable, Movable):
    """The words of a protobuf order that names a package: service, version, package digest and index digest (empty:
    none), and the entry the coordinator picked, as decoded; none when the order names none."""

    var service: String
    var version: String
    var digest: String
    var index_digest: String
    var entry: Optional[Entry]

    def __init__(
        out self,
        var service: String,
        var version: String,
        var digest: String,
        var index_digest: String,
        var entry: Optional[Entry],
    ):
        self.service = service^
        self.version = version^
        self.digest = digest^
        self.index_digest = index_digest^
        self.entry = entry^


def _entry_of(picked: Optional[PbTarget]) -> Optional[Entry]:
    """The entry the coordinator picked, kept as decoded."""
    if not picked:
        return Optional[Entry]()
    return Optional[Entry](Entry(picked.value().copy()))


def _terms_of(
    service: String, version: String, digest: String, index_digest: String, picked: Optional[PbTarget]
) -> Optional[_Terms]:
    """The terms of an order that names a package."""
    return Optional[_Terms](
        _Terms(service.copy(), version.copy(), digest.copy(), index_digest.copy(), _entry_of(picked))
    )


def _order_of(order: PbOrder) -> Tuple[Optional[Order], Optional[Dropped]]:
    """The loop's order of the protobuf order, or why it is not run."""
    var id = order.order_id.copy()
    var order_try = order.try_
    var which = order._oneof0_case
    var name = String("")
    var terms = Optional[_Terms]()
    var service = String("")
    var verb_kind = 0
    if which == _VERB_UPDATE and order.update:
        ref a = order.update.value()
        name = String("update")
        verb_kind = _VERB_UPDATE
        terms = _terms_of(a.service, a.version, a.package_digest, a.index_digest, a.target)
    elif which == _VERB_FORCE_ROLLBACK and order.force_rollback:
        ref a = order.force_rollback.value()
        name = String("force_rollback")
        verb_kind = _VERB_FORCE_ROLLBACK
        terms = _terms_of(a.service, a.version, a.package_digest, a.index_digest, a.target)
    elif which == _VERB_FORCE and order.force:
        ref a = order.force.value()
        name = String("force")
        verb_kind = _VERB_FORCE
        terms = _terms_of(a.service, a.version, a.package_digest, a.index_digest, a.target)
    elif which == _VERB_INSTALL and order.install:
        ref a = order.install.value()
        name = String("install")
        verb_kind = _VERB_INSTALL
        terms = _terms_of(a.service, a.version, a.package_digest, a.index_digest, a.target)
    elif which == _VERB_UNINSTALL and order.uninstall:
        name = String("uninstall")
        verb_kind = _VERB_UNINSTALL
        service = order.uninstall.value().service.copy()
    elif which == _VERB_ABORT and order.abort_:
        name = String("abort")
        verb_kind = _VERB_ABORT
        service = order.abort_.value().service.copy()
    elif which == _VERB_CLEAR_RECORD and order.clear_record:
        name = String("clear_record")
        verb_kind = _VERB_CLEAR_RECORD
        service = order.clear_record.value().service.copy()
    else:
        return (
            Optional[Order](),
            Optional[Dropped](Dropped(String("order ") + debug_str(id), String(NOT_RUN))),
        )
    var verb = Optional[Verb]()
    if terms:
        var target = _target(terms.value())
        if target:
            verb = Optional[Verb](_verb_of_target(verb_kind, target.value().copy()))
    else:
        var found = service_of(service)
        if found:
            verb = Optional[Verb](_verb_of_service(verb_kind, found.value().copy()))
    var order_id = order_id_of(id)
    if verb and order_id:
        return (
            Optional[Order](Order(order_id.value().copy(), order_try, verb.value().copy())),
            Optional[Dropped](),
        )
    return (
        Optional[Order](),
        Optional[Dropped](Dropped(name + " order " + debug_str(id), String(NOT_READ))),
    )


def _verb_of_target(kind: Int, var target: Target) -> Verb:
    """The verb of `kind` that acts on a package."""
    if kind == _VERB_UPDATE:
        return Verb.update(target^)
    if kind == _VERB_FORCE_ROLLBACK:
        return Verb.force_rollback(target^)
    if kind == _VERB_FORCE:
        return Verb.force(target^)
    return Verb.install(target^)


def _verb_of_service(kind: Int, var service: ServiceName) -> Verb:
    """The verb of `kind` that acts on a service alone."""
    if kind == _VERB_UNINSTALL:
        return Verb.uninstall(service^)
    if kind == _VERB_ABORT:
        return Verb.abort(service^)
    return Verb.clear_record(service^)


def _target(terms: _Terms) -> Optional[Target]:
    """What an order acts on, when the daemon's grammars read the service, version and digests. An empty index digest
    is none; a non-empty one the grammar refuses makes the order unreadable."""
    var index_digest = Optional[PackageDigest]()
    if terms.index_digest.byte_length() > 0:
        index_digest = digest_of(terms.index_digest)
        if not index_digest:
            return Optional[Target]()
    var service = service_of(terms.service)
    var version = version_of(terms.version)
    var digest = digest_of(terms.digest)
    if not (service and version and digest):
        return Optional[Target]()
    return Optional[Target](
        Target(
            service.value().copy(),
            version.value().copy(),
            digest.value().copy(),
            index_digest^,
            terms.entry.copy(),
        )
    )
