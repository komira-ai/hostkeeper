# =============================================================================
# test_address.mojo -- the neighbour table's reader, the order in which a call tries a BMC's addresses and the error it ends with,
# and the answer's account of an address (address.mojo).
# =============================================================================
#
# Ports (crates/hostkeeper-coordinator/src/console/address_tests.rs): the_first_complete_entry_of_the_mac_is_its_address,
# the_table_is_read_from_its_file_at_each_lookup, the_call_is_made_once_at_the_first_address_whose_check_passes,
# a_call_that_fails_is_not_made_again_elsewhere, no_address_that_passes_its_check_says_how,
# the_answer_names_the_address_and_where_it_was_found.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.ip import IpAddr
from hostkeeper_console.address import Address
from hostkeeper_console.bmc_types import BmcError
from hostkeeper_console.testing_files import Scratch
from hostkeeper_enrollment.names import MacAddress
from hostkeeper_proto.console import ConsoleAddressSource
from hostkeeper_steps._sys import write_atomic

from hostkeeper_coordinator_console.address import AtAddress, Found, Neighbors, Source, arp_entry, through_addresses

comptime _HEADING = "IP address       HW type     Flags       HW address            Mask     Device\n"


def _mac(text: String) raises -> MacAddress:
    return MacAddress.parse(text)


def _ip(last: Int) -> IpAddr:
    return IpAddr.v4(192, 0, 2, UInt8(last))


def _is_ip(got: Optional[IpAddr], last: Int) -> Bool:
    return Bool(got) and got.value() == _ip(last)


# Proves: the first complete entry of the MAC (flags nonzero, a parseable address and flags) is its address, whatever the case of the
# MAC; another MAC has its own entry; a table with no entry, only the heading, or nothing holds none; the first line is always the
# heading.
# Catches: an incomplete entry (flags 0x0) taken for a neighbour, a line read for the heading, and a MAC matched by case.
def test_the_first_complete_entry_of_the_mac_is_its_address() raises:
    var bmc = _mac("0c:c4:7a:00:00:01")
    var table = String(
        _HEADING,
        "192.0.2.5        0x1         0x2         0c:c4:7a:00:00:09     *        eth0\n",
        "192.0.2.6        0x1         0x0         0c:c4:7a:00:00:01     *        eth0\n",
        "192.0.2.7        0x1\n",
        "192.0.2.8        0x1         0xzz        0c:c4:7a:00:00:01     *        eth0\n",
        "not-an-ip        0x1         0x2         0c:c4:7a:00:00:01     *        eth0\n",
        "192.0.2.12       0x1         0x6         0C:C4:7A:00:00:01     *        eth0\n",
        "192.0.2.13       0x1         0x2         0c:c4:7a:00:00:01     *        eth1\n",
    )
    assert_true(_is_ip(arp_entry(table, bmc), 12))
    assert_true(_is_ip(arp_entry(table, _mac("0c:c4:7a:00:00:09")), 5))
    assert_false(Bool(arp_entry(table, _mac("0c:c4:7a:00:00:02"))))
    assert_false(Bool(arp_entry(String(_HEADING), bmc)))
    assert_false(Bool(arp_entry(String(), bmc)))
    var heading_like = "192.0.2.12       0x1         0x2         0c:c4:7a:00:00:01     *        eth0\n"
    assert_false(Bool(arp_entry(String(heading_like), bmc)))


# Proves: the table is read from its file at each lookup: no file holds no entry, a file of the heading alone none, and an entry
# written later is found by the same table.
# Catches: a table read once at its start, which would never see a neighbour that appears, and a missing file that fails the call.
def test_the_table_is_read_from_its_file_at_each_lookup() raises:
    var dir = Scratch.new("console-arp-file")
    var table = Neighbors.arp(dir.join("arp"))
    var bmc = _mac("0c:c4:7a:00:00:01")
    assert_false(Bool(table.lookup(bmc)))
    _ = dir.put_text("arp", String(_HEADING), 0o644)
    assert_false(Bool(table.lookup(bmc)))
    _ = dir.put_text("arp", String(_HEADING, "192.0.2.12 0x1 0x2 0c:c4:7a:00:00:01 * eth0\n"), 0o644)
    assert_true(_is_ip(table.lookup(bmc), 12))
    var fake = Neighbors.fake()
    var copy = fake.copy()
    assert_false(Bool(copy.lookup(bmc)))
    fake.put(bmc, _ip(5))
    assert_true(_is_ip(copy.lookup(bmc), 5))
    fake.put(bmc, _ip(6))
    assert_true(_is_ip(copy.lookup(bmc), 6))
    _ = dir^


