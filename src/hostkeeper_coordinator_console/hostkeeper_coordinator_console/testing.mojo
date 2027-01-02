"""What the tests of this package share: the three console files of the rig, written into a scratch directory."""

from std.memory import ArcPointer

from hostkeeper_config.ip import IpAddr
from hostkeeper_console.bridge import Moved
from hostkeeper_console.scripted import Scripted
from hostkeeper_console.session import Bounds, SessionId, Sessions, SESSION_ID_BYTES
from hostkeeper_console.ipmi import Settings
from hostkeeper_console.testing_files import Scratch

from hostkeeper_coordinator_enrollment.random import RandomSource
from hostkeeper_coordinator_fleet.caller import Caller, Operator, TokenName
from hostkeeper_coordinator_fleet.credential import Credential
from hostkeeper_coordinator_fleet.seams import NoSeams
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.testing import LEGACY, beat, id, native, role
from hostkeeper_coordinator_groups.claims import Claims
from hostkeeper_coordinator_groups.seams import EnrolledHost
from hostkeeper_coordinator_groups.testing import FakeEnrolled, GroupsRig, entries
from hostkeeper_coordinator_groups.testing_inventory import record
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.inventory import InventoryRecord
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_coordinator_console.address import Neighbors
from hostkeeper_coordinator_console.console import Console, Live, NANOS, default_bounds
from hostkeeper_coordinator_console.dial import Dial
from hostkeeper_coordinator_console.files import ConsoleFiles, Paths
from hostkeeper_coordinator_console.sessions import now_ns, open_session
from hostkeeper_coordinator_console.sweep import Credentials
from hostkeeper_coordinator_console.tool import AnyTool

comptime OPERATORS: StaticString = '[[operator]]\nname = "alice"\n\n[[operator]]\nname = "bob"\npower = false\n'
"""The operators file of the rig: alice may open consoles and power hosts, bob may open consoles only."""

comptime PASSWORD: StaticString = "a long random pass"
"""The BMC password of the credential file."""

comptime NODE_BMC: StaticString = "0c:c4:7a:00:00:01"
"""The BMC MAC of the rig's node."""

comptime NODE_BMC_ADDRESS: StaticString = "192.0.2.12"
"""The address the targets file gives the node's BMC."""

comptime MAC_DATA: StaticString = "a8:5e:45:00:00:01"
"""The data MAC of the rig's Mac."""

comptime MAC_ADDRESS: StaticString = "mac-01.lab.example"
"""The address the targets file gives the Mac."""


def write_files(dir: Scratch, operators: String) raises -> Paths:
    """The three files in `dir`, the operators file holding `operators`: the targets file (modes 0644, as the operators file) and
    the credential file (0600)."""
    var targets = String(
        '[[target]]\nmac = "', NODE_BMC, '"\naddress = "', NODE_BMC_ADDRESS, '"\n\n[[target]]\nmac = "', MAC_DATA,
        '"\naddress = "', MAC_ADDRESS, '"\n',
    )
    var op = dir.put_text("console-operators.toml", operators, 0o644)
    var tg = dir.put_text("console-targets.toml", targets, 0o644)
    var cr = dir.put_text("bmc.toml", String('user = "ADMIN"\npassword = "', PASSWORD, '"\n'), 0o600)
    return Paths(op, Optional[String](tg), cr)


comptime NODE: StaticString = "node-02"
"""The rig's Linux host, which has a BMC."""
comptime NODE_DATA: StaticString = "0c:c4:7a:00:00:02"
"""The data MAC of `NODE`."""
comptime NODE_BMC_ANSWER: StaticString = " 11 0c c4 7a 00 00 01\n"
"""What the BMC of `NODE` answers to the read of its MAC."""
comptime MAC: StaticString = "mac-01"
"""The rig's Mac."""
comptime MAC_SERIAL: StaticString = "C02X1"
"""The serial of `MAC`."""
comptime ALL_ACTIONS: StaticString = "console_open console_close console_denied power_action boot_device_set console_coordinator_start"
"""The actions of the audit-only lines of the console."""


