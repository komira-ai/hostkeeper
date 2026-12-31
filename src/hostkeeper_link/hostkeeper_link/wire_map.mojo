# =============================================================================
# wire_map.mojo -- the loop's heartbeat as the heartbeat of the frozen JSON
# route, and that route's answer as the loop's reply.
# =============================================================================
#
# The port of crates/hostkeeper-link/src/wire_map.rs: every conversion between
# the two families of types, in one place, for `JsonMtlsLink`.
#
# Out. The heartbeat's top level is the legacy service's on that wire; the
# daemon has none, so the top level says the daemon itself (its version,
# `healthy`, no update) and every installed service is an entry of `services`,
# which is sent even when empty. The daemon names itself in `agent` and
# announces its features in `agent_features`. Of a service, the name, version,
# health, running update, verdict and deferral go out; the observer's detail
# and the health detail have no field on this wire and do not. Of a verdict,
# the target, outcome, phase, class, reason, order id and try go out; the
# forced flag and the detail have no field. A deferred verdict has no outcome
# on this wire: the service's `deferred` report says it, so its `last_update`
# is left out. A service name or a version outside the wire's grammars cannot
# be sent, and the heartbeat is refused by name (`Unsendable`), never sent
# without it. The route is frozen, so what came after it (the trusted root,
# the installers, a service's installer, a drift, a local halt, the facts
# generation, the repositories report) is not sent on it: the gRPC route
# carries them (`proto_map`).
#
# In. The advertised features the daemon knows, and the halt clear generations
# of the services the daemon could run (a name outside its grammar names
# none). The `acks` are the verdicts the coordinator stored, by service, order
# id and try, each kept when the daemon's grammars read its service name and
# order id and dropped otherwise. An update is the loop's update order when
# the answer carries its terms (the order id, try and package digest a
# coordinator sends to an agent that announced `order-v1`) and the daemon's
# grammars read every word of it. Any other update (one with no service, the
# legacy service's; one with no terms, from a coordinator that sends none; one
# with a word the daemon cannot read) is not run, because nothing runs from a
# package whose digest the order did not name: it is returned beside the
# reply (the `update` of `Mapped`), with why, for the link to log.
# =============================================================================

from hostkeeper_config import ServiceName, Version
from hostkeeper_hook import Class, Phase
from hostkeeper_wire.answer import Answer
from hostkeeper_wire.version import Version as WireVersion
from hostkeeper_wire.wire import (
    Agent,
    AgentName,
    Health as WireHealth,
    Heartbeat as WireHeartbeat,
    Outcome as WireOutcome,
    ServiceBeat as WireServiceBeat,
    UpdateResult,
)
from hostkeeper_wire.names import Platform as WirePlatform
from hostkeeper_wire.wire_report import (
    Class as WireClass,
    DeferredReport as WireDeferred,
    OrderId as WireOrderId,
    PackageDigest as WirePackageDigest,
    Phase as WirePhase,
    Token,
    is_service_name,
)

from hostkeeper_link.beat import AGENT_NAME, Heartbeat, Platform, ServiceFacts
from hostkeeper_link.names import OrderId, PackageDigest
from hostkeeper_link.order import (
    Acknowledged,
    DeferredReport,
    Entry,
    Order,
    OrderRef,
    OrderResult,
    Outcome,
    Reply,
    Target,
    Verb,
)
from hostkeeper_link.ports import Unsendable
from hostkeeper_link.words import Feature, Health


comptime NO_SERVICE: StaticString = "it names no service"
"""Why an update names no service: it is the coordinator's legacy service."""
comptime NO_TERMS: StaticString = "it carries no order id, try or package digest"
"""Why an update without its terms is not run: nothing runs without the order's digest."""
comptime NOT_READ: StaticString = "its service, version, order id or digest is not one the daemon reads"
"""Why an update whose words the daemon's grammars refuse is not run."""
comptime LEGACY_SERVICE: StaticString = "the coordinator's legacy service"
"""How the log line names an update that names no service."""


# =============================================================================
# Out: the loop's heartbeat as the wire's.
# =============================================================================


def heartbeat(beat: Heartbeat) raises Unsendable -> WireHeartbeat:
    """The heartbeat `beat` on the JSON route.

    Raises `Unsendable` for a service name or a version outside the wire's grammars: the agent's, a service's, its
    running update's, its verdict's target or its deferral's target.
    """
    var agent_version = _version(beat.agent_version)
    var services = List[WireServiceBeat]()
    for i in range(len(beat.services)):
        services.append(_service(beat.services[i]))
    var out = WireHeartbeat(_platform(beat.platform), agent_version.copy(), WireHealth.HEALTHY)
    out.services = Optional[List[WireServiceBeat]](services^)
    var names = List[String]()
    for i in range(len(beat.features)):
        names.append(String(beat.features[i].as_str()))
    out.agent_features = names^
    # `AGENT_NAME` is a name of the wire's grammar (the test that a heartbeat names its agent).
    var agent_name = AgentName.parse(String(AGENT_NAME))
    if agent_name:
        out.agent = Optional[Agent](Agent(agent_name.value().copy(), agent_version^))
    out.sent_unix = Optional[UInt64](beat.sent_unix)
    out.cert_not_after_unix = beat.renewal.cert_not_after_unix.copy()
    out.last_renew_error = beat.renewal.last_renew_error.copy()
    return out^


