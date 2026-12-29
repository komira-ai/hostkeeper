# =============================================================================
# beat.mojo -- a heartbeat as the fleet's rows keep it.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/beat.rs (docs/design/coordinator-multi-instance.md, sections 5.1
# and 5.2): what a backend that other coordinators share writes for each heartbeat this one answers
# (`Backend.keep_beat`), so whichever instance hears a host's next beat finds the host's row, its bakes and its
# outstanding orders where the last one left them. Nothing here decides.
#
# `bake::counts` of the Rust (crates/hostkeeper-coordinator/src/bake.rs) is a function of the beat alone and belongs to
# the step that ports the bakes; `beat_counts` is it, written here for `HostBeat.of` until then, and that step imports it.
# The kept beat's bytes are `Heartbeat.write()`'s text.
# =============================================================================

from hostkeeper_wire.identity import Identity
from hostkeeper_wire.wire import Health, Heartbeat


def beat_counts(beat: Heartbeat) -> Bool:
    """`bake::counts`: whether `beat` counts toward a bake: healthy, not updating and not waiting for a promotion."""
    return beat.health == Health.HEALTHY and not beat.updating and not beat.promotion_pending


struct ServiceSaid(Copyable, Equatable, Movable, Writable):
    """What one heartbeat says of one service of the host."""

    var service: String
    """The service, by name."""
    var version: String
    """The version the host reports of it."""
    var counts: Bool
    """Whether the beat counts toward the bake of that version (`beat_counts`)."""
    var runs: Bool
    """Whether the host runs that version, rather than holding an absent copy of it: an update or install ordered to that
    version is then done."""

    def __init__(out self, var service: String, var version: String, counts: Bool, runs: Bool):
        self.service = service^
        self.version = version^
        self.counts = counts
        self.runs = runs

    def __eq__(self, other: Self) -> Bool:
        return (
            self.service == other.service
            and self.version == other.version
            and self.counts == other.counts
            and self.runs == other.runs
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "ServiceSaid { service: ",
            self.service,
            ", version: ",
            self.version,
            ", counts: ",
            self.counts,
            ", runs: ",
            self.runs,
            " }",
        )


def _said(service: String, beat: Heartbeat) -> ServiceSaid:
    """What `beat`, the host's word of `service`, says of it."""
    return ServiceSaid(service.copy(), beat.version.as_str(), beat_counts(beat), beat.health != Health.ABSENT)


struct HostBeat(Copyable, Movable):
    """One heartbeat of one host, as the fleet's rows keep it."""

    var host_id: String
    """The host its certificate names."""
    var role: String
    """The role its certificate names."""
    var beat: List[UInt8]
    """The heartbeat, as the coordinator read it (the JSON of `hostkeeper_wire.wire`)."""
    var sent_unix: Int64
    """The host's own clock when it made the beat, in unix seconds; 0 for an agent that sends none, whose beats are then
    kept in the order they arrive."""
    var services: List[ServiceSaid]
    """Each service the beat names, once: the legacy service's top level first, then the beat's list in its order. A
    service named twice is kept as it was named first."""

    def __init__(
        out self,
        var host_id: String,
        var role: String,
        var beat: List[UInt8],
        sent_unix: Int64,
        var services: List[ServiceSaid],
    ):
        self.host_id = host_id^
        self.role = role^
        self.beat = beat^
        self.sent_unix = sent_unix
        self.services = services^

    @staticmethod
    def of(who: Identity, beat: Heartbeat, legacy: Optional[String]) -> HostBeat:
        """`beat` of the host `who`, whose top level is the service `legacy` when one is named."""
        var said = List[ServiceSaid]()
        if legacy:
            said.append(_said(legacy.value(), beat))
        if beat.services:
            for one in beat.services.value():
                said.append(_said(one.name, one.as_heartbeat(beat.platform)))
        var services = List[ServiceSaid]()
        for one in said:
            var seen = False
            for kept in services:
                if kept.service == one.service:
                    seen = True
            if not seen:
                services.append(one.copy())
        var bytes = List[UInt8]()
        for byte in beat.write().as_bytes():
            bytes.append(byte)
        var sent = Int64(0)
        if beat.sent_unix:
            var at = beat.sent_unix.value()
            sent = Int64.MAX if at > UInt64(Int64.MAX) else Int64(at)
        return HostBeat(who.host_id.as_str(), who.role.name(), bytes^, sent, services^)
