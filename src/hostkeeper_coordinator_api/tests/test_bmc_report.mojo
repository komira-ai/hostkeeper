# =============================================================================
# test_bmc_report.mojo -- the rules a BMC report keeps, and a report heard by a coordinator without enrollment (bmc_report.mojo).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/bmc_report_tests.rs: a_report_is_read_only_with_a_usable_ipv4_address_and_a_mac ->
# the same name, a_report_without_enrollment_is_dropped_quietly_and_a_broken_one_counted -> the same name. The report a heartbeat carries end to end
# (`grpc/tests/bmc.rs`) is test_enrollment_port's `a_heartbeats_bmc_is_kept_with_the_hosts_enrollment`; the same over the host groups' fake enrollment is
# `a_report_is_kept_with_the_enrolled_host` below. The duplicate-host rule of the module's doc (a duplicate host's report is not kept) has no Rust test and the
# fakes of this package mark no host duplicate, so it is the port's (`is_duplicate` is tested in test_enrollment_port).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_fleet.testing import who
from hostkeeper_proto.agent import (
    AgentInfo,
    BmcReport,
    ServiceBeat,
    FullDiskAccess,
    HeartbeatRequest,
    Platform,
    TrustedRootReason,
)

from hostkeeper_coordinator_api.bmc_report import hear_bmc, read_bmc
from hostkeeper_coordinator_api.enrolling import NoEnrolling
from hostkeeper_coordinator_api.testing import ApiRig, BareRig

comptime MAC: StaticString = "0C:C4:7A:00:00:01"


def _report(ip: String, mac: String) -> BmcReport:
    return BmcReport(ip.copy(), mac.copy())


def _beat(bmc: Optional[BmcReport]) -> HeartbeatRequest:
    """A heartbeat of a Linux host with no service that carries `bmc`."""
    var request = HeartbeatRequest(
        Platform(Platform.PLATFORM_LINUX_X86_64),
        Optional[AgentInfo](),
        List[String](),
        List[ServiceBeat](),
        None,
        None,
        None,
        None,
        TrustedRootReason(TrustedRootReason.TRUSTED_ROOT_REASON_UNSPECIFIED),
        List[String](),
        None,
        None,
        None,
        None,
        None,
        None,
        None,
        None,
        FullDiskAccess(FullDiskAccess.FULL_DISK_ACCESS_UNSPECIFIED),
        None,
        None,
    )
    request.bmc = bmc.copy()
    return request^


def _ip(ip: String) -> Optional[String]:
    var read = read_bmc(_report(ip, String(MAC)))
    if not read:
        return Optional[String]()
    return Optional[String](read.value().ip.copy())


# Proves: an IPv4 address in dotted decimal and a MAC as the inventory takes one are read, the MAC in any case and written in its one spelling; an address no BMC
# can be reached at (unspecified, loopback, link-local, multicast, broadcast), an IPv6 or malformed address (leading zeros, too few or too many fields, a field over
# 255, a sign, a space) and a malformed or all-zero MAC are refused.
# Catches: `0.0.0.0` (a BMC with no lease yet) or a loopback, link-local, multicast or broadcast address kept and dialled, an IPv6 address taken where the report says
# IPv4, and the all-zero MAC of an unconfigured channel kept.
def test_a_report_is_read_only_with_a_usable_ipv4_address_and_a_mac() raises:
    """Proves: the accepted and the refused spellings of both fields."""
    assert_equal(_ip("192.0.2.12").value(), "192.0.2.12")
    assert_equal(read_bmc(_report("192.0.2.12", String(MAC))).value().mac, "0c:c4:7a:00:00:01")
    var private_ip = String(10, ".", 255, ".", 0, ".", 1)
    assert_equal(_ip(private_ip).value(), private_ip)
    var low = String(0, ".", 1, ".", 2, ".", 3)
    assert_equal(_ip(low).value(), low)
    var multicast = String(224, ".", 0, ".", 0, ".", 1)
    var link_local = String(169, ".", 254, ".", 0, ".", 12)
    var edge = String(239, ".", 255, ".", 255, ".", 255)
    var refused = List[String]()
    for one in ["0.0.0.0", "127.0.0.1", "127.255.255.254", "255.255.255.255", "::ffff:192.0.2.12", "2001:db8::12", "192.0.2", "", "192.0.2.12.1"]:
        refused.append(String(one))
    for one in ["192.0.2.256", "192.0.02.12", "192.0.2.1234", "+192.0.2.4", "1.2.3. 4", "1..2.3", "1.2.3.", ".1.2.3", "a.b.c.d", "192.0.2.12 "]:
        refused.append(String(one))
    refused.append(multicast.copy())
    refused.append(link_local.copy())
    refused.append(edge.copy())
    for i in range(len(refused)):
        assert_false(Bool(_ip(refused[i])), refused[i])
    var macs = List[String]()
    for one in ["00:00:00:00:00:00", "0c:c4:7a:00:00", "", "not a mac"]:
        macs.append(String(one))
    for i in range(len(macs)):
        assert_false(Bool(read_bmc(_report("192.0.2.12", macs[i]))), macs[i])


# Proves: a heartbeat with no report and one with a report to a coordinator without enrollment change nothing and count nothing; a report that breaks a rule is
# counted under `bmc`.
# Catches: a coordinator without enrollment failing on a report, and a broken report not counted.
def test_a_report_without_enrollment_is_dropped_quietly_and_a_broken_one_counted() raises:
    """Proves: no count after a report of none and a good one, one after a broken one."""
    var rig = BareRig()
    var host = who("s1", "storage")
    hear_bmc(rig.api, host, _beat(Optional[BmcReport]()))
    hear_bmc(rig.api, host, _beat(Optional[BmcReport](_report("192.0.2.12", "0c:c4:7a:00:00:01"))))
    assert_equal(rig.api.coordinator.core.extras_dropped("bmc"), UInt64(0))
    hear_bmc(rig.api, host, _beat(Optional[BmcReport](_report("0.0.0.0", "0c:c4:7a:00:00:01"))))
    assert_equal(rig.api.coordinator.core.extras_dropped("bmc"), UInt64(1))


# Proves: a report of an enrolled host is kept with it (the host groups' fake keeps it as the store does).
# Catches: a report that never reaches the enrollment.
def test_a_report_is_kept_with_the_enrolled_host() raises:
    """Proves: the host's BMC after a report is the report's, in its one spelling."""
    var rig = ApiRig()
    rig.hosts.hosts.enroll("s1", "storage", "")
    var host = who("s1", "storage")
    hear_bmc(rig.api, host, _beat(Optional[BmcReport](_report("192.0.2.12", String(MAC)))))
    var kept = rig.hosts.hosts.enrolled_host("s1").value().bmc.copy()
    assert_equal(kept.value().ip, "192.0.2.12")
    assert_equal(kept.value().mac, "0c:c4:7a:00:00:01")


# Proves: a coordinator with no enrollment keeps nothing of a BMC a caller hands it, and does not fail.
# Catches: a port that fails on a fact it has nowhere to keep.
def test_a_coordinator_with_no_enrollment_keeps_no_bmc() raises:
    """Proves: `note_bmc` of `NoEnrolling` returns and changes nothing it holds."""
    var none = NoEnrolling()
    none.note_bmc(who("s1", "storage").host_id, String("192.0.2.10"), String("0c:c4:7a:00:00:01"))
    assert_false(none.has_enrollment())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