def _service(facts: ServiceFacts) raises Unsendable -> WireServiceBeat:
    """One installed service."""
    var name = facts.name.as_str()
    if not is_service_name(name):
        raise Unsendable.service_name(name)
    var last_update = Optional[UpdateResult]()
    if facts.last_update:
        last_update = _verdict(facts.last_update.value())
    var updating = Optional[WireVersion]()
    if facts.updating:
        updating = Optional[WireVersion](_version(facts.updating.value()))
    var deferred = Optional[WireDeferred]()
    if facts.deferred:
        deferred = _deferral(facts.deferred.value())
    var out = WireServiceBeat(name^, _version(facts.version), _health(facts.health))
    out.last_update = last_update^
    out.updating = updating^
    out.deferred = deferred^
    out.record_try = facts.record_try.copy()
    return out^


def _verdict(result: OrderResult) raises Unsendable -> Optional[UpdateResult]:
    """A verdict as `last_update`: none for a deferral, which `deferred` says."""
    var outcome = WireOutcome.FAILED
    if result.outcome.kind == Outcome.DEFERRED:
        return Optional[UpdateResult]()
    if result.outcome.kind == Outcome.SUCCEEDED:
        outcome = WireOutcome.SUCCEEDED
    var out = UpdateResult(_version(result.target), outcome)
    if result.phase:
        out.phase = Optional[WirePhase](_phase(result.phase.value()))
    if result.class_:
        out.class_ = Optional[WireClass](_class(result.class_.value()))
    if result.reason:
        # A reason is a token of the hook contract, the grammar of the wire's token.
        out.reason = Token.parse(result.reason.value().as_str())
    # A loop's order id is one of the wire's, whose grammar is wider.
    out.order_id = WireOrderId.parse(result.order.id.as_str())
    out.order_try = Optional[UInt64](result.order.order_try)
    # The route is frozen: the detail goes over gRPC only (`proto_map`).
    return Optional[UpdateResult](out^)


def _deferral(report: DeferredReport) raises Unsendable -> Optional[WireDeferred]:
    """A deferral while its retry time is ahead."""
    var target = _version(report.target)
    var reason = Token.parse(report.reason.as_str())
    if not reason:
        return Optional[WireDeferred]()
    return Optional[WireDeferred](WireDeferred(target^, reason.value().copy(), report.retry_after_secs))


def _version(version: Version) raises Unsendable -> WireVersion:
    """A version in the wire's grammar, which is narrower than the daemon's."""
    try:
        return WireVersion.parse(version.as_str())
    except:
        raise Unsendable.version(version.as_str())


def _platform(platform: Platform) -> WirePlatform:
    if platform == Platform.LINUX_X86_64:
        return WirePlatform.LINUX_X86_64
    if platform == Platform.LINUX_ARM64:
        return WirePlatform.LINUX_ARM64
    return WirePlatform.DARWIN_ARM64


def _health(health: Health) -> WireHealth:
    if health == Health.HEALTHY:
        return WireHealth.HEALTHY
    if health == Health.UNHEALTHY:
        return WireHealth.UNHEALTHY
    return WireHealth.ABSENT


def _phase(phase: Phase) -> WirePhase:
    if phase == Phase.BEFORE_COMMIT:
        return WirePhase.BEFORE_COMMIT
    if phase == Phase.GATE_RELEASE:
        return WirePhase.GATE_RELEASE
    if phase == Phase.GATE_ENVIRONMENT:
        return WirePhase.GATE_ENVIRONMENT
    if phase == Phase.AFTER_COMMIT:
        return WirePhase.AFTER_COMMIT
    return WirePhase.HALT


def _class(class_: Class) -> WireClass:
    if class_ == Class.RELEASE:
        return WireClass.RELEASE
    return WireClass.ENVIRONMENT


# =============================================================================
# In: the wire's answer as the loop's reply.
# =============================================================================