def caller(name: String) -> Caller:
    """The operator `name` as a caller."""
    return Caller.of_operator(Operator.named(TokenName(_checked=name)))


struct CounterRandom(Copyable, Movable, RandomSource):
    """Session ids from a counter: the first draw is 1 in every byte, the second 2, and so on; it can be made to fail."""

    var _state: ArcPointer[List[Int]]
    """The count of draws, and 1 in the second place when the source fails."""

    def __init__(out self):
        var state = List[Int]()
        state.append(0)
        state.append(0)
        self._state = ArcPointer[List[Int]](state^)

    def fail(self):
        """From now on every draw fails."""
        self._state[][1] = 1

    def fill(mut self, mut dst: List[UInt8]) -> Bool:
        if self._state[][1] == 1:
            return False
        self._state[][0] += 1
        for i in range(len(dst)):
            dst[i] = UInt8(self._state[][0])
        return True


def session_id(n: Int) -> String:
    """The text of the id of the `n`th session a `CounterRandom` draws."""
    var byte = String(n) if n >= 10 else String("0", n)
    var out = String()
    for _ in range(SESSION_ID_BYTES):
        out += byte
    return out^


def line(by: String, action: String, node: String, reason: String) -> String:
    """One audit line as a test compares it."""
    return String(by, " | ", action, " | ", node, " | ", reason)


struct Fixture(Movable):
    """A coordinator with a console over a scripted tool, and what the console's tests look at: the host `NODE` (a Linux host
    with a BMC) and `MAC` (a Mac) enrolled and recorded, the operators alice (may power) and bob (may not), the clock at 2000 s."""

    var dir: Scratch
    var rig: GroupsRig
    var enrolled: FakeEnrolled
    var console: Console
    var tool: Scripted
    var files: Paths
    var random: CounterRandom

    def __init__(out self, name: String, max: Int = 8, window_secs: Int = 30, targets: Bool = True) raises:
        self.dir = Scratch.new(name)
        self.rig = GroupsRig()
        self.rig.at(2000)
        self.enrolled = FakeEnrolled()
        self.tool = Scripted()
        self.files = write_files(self.dir, String(OPERATORS))
        if not targets:
            self.files.targets = Optional[String]()
        self.random = CounterRandom()
        var bounds = default_bounds()
        bounds.max = max
        bounds.window = window_secs * NANOS
        self.console = Console(ConsoleFiles.read(self.files), AnyTool(self.tool.copy()), Settings.default(), Sessions(bounds))
        self.console.dial = Dial.fake()
        self.console.neighbors = Neighbors.fake()
        var records = List[InventoryRecord]()
        var data = List[String]()
        data.append(String(NODE_DATA))
        records.append(record(String(NODE), data^, String(NODE_BMC), String()))
        var mac_data = List[String]()
        mac_data.append(String(MAC_DATA))
        records.append(record(String(MAC), mac_data^, String(), String(MAC_SERIAL)))
        var open = self.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
        open.state.inventory = records^
        _ = self.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))
        var addresses = List[String]()
        addresses.append(String(NODE_DATA))
        var node = EnrolledHost(String(NODE), "storage", String())
        node.claims = Claims(addresses^, String(NODE_BMC))
        self.enrolled.enroll_host(node^)
        var mac = EnrolledHost(String(MAC), "storage", String())
        mac.claims = Claims(List[String](), String(), String(MAC_SERIAL))
        self.enrolled.enroll_host(mac^)

    def lines(self) raises -> List[String]:
        """The audit-only lines written so far, as `by | action | node | reason`."""
        var out = List[String]()
        var all = self.rig.c.core.ops.audit_after(0)
        for i in range(len(all)):
            if all[i].action in String(ALL_ACTIONS) and all[i].action != "seed":
                out.append(
                    line(
                        all[i].by,
                        all[i].action,
                        all[i].node_id.value() if all[i].node_id else String(),
                        all[i].reason.value() if all[i].reason else String(),
                    )
                )
        return out^

    def add_record(self, host: String, var data: List[String], bmc: String) raises:
        """Adds an inventory record of `host` holding the data MACs `data` and the BMC MAC `bmc`."""
        var open = self.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
        open.state.inventory.append(record(host, data^, bmc, String()))
        _ = self.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))

    def add_host(self, host: String, var addresses: List[String]):
        """Enrolls `host`, whose claims are the interface addresses `addresses`."""
        var enrolled = EnrolledHost(host, "storage", String())
        enrolled.claims = Claims(addresses^, String())
        self.enrolled.enroll_host(enrolled^)

    def add_mac_record(self, host: String, data_mac: String, serial: String) raises:
        """Adds the inventory record of the Mac `host`, holding the data MAC `data_mac` (none when empty) and `serial`."""
        var data = List[String]()
        if len(data_mac.as_bytes()) > 0:
            data.append(data_mac)
        var open = self.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
        open.state.inventory.append(record(host, data^, String(), serial))
        _ = self.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))

    def add_mac_host(self, host: String, serial: String):
        """Enrolls the Mac `host`, whose claims are its serial."""
        var enrolled = EnrolledHost(host, "storage", String())
        enrolled.claims = Claims(List[String](), String(), serial)
        self.enrolled.enroll_host(enrolled^)


