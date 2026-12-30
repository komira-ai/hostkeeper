# =============================================================================
# host_cert.mojo -- what a host's last heartbeat said of its certificate, its clock and its trusted root.
# =============================================================================
#
# The port of the fields of `Node` in crates/hostkeeper-coordinator/src/fleet.rs that no decision reads (`sent_unix`,
# `cert_not_after_unix`, `last_renew_error`, `trusted_root`, `skewed_beats`), with `note_node`'s count of the heartbeats whose
# time was further than the skew bound from the coordinator's wall clock, and of `TrustedRootSaid` of trusted_root.rs.
# `Hosts.Get` and `Hosts.List` (a later step) answer them.
#
# Differences from the Rust: the pure `Node` of hostkeeper_decide has none of these fields, so they are kept here, one `HostCert`
# per host, in the fleet state; the count is kept by `FleetState.note_cert`, called where the Rust calls `note_node`.
# =============================================================================

from hostkeeper_proto.agent import TrustedRootReason

from hostkeeper_wire import Heartbeat

comptime CLOCK_SKEW_AFTER: Int = 120
"""How far a heartbeat's clock may be from the coordinator's before it counts as skewed, in seconds: the default of
`--clock-skew-secs`."""


struct TrustedRootSaid(Copyable, Movable):
    """What a heartbeat said of the host's trusted root. The default is what a heartbeat that says nothing of it is read as:
    no age, and the reason unknown."""

    var age_secs: Optional[UInt64]
    """The seconds since the root's file was last written on the host; none when the heartbeat said none."""
    var reason: TrustedRootReason
    """Why the root needs attention: `NONE` when it needs none, `UNSPECIFIED` when unknown."""

    def __init__(out self):
        self.age_secs = Optional[UInt64]()
        self.reason = TrustedRootReason(TrustedRootReason.TRUSTED_ROOT_REASON_UNSPECIFIED)

    def __init__(out self, var age_secs: Optional[UInt64], var reason: TrustedRootReason):
        self.age_secs = age_secs^
        self.reason = reason^

    def attention(self) -> Optional[String]:
        """The reason's word, when it is one that needs attention: `stale`, `missing` or `unparseable`; none for a root that
        needs none and for an unknown one."""
        var number = self.reason.number()
        if number == TrustedRootReason.TRUSTED_ROOT_REASON_STALE:
            return Optional[String](String("stale"))
        if number == TrustedRootReason.TRUSTED_ROOT_REASON_MISSING:
            return Optional[String](String("missing"))
        if number == TrustedRootReason.TRUSTED_ROOT_REASON_UNPARSEABLE:
            return Optional[String](String("unparseable"))
        return Optional[String]()


struct HostCert(Copyable, Movable):
    """What the last heartbeat of a host said of its certificate, its clock and its trusted root, and how many of the host's
    heartbeats since the coordinator started were skewed."""

    var sent_unix: Optional[UInt64]
    """The host's own clock in its last heartbeat."""
    var cert_not_after_unix: Optional[UInt64]
    """When the host's certificate ends, as it said."""
    var last_renew_error: Optional[String]
    """Why its last renewal failed, as it said."""
    var trusted_root: TrustedRootSaid
    """What it said of its trusted root."""
    var skewed_beats: UInt64
    """How many of its heartbeats since the coordinator started were skewed."""

    def __init__(out self, beat: Heartbeat, var root: TrustedRootSaid, skewed_beats: UInt64):
        self.sent_unix = beat.sent_unix.copy()
        self.cert_not_after_unix = beat.cert_not_after_unix.copy()
        self.last_renew_error = beat.last_renew_error.copy()
        self.trusted_root = root^
        self.skewed_beats = skewed_beats


def is_skewed(sent_unix: Optional[UInt64], unix_now: UInt64, after: Int) -> Bool:
    """Whether a heartbeat that says the time `sent_unix`, heard when the wall clock read `unix_now`, is further than `after`
    seconds from it, either way; a heartbeat that says no time is not."""
    if not sent_unix:
        return False
    var sent = sent_unix.value()
    var gap = sent - unix_now if sent >= unix_now else unix_now - sent
    return gap > UInt64(after)