struct Update(Copyable, Equatable, Movable):
    """An update the JSON route asked for that the loop is not given, and why."""

    var service: Optional[String]
    """The service; none for the coordinator's legacy service."""
    var version: WireVersion
    """The version it names."""
    var why: String
    """`NO_SERVICE`, `NO_TERMS` or `NOT_READ`."""

    def __init__(out self, var service: Optional[String], var version: WireVersion, var why: String):
        self.service = service^
        self.version = version^
        self.why = why^

    def __eq__(self, other: Self) -> Bool:
        var same_service = False
        if not self.service and not other.service:
            same_service = True
        elif self.service and other.service:
            same_service = self.service.value() == other.service.value()
        return same_service and self.version == other.version and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Mapped(Movable):
    """The loop's reply of an answer, and the update of the answer the loop is not given."""

    var reply: Reply
    var update: Optional[Update]

    def __init__(out self, var reply: Reply, var update: Optional[Update]):
        self.reply = reply^
        self.update = update^


def refusal_line(update: Update) -> String:
    """The line the link logs for an update that is not run: `error: the coordinator's update of <service> to
    <version> is not run: <why>`, the service named the coordinator's legacy service when it names none."""
    var whom = String(LEGACY_SERVICE)
    if update.service:
        whom = update.service.value().copy()
    return (
        String("error: the coordinator's update of ")
        + whom
        + " to "
        + update.version.as_str()
        + " is not run: "
        + update.why
    )


def reply(answer: Answer) -> Mapped:
    """The answer of the JSON route as the loop's reply."""
    var out = Reply()
    if answer.features:
        ref names = answer.features.value()
        for i in range(len(names)):
            var feature = Feature.parse(names[i])
            if feature:
                out.features.append(feature.value().copy())
    for i in range(len(answer.halts)):
        var service = service_of(answer.halts.name_at(i))
        if service:
            out.halt_generations.append((service.value().copy(), answer.halts.generation_at(i)))
    for i in range(len(answer.acks)):
        var ack = acknowledged(answer.acks[i].service, answer.acks[i].order_id.as_str(), answer.acks[i].order_try)
        if ack:
            out.acknowledged.append(ack.value().copy())
    var update = Optional[Update]()
    if answer.reply.is_update():
        var service = answer.reply.service()
        var named = answer.reply.version()
        var version = named.value().copy()
        var why = String(NOT_READ)
        var run = False
        if not service:
            why = String(NO_SERVICE)
        elif not (answer.order_id and answer.order_try and answer.package_digest):
            why = String(NO_TERMS)
        else:
            var order = _order(
                service.value(),
                version,
                answer.order_id.value(),
                answer.order_try.value(),
                answer.package_digest.value(),
            )
            if order:
                out.order = order^
                run = True
        if not run:
            update = Optional[Update](Update(service^, version^, why^))
    return Mapped(out^, update^)


def acknowledged(service: String, id: String, order_try: UInt64) -> Optional[Acknowledged]:
    """The acknowledgement of the verdict of `service` for the order `id` and try, when the daemon's grammars read
    both words; shared with the protobuf route."""
    var name = service_of(service)
    if not name:
        return Optional[Acknowledged]()
    var order_id = order_id_of(id)
    if not order_id:
        return Optional[Acknowledged]()
    return Optional[Acknowledged](
        Acknowledged(name.value().copy(), OrderRef(order_id.value().copy(), order_try))
    )


def service_of(text: String) -> Optional[ServiceName]:
    """The service name `text` is in the daemon's grammar, or none."""
    try:
        return Optional[ServiceName](ServiceName.parse(text))
    except:
        return Optional[ServiceName]()


def version_of(text: String) -> Optional[Version]:
    """The version `text` is in the daemon's grammar, or none."""
    try:
        return Optional[Version](Version.parse(text))
    except:
        return Optional[Version]()


def order_id_of(text: String) -> Optional[OrderId]:
    """The order id `text` is in the daemon's grammar, or none."""
    try:
        return Optional[OrderId](OrderId.new(text))
    except:
        return Optional[OrderId]()


def digest_of(text: String) -> Optional[PackageDigest]:
    """The package digest `text` is in the daemon's grammar, or none."""
    try:
        return Optional[PackageDigest](PackageDigest.new(text))
    except:
        return Optional[PackageDigest]()


def _order(
    service: String,
    version: WireVersion,
    id: WireOrderId,
    order_try: UInt64,
    digest: WirePackageDigest,
) -> Optional[Order]:
    """The loop's update order of the wire's words, when the daemon's grammars read every one: an order id, a service
    name and a version are narrower there than on the wire."""
    var name = service_of(service)
    var to = version_of(version.as_str())
    var package = digest_of(digest.as_str())
    var order_id = order_id_of(id.as_str())
    if not (name and to and package and order_id):
        return Optional[Order]()
    var target = Target(
        name.value().copy(),
        to.value().copy(),
        package.value().copy(),
        Optional[PackageDigest](),
        Optional[Entry](),
    )
    return Optional[Order](Order(order_id.value().copy(), order_try, Verb.update(target^)))
