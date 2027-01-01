# =============================================================================
# test_bmc_report.mojo -- the rules a BMC report keeps (bmc_report.mojo), and a report heard by a coordinator with no enrollment, with
# one, and with one that marks the host a duplicate.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/bmc_report_tests.rs: `a_report_is_read_only_with_a_usable_ipv4_address_and_a_mac` and
# `a_report_without_enrollment_is_dropped_quietly_and_a_broken_one_counted`.
#
# Not ported: grpc/tests/bmc.rs (`a_heartbeats_bmc_is_kept_with_the_hosts_enrollment`): it drives the transport and the enrollment
# store (step H11's, which adapts `BmcNotes` over the enrollment); console/support.rs uses `hear_bmc` for the console (step H13's).
#
# New: `an_address_is_read_as_std_reads_an_ipv4_address` (the grammar of the address at its edges: what `Ipv4Addr::from_str` refuses),
# `a_report_is_kept_with_the_enrollment_of_a_host_that_is_no_duplicate` (the enrollment's two calls: its duplicates and its note),
# `a_mac_is_kept_lower_case_and_colon_separated`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.agent import BmcReport, HeartbeatRequest

from hostkeeper_coordinator_fleet.testing import who

from hostkeeper_coordinator_groups.testing import GroupsRig

from hostkeeper_coordinator_alerts.bmc_report import BmcNotes, FACT, HostBmc, NoBmcNotes, hear_bmc, ipv4, read
from hostkeeper_coordinator_alerts.host_show import empty_heartbeat
from hostkeeper_wire import HostId


def _report(ip: String, mac: String) raises -> BmcReport:
    return BmcReport(ip, mac)


def _read_ip(ip: String) raises -> Optional[String]:
    """The address a report of `ip` with a good MAC is read as; none when it is refused."""
    var bmc = read(_report(ip, "0C:C4:7A:00:00:01"))
    if not bmc:
        return Optional[String]()
    return Optional[String](bmc.value().ip.copy())


def _dots(parts: String) -> String:
    """The address whose numbers `parts` gives separated by commas, written with dots: the addresses of these tests are built
    from their numbers, as the Rust's tests build them with `Ipv4Addr::new`."""
    return parts.replace(",", ".")


# Proves: a report is read only with a usable IPv4 address and a MAC that is not all zeros: the address is read as given (a public
# one, a private one), the MAC is kept lower case and colon-separated; the unspecified, loopback, multicast, broadcast and link-local
# addresses, an IPv6 address (and a mapped one), a short address and none are refused, and so are a MAC of zeros, of five octets, of
# none and of words.
# Catches: a BMC the console would dial at an address nobody can be at, and a MAC kept in the spelling the daemon sent.
def test_a_report_is_read_only_with_a_usable_ipv4_address_and_a_mac() raises:
    var mac = "0C:C4:7A:00:00:01"
    assert_equal(_read_ip("192.0.2.12").value(), "192.0.2.12")
    assert_equal(read(_report("192.0.2.12", mac)).value().mac, "0c:c4:7a:00:00:01")
    var refused: List[String] = [
        "0.0.0.0",
        "127.0.0.1",
        _dots("224,0,0,1"),
        "255.255.255.255",
        _dots("169,254,0,12"),
        "::ffff:192.0.2.12",
        "2001:db8::12",
        "192.0.2",
        "",
    ]
    for i in range(len(refused)):
        assert_true(not _read_ip(refused[i]), refused[i])
    var macs: List[String] = ["00:00:00:00:00:00", "0c:c4:7a:00:00", "", "not a mac"]
    for i in range(len(macs)):
        assert_true(not read(_report("192.0.2.12", macs[i])), macs[i])


# Proves: an address is read as `Ipv4Addr::from_str` reads it: four numbers of one to three digits with no leading zero (`0` alone),
# none above 255, exactly three dots; an address of any other shape (a leading or trailing dot, a space, a sign, a fifth number, a
# letter) is none; the multicast range is 224 to 239 and the link-local range is 169.254.
# Catches: an address written with leading zeros read as another (octal) address, and a range of the special addresses that is off by one.
def test_an_address_is_read_as_std_reads_an_ipv4_address() raises:
    var octets = ipv4(_dots("10,0,20,255"))
    assert_equal(len(octets.value()), 4)
    assert_equal(octets.value()[0], 10)
    assert_equal(octets.value()[3], 255)
    var bad: List[String] = [
        _dots("01,2,3,4"),
        _dots("1,02,3,4"),
        _dots("1,2,3,004"),
        _dots("256,1,1,1"),
        _dots("1,1,1,256"),
        _dots("1,2,3,4,5"),
        "1.2.3",
        _dots(",1,2,3"),
        _dots("1,2,3,"),
        _dots("1,,2,3"),
        _dots("1,2,3,4 "),
        _dots(" 1,2,3,4"),
        _dots("+1,2,3,4"),
        _dots("-1,2,3,4"),
        "1.2.3.a",
        _dots("1234,1,1,1"),
        _dots("1,2,3,0000"),
    ]
    for i in range(len(bad)):
        assert_true(not ipv4(bad[i]), bad[i])
    assert_true(Bool(ipv4("0.0.0.0")))
    assert_true(not _read_ip(_dots("239,255,255,250")))
    assert_true(Bool(_read_ip(_dots("223,255,255,255"))))
    assert_true(Bool(_read_ip(_dots("240,0,0,1"))))
    assert_true(not _read_ip("127.255.255.255"))
    assert_true(Bool(_read_ip(_dots("128,0,0,1"))))
    assert_true(not _read_ip(_dots("169,254,255,255")))
    assert_true(Bool(_read_ip(_dots("169,253,0,1"))))
    assert_true(Bool(_read_ip(_dots("169,255,0,1"))))
    assert_true(Bool(_read_ip(_dots("0,0,0,1"))))
    assert_true(Bool(_read_ip(_dots("255,255,255,254"))))


