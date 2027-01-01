# =============================================================================
# address.mojo -- where the coordinator reaches a Linux server's BMC: the addresses it knows for the BMC, in the order it tries
# them (`bmc_addresses`), and the calls that try them in turn (`through_addresses`).
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/console/address.rs. The lab's DHCP server cannot reserve an address, so a BMC's
# address is found, not configured:
#
# 1. The console targets file (`--console-targets-file`), when it names the BMC's MAC, overrides every other source: its address
#    alone is tried.
# 2. Otherwise the address the host's daemon last reported in a heartbeat (kept with the host's enrollment so that every
#    coordinator sharing the store finds it), when the MAC it reported is the inventory record's BMC MAC. While the host is not
#    heartbeating (no heartbeat in the last `DOWN_AFTER` that this coordinator knows of), the address is the last known one and is
#    marked stale: the BMC's lease may have moved since.
# 3. Then the coordinator's own neighbour (ARP) table, when it holds a complete entry for the BMC's MAC at another address
#    (`Neighbors`, read from `PROC_NET_ARP`). Nothing is probed to fill it.
#
# No source is trusted for what is at the address: before every command, the BMC there must have the record's BMC MAC. With more
# than one address, the MAC is first checked at each in turn, in a session that sends nothing else, and the call is made once, at
# the first whose BMC answers with the record's MAC (`through_addresses`): a command whose answer was lost is never sent again
# elsewhere. A host with no address at all is `no_address`.
#
# Differences from the Rust: `Neighbors` is a closed set (`Neighbors.arp(path)`, read afresh at each lookup, and `Neighbors.fake()`,
# a table a test fills) where the Rust holds a closure; `through_addresses` takes a value of the trait `AtAddress` (its `check` and
# its `call`, which keeps its own answer) where the Rust takes two closures, and answers the place of the address that gave the
# answer; `reached` logs what the Rust's `tracing::info!` does.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_proto.console import ConsoleAddress, ConsoleAddressSource
from log import ArgStr, Field, info
from hostkeeper_config.ip import IpAddr
from hostkeeper_enrollment.names import MacAddress
from hostkeeper_wire import HostId

from hostkeeper_console.address import Address, to_canonical
from hostkeeper_console.bmc_types import BmcError
from hostkeeper_console.read_error import read_text
from hostkeeper_console.targets import Targets

from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_coordinator_fleet.core import Core

from hostkeeper_coordinator_groups.seams import EnrolledHost

comptime PROC_NET_ARP: StaticString = "/proc/net/arp"
"""The Linux kernel's neighbour table of IPv4, as text."""

comptime _ARP_LIMIT: UInt64 = 1 << 20


def _hex_u32(text: String) -> Optional[Int]:
    """`text` as hex digits of at most a `u32`'s; none for anything else (empty text included)."""
    var b = text.as_bytes()
    if len(b) == 0 or len(b) > 8:
        return Optional[Int]()
    var value = 0
    for i in range(len(b)):
        var c = Int(b[i])
        var digit: Int
        if c >= 48 and c <= 57:
            digit = c - 48
        elif c >= 97 and c <= 102:
            digit = c - 87
        elif c >= 65 and c <= 70:
            digit = c - 55
        else:
            return Optional[Int]()
        value = value * 16 + digit
    return Optional[Int](value)


def _fields_of(line: String) -> List[String]:
    """The whitespace-separated fields of `line`."""
    var out = List[String]()
    var b = line.as_bytes()
    var start = -1
    for i in range(len(b) + 1):
        var space = i == len(b) or b[i] == 32 or b[i] == 9 or b[i] == 13
        if space:
            if start >= 0:
                out.append(String(line[byte=start:i]))
                start = -1
        elif start < 0:
            start = i
    return out^


def _lines_of(text: String) -> List[String]:
    var out = List[String]()
    var b = text.as_bytes()
    var start = 0
    for i in range(len(b)):
        if b[i] == 10:
            out.append(String(text[byte=start:i]))
            start = i + 1
    if start < len(b):
        out.append(String(text[byte=start:]))
    return out^


