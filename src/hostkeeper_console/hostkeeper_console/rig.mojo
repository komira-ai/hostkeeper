# =============================================================================
# rig.mojo -- what the tests of the BMC calls share: a BMC at a fixed address with the inventory's MAC, a credential, and the
# scripted tool, with the texts and the records they compare.
# =============================================================================
#
# The port of the fixture of crates/hostkeeper-console/src/bmc_tests.rs (`Fixture`, `args`, `opened`, `asked` and the constants),
# which crates/hostkeeper-console/src/sol_tests.rs reuses. An ordinary module, as `scripted.mojo` is, so that the coordinator's
# tests can script the same BMC.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_config.ip import IpAddr
from hostkeeper_enrollment.names import MacAddress

from hostkeeper_console.address import Address
from hostkeeper_console.bmc import Bmc, MAC_READ
from hostkeeper_console.credential import BmcCredential
from hostkeeper_console.ipmi import SOL_ESCAPE, Settings
from hostkeeper_console.scripted import Scripted, Seen

comptime MAC: StaticString = "0c:c4:7a:00:00:02"
"""The MAC of the host's inventory record."""
comptime MAC_ANSWER: StaticString = " 11 0c c4 7a 00 00 02\n"
"""The answer of a BMC that has it."""
comptime OTHER_MAC_ANSWER: StaticString = " 11 0c c4 7a 00 00 09\n"
"""The answer of a BMC that has another MAC."""
comptime NO_SESSION: StaticString = "Error: Unable to establish IPMI v2 / RMCP+ session\n"
"""What the tool prints when it cannot open a session, whatever the cause, at its default verbosity."""
comptime PASSWORD: StaticString = "a long random pass"
"""The BMC password of the fixture."""


struct Fixture(Movable):
    """A scripted tool, and the address, credential and settings a `Bmc` over it is made of."""

    var tool: Scripted
    var address: Address
    var credential: ArcPointer[BmcCredential]
    var settings: Settings
    var mac: MacAddress

    def __init__(out self) raises:
        self.tool = Scripted()
        self.address = Address(ip=IpAddr.v4(192, 0, 2, 12))
        self.credential = ArcPointer[BmcCredential](
            BmcCredential.parse(String('user = "ADMIN"\npassword = "', PASSWORD, '"\n'))
        )
        self.settings = Settings.default()
        self.mac = MacAddress.parse(String(MAC))

    def bmc(self) -> Bmc[Scripted]:
        """The BMC of the fixture: its address, credential and settings, and the MAC of the record."""
        return Bmc[Scripted](self.tool, self.address, self.credential, self.settings, self.mac)


def args(verbose: Bool) -> List[String]:
    """The arguments of a session at the fixture's BMC with the default settings, `-v` among them when `verbose`."""
    var out = List[String]()
    out.append("-I")
    out.append("lanplus")
    out.append("-H")
    out.append("192.0.2.12")
    out.append("-U")
    out.append("ADMIN")
    out.append("-E")
    out.append("-C")
    out.append("3")
    out.append("-L")
    out.append("ADMINISTRATOR")
    out.append("-N")
    out.append("1")
    out.append("-R")
    out.append("2")
    if verbose:
        out.append("-v")
    out.append("shell")
    return out^


def opened(verbose: Bool) -> Seen:
    """The open of a shell session at the fixture's BMC."""
    return Seen.open(args(verbose), Optional[UInt8](), String(PASSWORD))


def activation() -> Seen:
    """The open of the activating run: the default arguments with `sol activate` in place of `shell`, and the escape byte."""
    var out = args(False)
    _ = out.pop()
    out.append("sol")
    out.append("activate")
    return Seen.open(out, Optional[UInt8](SOL_ESCAPE), String(PASSWORD))


def asked(command: String) -> Seen:
    """A command sent in the open session."""
    return Seen.ask(command)


def show(seen: List[Seen]) -> String:
    """What was seen, as text for a failure's message."""
    var out = String("[")
    for i in range(len(seen)):
        if i > 0:
            out += ", "
        out += String(seen[i])
    out += "]"
    return out^
