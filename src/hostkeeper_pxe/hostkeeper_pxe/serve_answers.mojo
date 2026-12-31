# =============================================================================
# serve_answers.mojo -- the answer set (docs/design/network-install.md, section 3, "Which machines may be installed"), a pure
# function of one read of the coordinator (`Snapshot`) and of what this run knows.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve/answers.rs. What the run knows: its mode, the platforms it has a boot set for,
# the host ids `--reinstall` names, and the MACs that fetched their seed in this run.
#
# A data MAC of a record is in the set when, in this order:
#
#   1. no other record holds the same MAC (the coordinator refuses that; were it to happen, the MAC is left out rather than
#      given one record's install);
#   2. its machine has not fetched its seed in this run (a MAC leaves the set when its install starts, `--reinstall` or not);
#   3. the record's platform is one this server installs: a record that states another value (`Snapshot.not_installable`) is
#      never installed, `--reinstall` or not;
#   4. unless `--reinstall` names the record's host id: the record is not enrolled, its `host_held` is `NONE` (the enrollment
#      store holds no host by its id: any other value, `UNSPECIFIED` included, leaves it out), the record's approval window
#      is `OPEN` (`CLOSED`, `USED` and `UNSPECIFIED`, a coordinator before windows, leave it out), and no pending request
#      matches it;
#   5. in router mode, the record states a platform (the router names one file for every client, so the record is where the
#      install's platform is stated);
#   6. the record's platform, when it states one, has a boot set.
#
# Every MAC of a record that is left out is kept with the reason (`LeftOut`), which `serve` logs when that MAC asks for an
# answer. Whether the firmware's or GRUB's architecture agrees with the record's platform is judged per answer, by
# `hostkeeper_pxe_packets` and `hostkeeper_pxe_seed`'s menu choice, from what the answer set holds.
#
# Where this differs from the Rust: `LeftOut` is one struct of a `kind` with the fields of every kind; the maps are komira-free
# `MacMap`s of the packet crate (the menus' map and the left-out map are keyed by the MAC's number, so they are in MAC order
# as the Rust `BTreeMap` is); `RunFacts` holds lists where Rust holds sets; the menus' answer set for `MenuRequest.choose` is
# `MenuAnswers`, whose `lookup` is a copy of the map's record.
# =============================================================================

from hostkeeper_enrollment.names import MacAddress
from hostkeeper_proto.agent import Platform as ProtoPlatform
from hostkeeper_proto.enrollment import HostHeld, RecordState
from hostkeeper_pxe_packets.dhcp import Mode
from hostkeeper_pxe_packets.mac import Mac
from hostkeeper_pxe_packets.mac_map import AnswerSet, MacMap, RecordPlatforms
from hostkeeper_pxe_seed.inputs import LinuxPlatform, Record as MenuRecord
from hostkeeper_pxe_seed.menu import AnswerSet as MenuAnswerSet
from hostkeeper_wire import HostId, Platform

from hostkeeper_pxe.serve_inventory import Record, Snapshot
from hostkeeper_pxe.serve_platforms import has_platform, wire_of
from hostkeeper_pxe.serve_text import join


struct RunFacts(Copyable, Movable):
    """What a run knows besides the read."""

    var mode: Mode
    """`--mode`."""
    var platforms: List[LinuxPlatform]
    """The platforms with a boot set."""
    var reinstall: List[HostId]
    """`--reinstall`."""
    var seeded: List[MacAddress]
    """The MACs that fetched their seed in this run."""

    def __init__(
        out self,
        mode: Mode,
        var platforms: List[LinuxPlatform],
        var reinstall: List[HostId],
        var seeded: List[MacAddress],
    ):
        self.mode = mode
        self.platforms = platforms^
        self.reinstall = reinstall^
        self.seeded = seeded^


