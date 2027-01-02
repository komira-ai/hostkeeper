# =============================================================================
# testing_attach.mojo -- what the tests of the SSH and console parts of the `Api` share: a signing, tunnels and a console attached to an `ApiRig`.
# =============================================================================
#
# `attach_ssh` gives the rig's `Api` what a coordinator started with an SSH user CA holds (`api.ssh`: two fleet keys and a control-plane key over a memory
# ledger, an operators file in a scratch directory; `api.tunnels`: tunnels over a memory book over the same ledger, dialling through a scripted dialer) and
# enrolls the hosts `node-07`, `node-08` and `nuc` in the rig. `attach_console` gives it the console the tests of hostkeeper_coordinator_console run over
# (the operators alice and bob, a scripted tool, the host `node-02` with a BMC and the Mac `mac-01`, the inventory records of both, the three files in a
# scratch directory) and enrolls them.
# =============================================================================

from hostkeeper_console.scripted import Scripted
from hostkeeper_console.ipmi import Settings
from hostkeeper_console.session import Sessions as ConsoleSessions
from hostkeeper_console.testing_files import Scratch
from hostkeeper_coordinator_console.address import Neighbors
from hostkeeper_coordinator_console.console import Console, default_bounds
from hostkeeper_coordinator_console.dial import Dial
from hostkeeper_coordinator_console.files import ConsoleFiles, Paths
from hostkeeper_coordinator_console.testing import MAC, MAC_DATA, MAC_SERIAL, NODE, NODE_BMC, NODE_DATA, OPERATORS as CONSOLE_OPERATORS, write_files
from hostkeeper_coordinator_console.tool import AnyTool
from hostkeeper_coordinator_groups.claims import Claims
from hostkeeper_coordinator_groups.seams import EnrolledHost
from hostkeeper_coordinator_groups.testing_inventory import record
from hostkeeper_coordinator_ssh.ssh_book_any import AnyBook
from hostkeeper_coordinator_ssh.ssh_book_memory import MemoryBook
from hostkeeper_coordinator_ssh.ssh_cert import CaKey, generate
from hostkeeper_coordinator_ssh.ssh_host_port import Dialer
from hostkeeper_coordinator_ssh.ssh_ledger_any import AnyLedger
from hostkeeper_coordinator_ssh.ssh_ledger_memory import MemoryLedger
from hostkeeper_coordinator_ssh.ssh_sign import PasswordAuth, Signing
from hostkeeper_coordinator_ssh.ssh_testing import TestRandom, scratch, write_file
from hostkeeper_coordinator_ssh.ssh_testing_rig import OPERATORS as SSH_OPERATORS
from hostkeeper_coordinator_ssh.ssh_tunnel import Tunnels
from hostkeeper_coordinator_ssh.ssh_tunnel_rig import INSTANCE, rig_limits
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.inventory import InventoryRecord
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_coordinator_api.random import ApiRandom
from hostkeeper_coordinator_api.testing import ApiRig


struct SshWorld(Movable):
    """What `attach_ssh` made: the ledger and the book the signing and the tunnels write to, the dialer the tunnels dial through and the fleet keys."""

    var ledger: MemoryLedger
    var book: MemoryBook
    var dialer: Dialer
    var fleet: List[String]
    """The public lines of the fleet keys."""
    var operators: String
    """The path of the operators file."""

    def __init__(out self, var ledger: MemoryLedger, var book: MemoryBook, var dialer: Dialer, var fleet: List[String], var operators: String):
        self.ledger = ledger^
        self.book = book^
        self.dialer = dialer^
        self.fleet = fleet^
        self.operators = operators^