def arp_entry(text: String, mac: MacAddress) -> Optional[IpAddr]:
    """The address of the first complete entry for `mac` in `text`, a neighbour table in the format of `PROC_NET_ARP`: a heading
    line, then one line per entry of the address, the hardware type, the flags (`0x2`, complete, set for an entry whose MAC is
    known), the MAC, the mask and the device. An incomplete entry, or a line that does not read, is passed over."""
    var lines = _lines_of(text)
    for i in range(1, len(lines)):
        var fields = _fields_of(lines[i])
        if len(fields) < 4:
            continue
        var flags_text = fields[2].copy()
        while flags_text.startswith("0x"):
            var cut = String(flags_text[byte=2:])
            flags_text = cut^
        var flags = _hex_u32(flags_text)
        if not flags:
            continue
        if (flags.value() & 2) == 0:
            continue
        var same = False
        try:
            same = MacAddress.parse(fields[3]) == mac
        except:
            same = False
        if not same:
            continue
        var ip = IpAddr.parse(fields[0])
        if ip:
            return ip^
    return Optional[IpAddr]()


struct _FakeTable(Movable):
    var macs: List[MacAddress]
    var ips: List[IpAddr]

    def __init__(out self):
        self.macs = List[MacAddress]()
        self.ips = List[IpAddr]()


struct Neighbors(Copyable, Movable):
    """The address the coordinator's neighbour table holds for a MAC, if it holds one: the table in the file at a path (read
    afresh at each lookup; a file that cannot be read holds no entry), or the table a test fills."""

    comptime ARP = 0
    comptime FAKE = 1

    var kind: Int
    var path: String
    var _fake: ArcPointer[_FakeTable]
    """What the copies of a fake table share."""

    def __init__(out self, kind: Int, path: String):
        self.kind = kind
        self.path = path.copy()
        self._fake = ArcPointer[_FakeTable](_FakeTable())

    @staticmethod
    def arp(path: String) -> Self:
        """The neighbour table in the file at `path`."""
        return Self(Self.ARP, path)

    @staticmethod
    def fake() -> Self:
        """A table that holds what `put` gives it (a test's double)."""
        return Self(Self.FAKE, String())

    def put(self, mac: MacAddress, ip: IpAddr):
        """The fake table holds `ip` for `mac`."""
        for i in range(len(self._fake[].macs)):
            if self._fake[].macs[i] == mac:
                self._fake[].ips[i] = ip.copy()
                return
        self._fake[].macs.append(mac.copy())
        self._fake[].ips.append(ip.copy())

    def lookup(self, mac: MacAddress) -> Optional[IpAddr]:
        """The address the table holds for `mac`."""
        if self.kind == Self.FAKE:
            for i in range(len(self._fake[].macs)):
                if self._fake[].macs[i] == mac:
                    return Optional[IpAddr](self._fake[].ips[i].copy())
            return Optional[IpAddr]()
        try:
            var text = read_text(self.path, String("the neighbour table"), _ARP_LIMIT)
            return arp_entry(text, mac)
        except:
            return Optional[IpAddr]()


