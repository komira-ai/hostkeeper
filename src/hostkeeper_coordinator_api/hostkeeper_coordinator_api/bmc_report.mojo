# =============================================================================
# bmc_report.mojo -- the BMC a Linux server's daemon reports in every heartbeat over gRPC (`HeartbeatRequest.bmc`).
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/bmc_report.rs (`read` and `Coordinator::hear_bmc`). The report is the BMC's address and MAC,
# read from the BMC itself in-band; it is how the console finds a BMC whose DHCP lease can move.
#
# A report that keeps the rules of `BmcReport` (`read_bmc`) is kept with the host's enrollment (`Enrolling.note_bmc`, written when the address or the MAC
# changes), so every coordinator sharing the store finds the BMC's last known address after a restart and while the host is down. A report that
# breaks a rule is counted and logged as a dropped fact, and the one kept before stays; a heartbeat with none leaves the one kept as it is. A
# duplicate host's report is not kept (two daemons on one host id, each with its own BMC, would write the record in turn at every heartbeat); a
# retiring host's heartbeat is not read for it (the caller does not call `hear_bmc`). Nothing in the report is trusted for what is at the
# address: the console checks there that the BMC has the inventory record's BMC MAC before every command.
#
# Differences from the Rust: the address is read by the rules of Rust's `Ipv4Addr` parser by hand (four decimal fields of up to three digits, no
# leading zero, each at most 255).
# =============================================================================

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_enrollment.names import MacAddress
from hostkeeper_oidc import Clock, KeySource, SpentJtis
from hostkeeper_proto.agent import BmcReport, HeartbeatRequest
from hostkeeper_wire.identity import Identity

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling

comptime FACT: StaticString = "bmc"
"""The name a report that breaks a rule is counted under."""


struct ReadBmc(Copyable, Equatable, Movable):
    """A BMC report that kept the rules: the address in dotted decimal and the MAC in its one spelling (lower case, colon separated)."""

    var ip: String
    var mac: String

    def __init__(out self, ip: String, mac: String):
        self.ip = ip.copy()
        self.mac = mac.copy()


def _octets(text: String) -> Optional[List[Int]]:
    """`text` as four decimal fields, as Rust's `Ipv4Addr` parser reads them; none when it is not."""
    var out = List[Int]()
    var bytes = text.as_bytes()
    var value = 0
    var digits = 0
    var leading_zero = False
    for i in range(len(bytes) + 1):
        if i == len(bytes) or bytes[i] == 46:
            if digits == 0:
                return Optional[List[Int]]()
            out.append(value)
            value = 0
            digits = 0
            leading_zero = False
            continue
        var b = Int(bytes[i])
        if b < 48 or b > 57:
            return Optional[List[Int]]()
        if digits == 1 and leading_zero:
            return Optional[List[Int]]()
        if digits == 0 and b == 48:
            leading_zero = True
        digits += 1
        if digits > 3:
            return Optional[List[Int]]()
        value = value * 10 + (b - 48)
        if value > 255:
            return Optional[List[Int]]()
    if len(out) != 4:
        return Optional[List[Int]]()
    return Optional[List[Int]](out^)


def read_bmc(report: BmcReport) -> Optional[ReadBmc]:
    """The BMC `report` names, when it keeps the rules of `BmcReport`: its `ip` is an IPv4 address in dotted decimal that a BMC can be reached
    at (not `0.0.0.0`, a loopback, link-local, multicast or broadcast address), and its `mac` a MAC address that is not all zeros."""
    var parts = _octets(report.ip)
    if not parts:
        return Optional[ReadBmc]()
    var a = parts.value()[0]
    var b = parts.value()[1]
    var unspecified = a == 0 and b == 0 and parts.value()[2] == 0 and parts.value()[3] == 0
    var broadcast = a == 255 and b == 255 and parts.value()[2] == 255 and parts.value()[3] == 255
    if unspecified or broadcast or a == 127 or (a == 169 and b == 254) or (a >= 224 and a <= 239):
        return Optional[ReadBmc]()
    try:
        var mac = MacAddress.parse(report.mac)
        var octets = mac.octets()
        var zero = True
        for i in range(len(octets)):
            if octets[i] != 0:
                zero = False
        if zero:
            return Optional[ReadBmc]()
        return Optional[ReadBmc](ReadBmc(String(a, ".", b, ".", parts.value()[2], ".", parts.value()[3]), String(mac)))
    except:
        return Optional[ReadBmc]()


def hear_bmc[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], who: Identity, request: HeartbeatRequest):
    """Notes the BMC a heartbeat over gRPC from `who` reports, if it reports one, as the module says."""
    if not request.bmc:
        return
    var bmc = read_bmc(request.bmc.value())
    if not bmc:
        var dropped = List[String]()
        dropped.append(String(FACT))
        _ = api.coordinator.core.note_extras_dropped(who, String("the BMC report breaks a rule"), dropped)
        return
    if api.enrolled.has_enrollment() and not api.enrolled.is_duplicate(who.host_id):
        api.enrolled.note_bmc(who.host_id, bmc.value().ip, bmc.value().mac)