# Proves: a MAC is kept lower case and colon-separated whatever its spelling (upper case with dashes, twelve digits with no
# separator).
# Catches: two spellings of one address taken for two BMCs, so that the enrollment would be written at every heartbeat.
def test_a_mac_is_kept_lower_case_and_colon_separated() raises:
    assert_equal(read(_report("192.0.2.12", "0C-C4-7A-00-00-01")).value().mac, "0c:c4:7a:00:00:01")
    assert_equal(read(_report("192.0.2.12", "0cc47a000001")).value().mac, "0c:c4:7a:00:00:01")


def _carrying(bmc: Optional[BmcReport]) raises -> HeartbeatRequest:
    var out = empty_heartbeat()
    out.bmc = bmc.copy()
    return out^


def _dropped(rig: GroupsRig) raises -> UInt64:
    return rig.c.core.extras_dropped(String(FACT))


# Proves: a report heard by a coordinator without enrollment is dropped quietly (no count) and a broken one is counted as the dropped
# fact `bmc`; a heartbeat with none is nothing.
# Catches: a coordinator without enrollment that counts every good report as a fault, and a broken report that is not counted.
def test_a_report_without_enrollment_is_dropped_quietly_and_a_broken_one_counted() raises:
    var rig = GroupsRig()
    var host = who("s1", "storage")
    var notes = NoBmcNotes()
    hear_bmc(rig.c.core, notes, host, empty_heartbeat())
    hear_bmc(rig.c.core, notes, host, _carrying(Optional[BmcReport](_report("192.0.2.12", "0c:c4:7a:00:00:01"))))
    assert_equal(_dropped(rig), 0)
    hear_bmc(rig.c.core, notes, host, _carrying(Optional[BmcReport](_report("0.0.0.0", "0c:c4:7a:00:00:01"))))
    assert_equal(_dropped(rig), 1)


struct _Noted(Copyable, Movable):
    var host: String
    var bmc: HostBmc

    def __init__(out self, host: String, bmc: HostBmc):
        self.host = host.copy()
        self.bmc = bmc.copy()


struct _Enrolled(BmcNotes, Movable):
    """An enrollment that records what is noted with it, and whose duplicates a test names."""

    var duplicates: List[String]
    var noted: List[_Noted]

    def __init__(out self):
        self.duplicates = List[String]()
        self.noted = List[_Noted]()

    def has_enrollment(self) -> Bool:
        return True

    def is_duplicate(mut self, host: HostId) -> Bool:
        for i in range(len(self.duplicates)):
            if self.duplicates[i] == host.as_str():
                return True
        return False

    def note_bmc(mut self, host: HostId, bmc: HostBmc):
        self.noted.append(_Noted(host.as_str(), bmc))


# Proves: a report that keeps the rules is kept with the host's enrollment (the address and the MAC as read), a report of a host the
# enrollment marks a duplicate is not, a broken one is counted and not kept, and a heartbeat with no report keeps nothing.
# Catches: two daemons of one host id that write the BMC's record in turn, and a broken report kept beside the one before.
def test_a_report_is_kept_with_the_enrollment_of_a_host_that_is_no_duplicate() raises:
    var rig = GroupsRig()
    var notes = _Enrolled()
    notes.duplicates.append("s2")
    var good = _carrying(Optional[BmcReport](_report("192.0.2.12", "0C:C4:7A:00:00:01")))
    hear_bmc(rig.c.core, notes, who("s1", "storage"), empty_heartbeat())
    assert_equal(len(notes.noted), 0)
    hear_bmc(rig.c.core, notes, who("s1", "storage"), good)
    hear_bmc(rig.c.core, notes, who("s2", "storage"), good)
    assert_equal(len(notes.noted), 1)
    assert_equal(notes.noted[0].host, "s1")
    assert_equal(notes.noted[0].bmc, HostBmc("192.0.2.12", "0c:c4:7a:00:00:01"))
    assert_equal(_dropped(rig), 0)
    hear_bmc(rig.c.core, notes, who("s1", "storage"), _carrying(Optional[BmcReport](_report("127.0.0.1", "0c:c4:7a:00:00:01"))))
    assert_equal(len(notes.noted), 1)
    assert_equal(_dropped(rig), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