def attach_ssh(mut rig: ApiRig, name: String, signing: Bool = True, tunnels: Bool = True) raises -> SshWorld:
    """Gives `rig`'s `Api` a signing (when `signing`) and tunnels (when `tunnels`), and enrolls `node-07`, `node-08` and `nuc` in its hosts."""
    var dir = scratch(name)
    var operators = dir + "/operators.toml"
    write_file(operators, String(SSH_OPERATORS), 0o644)
    var ledger = MemoryLedger(rig.api.unix_now())
    var book = MemoryBook.over(ledger)
    var dialer = Dialer.scripted()
    var first = TestRandom.counting(1)
    var second = TestRandom.counting(40)
    var third = TestRandom.counting(80)
    var fleet = List[CaKey]()
    fleet.append(generate("t", first).into_key())
    fleet.append(generate("t", second).into_key())
    var plane = generate("t", third).into_key()
    var lines = List[String]()
    lines.append(fleet[0].public_line())
    lines.append(fleet[1].public_line())
    var control_plane_hosts = List[String]()
    control_plane_hosts.append(String("nuc"))
    if signing:
        rig.api.ssh = Optional[Signing[AnyLedger, ApiRandom]](
            Signing[AnyLedger, ApiRandom](
                fleet^,
                0,
                Optional[CaKey](plane^),
                Optional[String](),
                PasswordAuth.KEEP,
                control_plane_hosts^,
                operators.copy(),
                3600,
                String("root"),
                String("admin"),
                AnyLedger(ledger.copy()),
                ApiRandom.counting(),
            )
        )
    if tunnels:
        rig.api.tunnels = Optional[Tunnels](
            Tunnels(AnyBook(book.copy()), String(INSTANCE), rig_limits(22), dialer.copy())
        )
    rig.hosts.hosts.enroll("node-07", "node", "")
    rig.hosts.hosts.enroll("node-08", "node", "")
    rig.hosts.hosts.enroll("nuc", "node", "")
    return SshWorld(ledger^, book^, dialer^, lines^, operators^)


struct ConsoleWorld(Movable):
    """What `attach_console` made: the scratch directory, the scripted tool the console runs the BMC commands on and the paths of the files."""

    var dir: Scratch
    var tool: Scripted
    var files: Paths

    def __init__(out self, var dir: Scratch, var tool: Scripted, var files: Paths):
        self.dir = dir^
        self.tool = tool^
        self.files = files^


def attach_console(mut rig: ApiRig, name: String, operators: String = String(CONSOLE_OPERATORS)) raises -> ConsoleWorld:
    """Gives `rig`'s `Api` the console of hostkeeper_coordinator_console's tests, over a scripted tool, with the hosts `node-02` (a BMC) and
    `mac-01` enrolled and recorded; `operators` is the console operators file's text (alice, who may power, and bob, who may not)."""
    var dir = Scratch.new(name)
    var files = write_files(dir, operators)
    var tool = Scripted()
    rig.api.console = Console(ConsoleFiles.read(files), AnyTool(tool.copy()), Settings.default(), ConsoleSessions(default_bounds()))
    rig.api.console.dial = Dial.fake()
    rig.api.console.neighbors = Neighbors.fake()
    var records = List[InventoryRecord]()
    var data = List[String]()
    data.append(String(NODE_DATA))
    records.append(record(String(NODE), data^, String(NODE_BMC), String()))
    var mac_data = List[String]()
    mac_data.append(String(MAC_DATA))
    records.append(record(String(MAC), mac_data^, String(), String(MAC_SERIAL)))
    var open = rig.api.coordinator.core.ops.open_change(Write.BEFORE_MEMORY)
    open.state.inventory = records^
    _ = rig.api.coordinator.core.ops.land(open^, AuditEntry.new("test", "seed"))
    var addresses = List[String]()
    addresses.append(String(NODE_DATA))
    var node = EnrolledHost(String(NODE), "storage", String())
    node.claims = Claims(addresses^, String(NODE_BMC))
    rig.hosts.hosts.enroll_host(node^)
    var mac = EnrolledHost(String(MAC), "storage", String())
    mac.claims = Claims(List[String](), String(), String(MAC_SERIAL))
    rig.hosts.hosts.enroll_host(mac^)
    return ConsoleWorld(dir^, tool^, files^)