def _found(last: Int, source: Source) -> Found:
    return Found.of(Address(ip=_ip(last)), source)


struct _Recorder(AtAddress):
    """The checks' answers in order (the first beyond them is unreachable) and the call's; what was made, as text."""

    var checks: List[Int]
    """Each check's error kind, or -1 for a pass."""
    var next: Int
    var called: Int
    """The call's error kind, or -1 for a pass."""
    var made: List[String]

    def __init__(out self, var checks: List[Int], called: Int):
        self.checks = checks^
        self.next = 0
        self.called = called
        self.made = List[String]()

    def check(mut self, address: Address) raises BmcError:
        self.made.append(String("check ", address))
        var kind = BmcError.UNREACHABLE
        if self.next < len(self.checks):
            kind = self.checks[self.next]
        self.next += 1
        if kind >= 0:
            raise BmcError(kind)

    def call(mut self, address: Address) raises BmcError:
        self.made.append(String("call ", address))
        if self.called >= 0:
            raise BmcError(self.called)


def _checks(*kinds: Int) -> List[Int]:
    var out = List[Int]()
    for k in kinds:
        out.append(k)
    return out^


def _run(addresses: List[Found], var checks: List[Int], called: Int, mut made: List[String]) -> Int:
    """The error kind `through_addresses` ended with, -1 for none, and -2 - i for a call made at address i."""
    var at = _Recorder(checks^, called)
    var out = -1
    try:
        out = -2 - through_addresses("node-02", addresses, at)
    except why:
        out = why.kind
    made = at.made.copy()
    return out


def _addresses() -> List[Found]:
    var out = List[Found]()
    out.append(_found(12, Source.HEARTBEAT))
    out.append(_found(77, Source.NEIGHBOR_TABLE))
    out.append(_found(99, Source.NEIGHBOR_TABLE))
    return out^


def _one() -> List[Found]:
    var out = List[Found]()
    out.append(_found(12, Source.HEARTBEAT))
    return out^


def _two() -> List[Found]:
    var out = List[Found]()
    out.append(_found(12, Source.HEARTBEAT))
    out.append(_found(77, Source.NEIGHBOR_TABLE))
    return out^


def _is_made(made: List[String], *steps: String) raises:
    assert_equal(len(made), len(steps))
    var i = 0
    for s in steps:
        assert_equal(made[i], s)
        i += 1


# Proves: one address is called at once with no check (the call checks the MAC itself); with more, each is checked in turn and the
# call is made once at the first that passes, and the place of that address is answered.
# Catches: a command sent to an address that was never checked, and one sent at more than one address.
def test_the_call_is_made_once_at_the_first_address_whose_check_passes() raises:
    var made = List[String]()
    assert_equal(_run(_one(), List[Int](), -1, made), -2)
    _is_made(made, "call 192.0.2.12")
    assert_equal(_run(_addresses(), _checks(-1), -1, made), -2)
    _is_made(made, "check 192.0.2.12", "call 192.0.2.12")
    assert_equal(_run(_addresses(), _checks(BmcError.UNREACHABLE, BmcError.ADDRESS_MISMATCH, -1), -1, made), -4)
    _is_made(made, "check 192.0.2.12", "check 192.0.2.77", "check 192.0.2.99", "call 192.0.2.99")


# Proves: a call that fails is not made again at another address: its error is the answer.
# Catches: a command repeated at a second address after its answer was lost, which would power-cycle a host twice.
def test_a_call_that_fails_is_not_made_again_elsewhere() raises:
    var made = List[String]()
    assert_equal(_run(_two(), _checks(-1), BmcError.UNREACHABLE, made), BmcError.UNREACHABLE)
    _is_made(made, "check 192.0.2.12", "call 192.0.2.12")


