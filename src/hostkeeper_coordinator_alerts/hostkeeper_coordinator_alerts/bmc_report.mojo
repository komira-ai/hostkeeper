# =============================================================================
# bmc_report.mojo -- the BMC a Linux server's daemon reports in every heartbeat over gRPC.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/bmc_report.rs: `HeartbeatRequest.bmc`, the BMC's address and MAC, read from the BMC itself
# in-band. It is how the console finds a BMC whose DHCP lease can move.
#
# A report that keeps the rules of `BmcReport` (`read`) is kept with the host's enrollment (`BmcNotes.note_bmc`, written when the
# address or the MAC changes), so that every coordinator sharing the store finds the BMC's last known address, after a restart and
# while the host is down. A report that breaks a rule is counted and logged as a dropped fact, and the one kept before stays; a
# heartbeat with none leaves the one kept as it is. A retiring host's heartbeat is not read for it, nor a duplicate host's (two
# daemons on one host id, each with its own BMC, would write the record in turn at every heartbeat). Nothing in the report is trusted
# for what is at the address: the console checks there that the BMC has the inventory record's BMC MAC before every command.
#
# The address is an IPv4 address in dotted decimal, as `std::net::Ipv4Addr` reads it (four numbers of at most three digits, no
# leading zero, none above 255), that is not unspecified, loopback, link-local, multicast or the broadcast address; the MAC is a
# `MacAddress` that is not all zeros.
#
# Differences from the Rust:
# - The enrollment is a trait the call is given (`BmcNotes`): its `is_duplicate` and its `note_bmc` are the enrollment's, which the
#   transport of step H11 adapts (`Enrollment.is_duplicate`, `Enrollment.note_bmc`, over the store's own report type); no
#   enrollment is `NoBmcNotes`. `HostBmc` is a pair of texts, the address and the MAC as the store keeps them (the MAC lower case,
#   colon-separated).
# =============================================================================

from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_enrollment.names import MacAddress

from hostkeeper_proto.agent import BmcReport, HeartbeatRequest
from hostkeeper_wire import HostId, Identity

from hostkeeper_coordinator_fleet.core import Core

comptime FACT: StaticString = "bmc"
"""The name the report is counted under when it is dropped."""


struct HostBmc(Copyable, Equatable, Movable, Writable):
    """A host's BMC as a report that keeps the rules names it."""

    var ip: String
    """Its IPv4 address in dotted decimal."""
    var mac: String
    """Its MAC, lower case, colon-separated."""

    def __init__(out self, ip: String, mac: String):
        self.ip = ip.copy()
        self.mac = mac.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.ip == other.ip and self.mac == other.mac

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("HostBmc { ", self.ip, ", ", self.mac, " }")


trait BmcNotes:
    """What a BMC report asks of the enrollment."""

    def has_enrollment(self) -> Bool:
        """Whether the coordinator has an enrollment at all."""
        ...

    def is_duplicate(mut self, host: HostId) -> Bool:
        """Whether `host` is marked duplicate: two live daemons on one host id."""
        ...

    def note_bmc(mut self, host: HostId, bmc: HostBmc):
        """Keeps `bmc` with the enrollment of `host`: written when it differs from the one held."""
        ...


struct NoBmcNotes(BmcNotes, Copyable, Movable):
    """A coordinator without enrollment: a BMC report is dropped quietly."""

    def __init__(out self):
        pass

    def has_enrollment(self) -> Bool:
        return False

    def is_duplicate(mut self, host: HostId) -> Bool:
        return False

    def note_bmc(mut self, host: HostId, bmc: HostBmc):
        pass


def ipv4(text: String) -> Optional[List[Int]]:
    """The four octets of `text`, an IPv4 address as `std::net::Ipv4Addr` reads it: four numbers of one to three decimal digits
    each, separated by `.`, none with a leading zero (but `0`) and none above 255; none for anything else."""
    var octets = List[Int]()
    var digits = 0
    var value = 0
    var leading_zero = False
    var bytes = text.as_bytes()
    for i in range(len(bytes) + 1):
        var at_end = i == len(bytes)
        if at_end or Int(bytes[i]) == 46:
            if digits == 0 or value > 255 or (leading_zero and digits > 1):
                return Optional[List[Int]]()
            octets.append(value)
            digits = 0
            value = 0
            leading_zero = False
            continue
        var b = Int(bytes[i])
        if b < 48 or b > 57 or digits == 3:
            return Optional[List[Int]]()
        if digits == 0:
            leading_zero = b == 48
        value = value * 10 + (b - 48)
        digits += 1
    if len(octets) != 4:
        return Optional[List[Int]]()
    return Optional[List[Int]](octets^)


def read(report: BmcReport) -> Optional[HostBmc]:
    """The BMC `report` names, when it keeps the rules: a usable IPv4 address (not unspecified, loopback, link-local, multicast or
    broadcast) and a MAC that is not all zeros; none when it breaks one."""
    var octets = ipv4(report.ip)
    if not octets:
        return Optional[HostBmc]()
    ref ip = octets.value()
    var unusable = (
        (ip[0] == 0 and ip[1] == 0 and ip[2] == 0 and ip[3] == 0)
        or ip[0] == 127
        or (ip[0] == 169 and ip[1] == 254)
        or (ip[0] >= 224 and ip[0] <= 239)
        or (ip[0] == 255 and ip[1] == 255 and ip[2] == 255 and ip[3] == 255)
    )
    var mac: MacAddress
    try:
        mac = MacAddress.parse(report.mac)
    except _:
        return Optional[HostBmc]()
    var zeros = True
    var bytes = mac.octets()
    for i in range(len(bytes)):
        if bytes[i] != 0:
            zeros = False
    if unusable or zeros:
        return Optional[HostBmc]()
    return Optional[HostBmc](HostBmc(report.ip.copy(), String(mac)))


def hear_bmc[
    B: Backend, N: BmcNotes
](core: Core[B], mut notes: N, who: Identity, request: HeartbeatRequest):
    """Notes what a heartbeat over gRPC from `who` said of its BMC: no report is nothing; a report that breaks a rule is counted
    and logged as a dropped fact (`FACT`); else, with an enrollment and for a host that is no duplicate, it is kept with the host's
    enrollment."""
    if not request.bmc:
        return
    var bmc = read(request.bmc.value())
    if not bmc:
        _ = core.note_extras_dropped(who, "the BMC report breaks a rule", [String(FACT)])
        return
    if notes.has_enrollment() and not notes.is_duplicate(who.host_id):
        notes.note_bmc(who.host_id, bmc.take())