struct FakeCredentials(Copyable, Credentials, Movable):
    """The sign-ins the sweep asks of: the names whose credential no longer holds, and the login sessions used by a stream."""

    var _revoked: ArcPointer[List[String]]
    var _revoked_tokens: ArcPointer[List[String]]
    var _touched: ArcPointer[List[String]]

    def __init__(out self):
        self._revoked = ArcPointer[List[String]](List[String]())
        self._revoked_tokens = ArcPointer[List[String]](List[String]())
        self._touched = ArcPointer[List[String]](List[String]())

    def revoke(self, name: String):
        """The credential of the operator `name` no longer holds."""
        self._revoked[].append(name)

    def revoke_api_token(self, name: String):
        """The API token named `name` is no longer stored (its owner is untouched)."""
        self._revoked_tokens[].append(name)

    def touched(self) -> List[String]:
        """The keys of the login sessions used so far, in order."""
        return self._touched[].copy()

    def credential_holds(self, operator: String, credential: Credential) -> Bool:
        if credential.kind == Credential.API_TOKEN:
            for i in range(len(self._revoked_tokens[])):
                if self._revoked_tokens[][i] == credential.name:
                    return False
        for i in range(len(self._revoked[])):
            if self._revoked[][i] == operator:
                return False
        return True

    def touch_session(self, key: String):
        self._touched[].append(key)


def attach_live(mut f: Fixture, who: String, host: String, credential: Credential) raises -> Moved:
    """Opens the session of `who` at `host` and attaches it as a stream would (the table then holds it live), at the clock's now;
    answers the counter of the bytes the stream moves."""
    var opened = open_session(f.console, f.rig.c, f.enrolled, f.random, caller(who), host, "watching", False)
    _ = f.console.table.sessions.attach(opened.id, who, now_ns(f.rig.c))
    var moved = Moved()
    f.console.table.add(host, Live(opened.id, moved, credential))
    return moved^


def hear_at(f: Fixture, host: String, at: Int) raises:
    """The coordinator hears the host `host` as a daemon of the legacy service at `at` s on its clock: the fleet then holds it."""
    var seams = NoSeams()
    f.rig.c.core.lock_fleet(seams)
    var state = f.rig.c.core.take_state()
    state.fleet.record_in(String(LEGACY), id(host), role("daemon"), beat("1.0"), at)
    state.fleet = native(state.fleet, SMap[Desired]())
    f.rig.c.core.put_state(state^)
    f.rig.c.core.unlock_fleet()


def report_bmc(f: Fixture, host: String, ip: String, mac: String) raises:
    """A heartbeat of the host `host` now, carrying the BMC `ip` and `mac`: the host is live and the enrollment keeps the BMC with
    the time it was reported (the wall clock's)."""
    hear_at(f, host, f.rig.c.core.now())
    f.enrolled.keep_bmc(host, ip, mac, f.rig.c.core.ops.unix_now())