# Proves: when no address passes its check the error is a mismatch if each BMC answered with another MAC and unreachable if any
# did not answer, in whichever order; a refused credential or a busy BMC at a check ends the tries at once.
# Catches: an unreachable BMC reported as a mismatch (which sends the operator to the inventory), and tries that go on after a
# refused credential, which would lock the account.
def test_no_address_that_passes_its_check_says_how() raises:
    var made = List[String]()
    var mismatch = BmcError.ADDRESS_MISMATCH
    var unreachable = BmcError.UNREACHABLE
    assert_equal(_run(_two(), _checks(mismatch, mismatch), -1, made), mismatch)
    _is_made(made, "check 192.0.2.12", "check 192.0.2.77")
    assert_equal(_run(_two(), _checks(unreachable, mismatch), -1, made), unreachable)
    assert_equal(_run(_two(), _checks(mismatch, unreachable), -1, made), unreachable)
    _is_made(made, "check 192.0.2.12", "check 192.0.2.77")
    assert_equal(_run(_two(), _checks(BmcError.AUTH_FAILED, -1), -1, made), BmcError.AUTH_FAILED)
    _is_made(made, "check 192.0.2.12")
    assert_equal(_run(_two(), _checks(BmcError.BUSY, -1), -1, made), BmcError.BUSY)
    _is_made(made, "check 192.0.2.12")


# Proves: the answer names the address as text and where it was found, with its staleness and the time it was reported.
# Catches: an address given by a name shown as an address, and a stale heartbeat address shown as fresh.
def test_the_answer_names_the_address_and_where_it_was_found() raises:
    var named = Found.of(Address(name="bmc-03.lab.example"), Source.TARGETS_FILE).to_proto()
    assert_equal(named.address, "bmc-03.lab.example")
    assert_equal(named.source.value, ConsoleAddressSource.CONSOLE_ADDRESS_SOURCE_TARGETS_FILE)
    assert_false(named.stale)
    assert_equal(Int(named.reported_unix), 0)
    var stale = _found(12, Source.HEARTBEAT)
    stale.stale = True
    stale.reported_unix = 1_800_000_000
    var proto = stale.to_proto()
    assert_equal(proto.address, "192.0.2.12")
    assert_equal(proto.source.value, ConsoleAddressSource.CONSOLE_ADDRESS_SOURCE_HEARTBEAT)
    assert_true(proto.stale)
    assert_equal(Int(proto.reported_unix), 1_800_000_000)
    assert_equal(
        _found(77, Source.NEIGHBOR_TABLE).to_proto().source.value,
        ConsoleAddressSource.CONSOLE_ADDRESS_SOURCE_NEIGHBOR_TABLE,
    )
    assert_true(Source.HEARTBEAT != Source.TARGETS_FILE)
    assert_equal(String(Source.NEIGHBOR_TABLE), "NeighborTable")
    assert_equal(String(Source.TARGETS_FILE), "TargetsFile")
    assert_equal(String(Source.HEARTBEAT), "Heartbeat")


# Proves: the flags of an entry are read as hex digits of either case and at most eight of them (a `u32`): `0xA` and `0xf` are flags, the
# bare `0x` and nine digits are none, and the last line of a table needs no line end.
# Catches: flags of upper case taken for none, a number wider than a `u32` read as flags, and a last entry lost for want of a line feed.
def test_flags_are_hex_digits_of_at_most_eight_and_the_last_line_needs_no_line_end() raises:
    var bmc = _mac("0c:c4:7a:00:00:01")
    var upper = String(_HEADING, "192.0.2.12 0x1 0xA 0c:c4:7a:00:00:01 * eth0")
    assert_true(_is_ip(arp_entry(upper, bmc), 12))
    var lower = String(_HEADING, "192.0.2.12 0x1 0xf 0c:c4:7a:00:00:01 * eth0\n")
    assert_true(_is_ip(arp_entry(lower, bmc), 12))
    var empty = String(_HEADING, "192.0.2.12 0x1 0x 0c:c4:7a:00:00:01 * eth0\n")
    assert_false(Bool(arp_entry(empty, bmc)))
    var wide = String(_HEADING, "192.0.2.12 0x1 0x123456789 0c:c4:7a:00:00:01 * eth0\n")
    assert_false(Bool(arp_entry(wide, bmc)))
    var widest = String(_HEADING, "192.0.2.12 0x1 0x1234567a 0c:c4:7a:00:00:01 * eth0\n")
    assert_true(_is_ip(arp_entry(widest, bmc), 12))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
