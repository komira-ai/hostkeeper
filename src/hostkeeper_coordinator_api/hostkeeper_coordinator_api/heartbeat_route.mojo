# =============================================================================
# heartbeat_route.mojo -- `POST /v1/heartbeat`, the frozen JSON route of the agents, and the work both transports share.
# =============================================================================
#
# The port of `BeatCaller`, `BeatRefused`, `beat_caller`, `beat`, `beat_refusal` and `heartbeat` of crates/hostkeeper-coordinator/src/http.rs,
# and of `Coordinator::final_report` of service_enrollment.rs. The gRPC `Heartbeat` of agent.mojo calls `beat_caller` and `beat` too, so what
# is read, counted and answered is decided in one place.
#
# The caller is the host its client certificate names: first an updater of the farm CA (by its subjectAltNames), else a host the
# enrollment issued it to; the deny rows of the enrollment then say whether the host is admitted, retiring (heard for its final report only) or
# denied, for any identity. Without an enrollment every heartbeat is admitted.
#
# Differences from the Rust:
#   * The seams a heartbeat is decided over are made from the `Api` at each call (`EnrolledSeams` over `seams_of`), where the Rust
#     coordinator holds them.
#   * `settle_maintenance` (the maintenance turn of a host) is a seam the fleet's heartbeat runs itself, so it is not called here.
#   * `final_report` forgets the host's operator keys, host prerequisites, SSH report and service health, the reports this package ports; the
#     reports of hosts' serial console and health (step H12) are not kept, so they are not forgotten.
#   * A refusal is not logged here.
# =============================================================================

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_oidc import Clock, KeySource, SpentJtis
from hostkeeper_wire.heartbeat_read import HeartbeatRead, read_heartbeat
from hostkeeper_wire.identity import Identity, identity_of as farm_identity_of
from hostkeeper_wire.wire import Heartbeat, MAX_HEARTBEAT_BYTES

from hostkeeper_coordinator_fleet.heartbeat import Answered, HeartbeatRefused, heartbeat, heartbeat_with_orders, reply_to
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.seams import Noted, Turn
from hostkeeper_coordinator_enrollment.identity import Admission

from hostkeeper_coordinator_api.answers import error_answer, json_answer
from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolled_seams import EnrolledSeams
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.operator_support import seams_of
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Peer

comptime DENIED: StaticString = "denied"
"""The token a denied host is refused with."""


struct BeatCaller(Copyable, Movable):
    """The host a heartbeat comes from, as its client certificate and its deny row say."""

    var identity: Identity
    """The host the certificate names, with its role."""
    var retiring: Bool
    """Whether the host retires: its heartbeat is heard for its final report only."""

    def __init__(out self, var identity: Identity, retiring: Bool):
        self.identity = identity^
        self.retiring = retiring


struct BeatRefused(Copyable, Equatable, Movable, Writable):
    """Why a heartbeat was not answered. Both transports say it in their own words."""

    comptime FORBIDDEN: UInt8 = 0
    """No client certificate, or one that names no updater."""
    comptime DENIED: UInt8 = 1
    """The host is denied, or retiring and heard for its final report only."""
    comptime BAD_REQUEST: UInt8 = 2
    """The heartbeat is not one the coordinator reads, or lists no service it can attribute."""

    var kind: UInt8

    def __init__(out self, kind: UInt8):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.FORBIDDEN:
            writer.write("forbidden")
        elif self.kind == Self.DENIED:
            writer.write("denied")
        else:
            writer.write("bad_request")


def beat_caller[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], peer: Peer) raises BeatRefused -> BeatCaller:
    """The caller of a heartbeat from `peer`: the host its certificate names, and whether it retires. Raises `FORBIDDEN` for no
    certificate or one that is no updater's, and `DENIED` for a host whose deny row is final."""
    if not peer.der:
        raise BeatRefused(BeatRefused.FORBIDDEN)
    var identity = Optional[Identity]()
    try:
        identity = Optional[Identity](farm_identity_of(peer.der.value(), api.coordinator.core.prefixes))
    except:
        var admitted = Optional[Admission]()
        try:
            admitted = Optional[Admission](api.enrolled.admit(Span(peer.der.value())))
        except:
            raise BeatRefused(BeatRefused.FORBIDDEN)
        if admitted.value().kind == Admission.UNKNOWN:
            raise BeatRefused(BeatRefused.FORBIDDEN)
        identity = admitted.value().identity.copy()
    if not identity:
        raise BeatRefused(BeatRefused.FORBIDDEN)
    var admission = api.enrolled.admission(identity.value().host_id)
    if admission.kind == Admission.DENIED and not admission.retiring:
        raise BeatRefused(BeatRefused.DENIED)
    return BeatCaller(identity.take(), admission.kind == Admission.DENIED)