struct Source(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Where an address was found."""

    comptime TARGETS_FILE = Source(0)
    """The console targets file."""
    comptime HEARTBEAT = Source(1)
    """The host's daemon's last report."""
    comptime NEIGHBOR_TABLE = Source(2)
    """The coordinator's neighbour table."""

    var index: Int

    def __init__(out self, index: Int):
        self.index = index

    def __eq__(self, other: Self) -> Bool:
        return self.index == other.index

    def __ne__(self, other: Self) -> Bool:
        return self.index != other.index

    def write_to(self, mut writer: Some[Writer]):
        if self.index == 0:
            writer.write("TargetsFile")
        elif self.index == 1:
            writer.write("Heartbeat")
        else:
            writer.write("NeighborTable")


struct Found(Copyable, Equatable, Movable):
    """An address of a host's device, and where it was found."""

    var address: Address
    var source: Source
    var stale: Bool
    """A heartbeat's address while the host is not heartbeating."""
    var reported_unix: UInt64
    """For a heartbeat's address, when it was first reported (unix seconds); 0 otherwise."""

    def __init__(out self, address: Address, source: Source, stale: Bool, reported_unix: UInt64):
        self.address = address.copy()
        self.source = source
        self.stale = stale
        self.reported_unix = reported_unix

    @staticmethod
    def of(address: Address, source: Source) -> Found:
        """An address of `source` that is never stale."""
        return Found(address, source, False, 0)

    def to_proto(self) -> ConsoleAddress:
        """The answer's account of it."""
        var source = ConsoleAddressSource.CONSOLE_ADDRESS_SOURCE_NEIGHBOR_TABLE
        if self.source == Source.TARGETS_FILE:
            source = ConsoleAddressSource.CONSOLE_ADDRESS_SOURCE_TARGETS_FILE
        elif self.source == Source.HEARTBEAT:
            source = ConsoleAddressSource.CONSOLE_ADDRESS_SOURCE_HEARTBEAT
        return ConsoleAddress(String(self.address), ConsoleAddressSource(source), self.stale, self.reported_unix)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.address == other.address
            and self.source == other.source
            and self.stale == other.stale
            and self.reported_unix == other.reported_unix
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def bmc_addresses[
    B: Backend
](
    core: Core[B],
    neighbors: Neighbors,
    host_id: String,
    host: EnrolledHost,
    mac: MacAddress,
    targets: Targets,
) -> List[Found]:
    """The addresses of the BMC whose MAC is `mac`, the BMC of the enrolled `host` whose id is `host_id`, in the order the module
    says; empty when none is known."""
    var out = List[Found]()
    var named = targets.address_of(mac)
    if named:
        out.append(Found.of(named.value(), Source.TARGETS_FILE))
        return out^
    if host.bmc and host.bmc.value().mac == String(mac):
        var kept = host.bmc.value().copy()
        var live = False
        try:
            live = core.node_live(HostId.parse(host_id), core.now())
        except:
            live = False
        if not live:
            info[
                "the host is not heartbeating: its BMC's last reported address may be stale",
                "hostkeeper_coordinator_console.address",
            ](Field("host_id", ArgStr(host_id)), Field("address", ArgStr(kept.ip)))
        var ip = IpAddr.parse(kept.ip)
        if ip:
            out.append(Found(Address(ip=ip.value()), Source.HEARTBEAT, not live, kept.at_unix))
    var seen = neighbors.lookup(mac)
    if seen:
        var address = Address(ip=to_canonical(seen.value()))
        var novel = True
        for i in range(len(out)):
            if out[i].address == address:
                novel = False
        if novel:
            out.append(Found.of(address, Source.NEIGHBOR_TABLE))
    return out^


trait AtAddress:
    """One call to a BMC, made at the address `through_addresses` picks: the check that the BMC there has the record's MAC and
    the call itself, which keeps its answer for the one who made it."""

    def check(mut self, address: Address) raises BmcError:
        """A session at `address` that reads the BMC's MAC and sends nothing else."""
        ...

    def call(mut self, address: Address) raises BmcError:
        """The call at `address`, which checks the MAC itself; its answer is kept in the value."""
        ...


def through_addresses[
    A: AtAddress
](host_id: String, addresses: List[Found], mut at: A) raises BmcError -> Int:
    """Runs `call` of `at` once, at the first of `addresses` where the BMC answers with the record's MAC, and answers the place of the
    address that gave the answer. With one address, `call` runs there (it checks the MAC itself). With more, `check` is made at
    each in turn, as the module says, before `call`: a command is sent once, never again at another address after its answer was
    lost.

    Raises `call`'s error; or, when no address passes `check`, `ADDRESS_MISMATCH` if each BMC answered with another MAC, else
    `UNREACHABLE`; or the first other error of `check` (a refused credential, a busy BMC), which ends the tries."""
    var chosen = 0
    if len(addresses) != 1:
        chosen = _reached(host_id, addresses, at)
    at.call(addresses[chosen].address)
    return chosen


def _reached[A: AtAddress](host_id: String, addresses: List[Found], mut at: A) raises BmcError -> Int:
    """The place of the first of `addresses` that passes `check`, as `through_addresses` says."""
    var failed = BmcError(BmcError.ADDRESS_MISMATCH)
    for i in range(len(addresses)):
        try:
            at.check(addresses[i].address)
            return i
        except why:
            if why.kind == BmcError.ADDRESS_MISMATCH or why.kind == BmcError.UNREACHABLE:
                info[
                    "the BMC was not reached at one of its addresses", "hostkeeper_coordinator_console.address"
                ](
                    Field("host_id", ArgStr(host_id)),
                    Field("address", ArgStr(String(addresses[i].address))),
                    Field("cause", ArgStr(String(why))),
                )
                if why.kind == BmcError.UNREACHABLE:
                    failed = why
            else:
                raise why
    raise failed