struct LeftOut(Copyable, Equatable, Movable, Writable):
    """Why a recorded MAC is not in the answer set."""

    comptime SEEDED: Int = 0
    """It fetched its seed in this run."""
    comptime SHARED_MAC: Int = 1
    """Another record holds the same MAC."""
    comptime ENROLLED: Int = 2
    """A host is enrolled against the record."""
    comptime HOST_HELD: Int = 3
    """The enrollment store holds a host by the record's host id, or the coordinator does not say whether it does."""
    comptime CLOSED: Int = 4
    """The record's approval window is not open."""
    comptime PENDING: Int = 5
    """A pending request matches the record."""
    comptime PLATFORM_NOT_INSTALLED: Int = 6
    """The record states a platform this server does not install."""
    comptime NO_PLATFORM: Int = 7
    """Router mode, and the record states no platform."""
    comptime NO_BOOT_SET: Int = 8
    """The record's platform has no boot set."""

    var kind: Int
    var host_id: HostId
    var host_ids: List[HostId]
    var held: Int
    var state: Int
    var request_id: String
    var value: Int
    var platform: LinuxPlatform

    def __init__(out self, kind: Int, host_id: HostId):
        self.kind = kind
        self.host_id = host_id.copy()
        self.host_ids = List[HostId]()
        self.held = 0
        self.state = 0
        self.request_id = String()
        self.value = 0
        self.platform = LinuxPlatform.X86_64

    @staticmethod
    def seeded(host_id: HostId) -> Self:
        """It fetched its seed in this run."""
        return Self(Self.SEEDED, host_id)

    @staticmethod
    def shared_mac(var host_ids: List[HostId]) -> Self:
        """The records of `host_ids` hold the same MAC."""
        var out = Self(Self.SHARED_MAC, HostId(_checked=String("a")))
        out.host_ids = host_ids^
        return out^

    @staticmethod
    def enrolled(host_id: HostId) -> Self:
        """A host is enrolled against the record of `host_id`."""
        return Self(Self.ENROLLED, host_id)

    @staticmethod
    def held_by(host_id: HostId, held: Int) -> Self:
        """The record's `host_held` is `held`, not none."""
        var out = Self(Self.HOST_HELD, host_id)
        out.held = held
        return out^

    @staticmethod
    def closed(host_id: HostId, state: Int) -> Self:
        """The record's approval window is not open: `state`."""
        var out = Self(Self.CLOSED, host_id)
        out.state = state
        return out^

    @staticmethod
    def pending(host_id: HostId, request_id: String) -> Self:
        """The pending request `request_id` matches the record."""
        var out = Self(Self.PENDING, host_id)
        out.request_id = request_id.copy()
        return out^

    @staticmethod
    def platform_not_installed(host_id: HostId, value: Int) -> Self:
        """The record states the platform number `value`."""
        var out = Self(Self.PLATFORM_NOT_INSTALLED, host_id)
        out.value = value
        return out^

    @staticmethod
    def no_platform(host_id: HostId) -> Self:
        """Router mode, and the record of `host_id` states no platform."""
        return Self(Self.NO_PLATFORM, host_id)

    @staticmethod
    def no_boot_set(host_id: HostId, platform: LinuxPlatform) -> Self:
        """The record's `platform` has no boot set."""
        var out = Self(Self.NO_BOOT_SET, host_id)
        out.platform = platform
        return out^

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind or len(self.host_ids) != len(other.host_ids):
            return False
        for i in range(len(self.host_ids)):
            if self.host_ids[i] != other.host_ids[i]:
                return False
        return (
            self.host_id == other.host_id
            and self.held == other.held
            and self.state == other.state
            and self.request_id == other.request_id
            and self.value == other.value
            and self.platform == other.platform
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """The Rust `Display`."""
        if self.kind == Self.SEEDED:
            writer.write(
                "the record of host ", self.host_id, ": its seed was fetched in this run, so its install started"
            )
        elif self.kind == Self.SHARED_MAC:
            var ids = List[String]()
            for i in range(len(self.host_ids)):
                ids.append(String(self.host_ids[i]))
            writer.write("the records of hosts ", join(ids, ", "), " hold the same MAC")
        elif self.kind == Self.ENROLLED:
            writer.write("the record of host ", self.host_id, ": a host is enrolled against it")
        elif self.kind == Self.HOST_HELD:
            var what = String("the coordinator does not say whether a host holds that id")
            if self.held == HostHeld.HOST_HELD_APPROVED:
                what = String("a host is approved as that id")
            elif self.held == HostHeld.HOST_HELD_DENIED:
                what = String("that id is denied, its retirement not final yet")
            elif self.held == HostHeld.HOST_HELD_RETIRED:
                what = String("that id is retired")
            writer.write("the record of host ", self.host_id, ": ", what)
        elif self.kind == Self.CLOSED:
            var what = String("the coordinator does not say whether its approval window is open")
            if self.state == RecordState.RECORD_STATE_CLOSED:
                what = String("its approval window is closed")
            elif self.state == RecordState.RECORD_STATE_USED:
                what = String("an approval used it")
            writer.write("the record of host ", self.host_id, ": ", what)
        elif self.kind == Self.PENDING:
            writer.write(
                "the record of host ", self.host_id, ": the pending request ", self.request_id, " matches it"
            )
        elif self.kind == Self.PLATFORM_NOT_INSTALLED:
            var stated = String("the number ", self.value)
            if self.value >= 0 and self.value <= ProtoPlatform.PLATFORM_DARWIN_ARM64:
                stated = ProtoPlatform(self.value).json_name()
            writer.write(
                "the record of host ", self.host_id, " states the platform ", stated, ", which is not installed"
            )
        elif self.kind == Self.NO_PLATFORM:
            writer.write("the record of host ", self.host_id, " has no platform, which router mode needs")
        else:
            writer.write("the record of host ", self.host_id, " is ", self.platform, ", which has no boot set here")


struct Answers(Copyable, Movable):
    """The answer set of one read, in the three shapes its users take."""

    var dhcp: AnswerSet
    """For the DHCP answers: each MAC in the set, with its record's platform."""
    var menus: MacMap[MenuRecord]
    """For the menus and seeds: each MAC in the set, with its record."""
    var record_platforms: RecordPlatforms
    """For `hostkeeper/boot.efi`: the platform of every record that states one, by each of its data MACs, in the set or
    not."""
    var left_out: MacMap[LeftOut]
    """Each recorded MAC left out of the set, with the reason."""

    def __init__(out self):
        """The empty answer set: Rust's `Answers::default()`."""
        self.dhcp = AnswerSet()
        self.menus = MacMap[MenuRecord]()
        self.record_platforms = RecordPlatforms()
        self.left_out = MacMap[LeftOut]()

    def host_of(self, mac: Mac) -> List[HostId]:
        """The host ids of the records in the set that hold `mac`: the one, or none."""
        var out = List[HostId]()
        var found = self.menus.get(mac)
        if found:
            out.append(found.value().host_id.copy())
        return out^

    def why_not(self, mac: Mac) -> String:
        """The reason `mac` is not in the set: its record's, or that no record holds it."""
        var found = self.left_out.get(mac)
        if found:
            return String(found.value())
        return String("no record holds it")


struct MenuAnswers(MenuAnswerSet, Movable):
    """The answer set a menu choice asks: the records of the MACs that may be installed now."""

    var _menus: MacMap[MenuRecord]
    var asked: Int
    """How many times it was asked."""

    def __init__(out self, var menus: MacMap[MenuRecord]):
        self._menus = menus^
        self.asked = 0

    def lookup(mut self, mac: MacAddress) -> Optional[MenuRecord]:
        self.asked += 1
        return self._menus.get(packet_mac(mac))


def packet_mac(mac: MacAddress) -> Mac:
    """The packet crate's spelling of `mac`."""
    return Mac.at(mac.octets(), 0)


def _in_macs(macs: List[MacAddress], mac: MacAddress) -> Bool:
    for i in range(len(macs)):
        if macs[i] == mac:
            return True
    return False


def _in_hosts(hosts: List[HostId], host: HostId) -> Bool:
    for i in range(len(hosts)):
        if hosts[i] == host:
            return True
    return False


def answers(snapshot: Snapshot, facts: RunFacts) -> Answers:
    """The answer set of `snapshot`, for a run that knows `facts`."""
    # The holders of each MAC, in MAC order: the indices of the records that name it.
    var holders = MacMap[List[Int]]()
    var macs = MacMap[MacAddress]()
    var order = List[Mac]()
    for r in range(len(snapshot.records)):
        for m in range(len(snapshot.records[r].data_macs)):
            var mac = snapshot.records[r].data_macs[m].copy()
            var key = packet_mac(mac)
            var held = holders.get(key)
            if held:
                var list = held.value().copy()
                list.append(r)
                holders.put(key, list^)
            else:
                var list = List[Int]()
                list.append(r)
                holders.put(key, list^)
                macs.put(key, mac^)
                order.append(key)
    var out = Answers()
    for k in range(len(order)):
        var key = order[k]
        var mac = macs.get(key).value().copy()
        var indices = holders.get(key).value().copy()
        for i in range(len(indices)):
            var record = snapshot.records[indices[i]].copy()
            if record.platform:
                out.record_platforms.put(key, wire_of(record.platform.value()))
        var verdict = _judge(mac, indices, snapshot, facts)
        if verdict.ok:
            var record = snapshot.records[verdict.index].copy()
            var platform = Optional[Platform]()
            if record.platform:
                platform = Optional[Platform](wire_of(record.platform.value()))
            out.dhcp.put(key, platform)
            out.menus.put(key, MenuRecord(record.host_id, record.role, record.platform))
        else:
            out.left_out.put(key, verdict.why.copy())
    return out^


struct _Verdict(Copyable, Movable):
    var ok: Bool
    var index: Int
    var why: LeftOut

    def __init__(out self, index: Int):
        self.ok = True
        self.index = index
        self.why = LeftOut.no_platform(HostId(_checked=String("a")))

    def __init__(out self, var why: LeftOut):
        self.ok = False
        self.index = -1
        self.why = why^


def _judge(mac: MacAddress, indices: List[Int], snapshot: Snapshot, facts: RunFacts) -> _Verdict:
    """The one record `mac` may be installed as, or why it is left out."""
    if len(indices) != 1:
        var ids = List[HostId]()
        for i in range(len(indices)):
            ids.append(snapshot.records[indices[i]].host_id.copy())
        return _Verdict(LeftOut.shared_mac(ids^))
    var at = indices[0]
    var record = snapshot.records[at].copy()
    if _in_macs(facts.seeded, mac):
        return _Verdict(LeftOut.seeded(record.host_id))
    for i in range(len(snapshot.not_installable)):
        if snapshot.not_installable[i].host_id == record.host_id:
            return _Verdict(LeftOut.platform_not_installed(record.host_id, snapshot.not_installable[i].value))
    if not _in_hosts(facts.reinstall, record.host_id):
        if record.enrolled:
            return _Verdict(LeftOut.enrolled(record.host_id))
        if record.host_held != HostHeld.HOST_HELD_NONE:
            return _Verdict(LeftOut.held_by(record.host_id, record.host_held))
        if record.state != RecordState.RECORD_STATE_OPEN:
            return _Verdict(LeftOut.closed(record.host_id, record.state))
        for p in range(len(snapshot.pending)):
            for h in range(len(snapshot.pending[p].host_ids)):
                if snapshot.pending[p].host_ids[h] == String(record.host_id):
                    return _Verdict(LeftOut.pending(record.host_id, snapshot.pending[p].request_id))
    if not record.platform:
        if facts.mode == Mode.ROUTER:
            return _Verdict(LeftOut.no_platform(record.host_id))
        return _Verdict(at)
    if not has_platform(facts.platforms, record.platform.value()):
        return _Verdict(LeftOut.no_boot_set(record.host_id, record.platform.value()))
    return _Verdict(at)