def beat[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](
    mut api: Api[B, E, K, S, C], var caller: BeatCaller, bytes: List[UInt8], var typed: Optional[TrustedRootSaid]
) raises BeatRefused -> Answered:
    """Reads the heartbeat in `bytes` from `caller` and answers it: the one path both the JSON route and the gRPC `Heartbeat` take once
    the body is read. The optional facts and the `services` list that were bad are counted and the rest is answered. A retiring host is
    heard for its final report and then refused. With `typed`, what the gRPC heartbeat said of the host's trusted root, the operator's
    order for the host, or the update as a typed order, comes beside the answer; the JSON route passes none. Raises `BAD_REQUEST` for
    bytes that are no heartbeat, or one that lists no service and has no legacy service to stand for, and `DENIED` for a retiring host."""
    var read: HeartbeatRead
    try:
        read = read_heartbeat(bytes, api.coordinator.core.legacy)
    except:
        raise BeatRefused(BeatRefused.BAD_REQUEST)
    var who = caller.identity.copy()
    if read.services_dropped:
        api.coordinator.core.note_services_dropped(who, read.services_dropped.value())
    if read.extras_dropped:
        _ = api.coordinator.core.note_extras_dropped(who, read.extras_dropped.value(), read.extras_dropped_facts.copy())
    var beat = read.beat.copy()
    if caller.retiring:
        _ = final_report(api, caller.identity^, beat^)
        raise BeatRefused(BeatRefused.DENIED)
    var seams = EnrolledSeams[E](seams_of(api))
    try:
        if typed:
            return heartbeat_with_orders(api.coordinator.core, seams, caller.identity^, beat^, typed.take())
        return Answered(heartbeat(api.coordinator.core, seams, caller.identity^, beat^), Optional[Order]())
    except:
        raise BeatRefused(BeatRefused.BAD_REQUEST)


def beat_refusal(why: BeatRefused) -> ApiResponse:
    """The JSON route's answer to a refused heartbeat."""
    if why.kind == BeatRefused.FORBIDDEN:
        return error_answer(403, String("forbidden"))
    if why.kind == BeatRefused.DENIED:
        return error_answer(403, String(DENIED))
    return error_answer(400, String("bad_request"))


def heartbeat_answer[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], var request: ApiRequest) -> ApiResponse:
    """`POST /v1/heartbeat`: the caller is admitted before the body is read, a body over `MAX_HEARTBEAT_BYTES` is a bad request, and
    an answered heartbeat is 200 with the answer's JSON."""
    var caller: BeatCaller
    try:
        caller = beat_caller(api, request.peer)
    except why:
        return beat_refusal(why)
    if len(request.body) > MAX_HEARTBEAT_BYTES:
        return beat_refusal(BeatRefused(BeatRefused.BAD_REQUEST))
    try:
        var answered = beat(api, caller^, request.body, Optional[TrustedRootSaid]())
        return json_answer(200, answered.answer.write())
    except why:
        return beat_refusal(why)


def final_report[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], who: Identity, var beat: Heartbeat) -> Bool:
    """The final report of a retiring host: its heartbeat is heard as any other, and no order is made for it. When its update record is
    final (no service updating, no order outstanding), the host is forgotten, which frees the update slot it held, and its deny row is
    made final, so its later heartbeats are refused unread. What it said of its trusted root is not kept. Returns whether it was
    released."""
    var host = who.host_id.copy()
    var seams = EnrolledSeams[E](seams_of(api))
    api.coordinator.core.lock_fleet(seams)
    var now = api.coordinator.core.now()
    api.coordinator.core.tend_store(now)
    var state = api.coordinator.core.take_state()
    var basis = seams.basis_of(host, api.coordinator.core.services.copy(), api.coordinator.core.in_group_mode())
    var kept = Noted()
    _ = reply_to(
        api.coordinator.core, seams, state, who, beat^, False, Turn(Turn.HOLD), TrustedRootSaid(), basis, now, kept
    )
    api.coordinator.core.put_state(state^)
    api.coordinator.core.unlock_fleet()
    seams.keep_noted(host, kept^)
    api.coordinator.core.lock_fleet(seams)
    var settled = api.coordinator.core.take_state()
    var released = settled.release_if_final(host, api.coordinator.core.now())
    api.coordinator.core.put_state(settled^)
    api.coordinator.core.unlock_fleet()
    if released:
        api.coordinator.core.running.forget(host)
        api.keys.forget(host)
        api.prerequisites.forget(host)
        api.ssh_reports.forget(host)
        api.coordinator.service_health.reports.forget(host.as_str())
        api.enrolled.retire_host(host)
    return released
