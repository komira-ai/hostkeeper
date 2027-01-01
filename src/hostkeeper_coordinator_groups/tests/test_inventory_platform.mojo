# =============================================================================
# test_inventory_platform.mojo -- the platform of an inventory record.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/inventory_platform_tests.rs (network-install design, section 11, "The record's
# platform"): `AddRecord` takes a Linux platform or none, `ListRecords` shows it, a restart keeps it, the audit reason names it,
# and a platform that is not a Linux one is refused before anything is written.
# Differences: the store's `Platform` names the Mac `macos-arm64` where the Rust `Platform` says `darwin-arm64`, so the test of the
# mapping to the proto reads the proto's name off an explicit table (and checks the table covers every platform) instead of
# deriving it from `as_str`; a restart is a new coordinator over what the fake holds.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_config.platform import Platform

from hostkeeper_proto.agent import Platform as ProtoPlatform
from hostkeeper_proto.enrollment import EnrollmentRefusal

from hostkeeper_coordinator_groups.inventory_calls import platform_proto
from hostkeeper_coordinator_groups.testing_inventory import Inv, add_of, strs

comptime _E = EnrollmentRefusal


def _add_with(host: String, mac: String, platform: Int) -> type_of(add_of("x", List[String](), "")):
    """An add of `host` with one data MAC and the platform number `platform`."""
    var request = add_of(host, strs(mac), "")
    request.platform = ProtoPlatform(platform)
    return request^


def _listed(mut inv: Inv) raises -> String:
    """The platforms the coordinator lists, by host id, as the numbers on the wire."""
    var all = inv.list(0, "")
    var text = String()
    for i in range(len(all.records)):
        text += all.records[i].host_id + "=" + String(all.records[i].platform.value) + ";"
    return text^


# Proves: a record added with each Linux platform, and one with none, answers the platform it was given, lists it, and keeps it
# across a restart, in host id order.
# Catches: a platform dropped between the request and the record, or lost when the store is read again.
def test_a_record_keeps_the_linux_platform_it_was_added_with_across_a_restart() raises:
    var inv = Inv()
    var x86 = inv.add(_add_with("db-1", "0c:c4:7a:00:00:01", ProtoPlatform.PLATFORM_LINUX_X86_64))
    assert_equal(x86.record.value().platform.value, ProtoPlatform.PLATFORM_LINUX_X86_64)
    var arm = inv.add(_add_with("db-2", "0c:c4:7a:00:00:02", ProtoPlatform.PLATFORM_LINUX_ARM64))
    assert_equal(arm.record.value().platform.value, ProtoPlatform.PLATFORM_LINUX_ARM64)
    var none = inv.add(_add_with("db-3", "0c:c4:7a:00:00:03", ProtoPlatform.PLATFORM_UNSPECIFIED))
    assert_equal(none.record.value().platform.value, 0)
    var want = "db-1=1;db-2=2;db-3=0;"
    assert_equal(_listed(inv), want)
    inv.w.rig.restart()
    assert_equal(_listed(inv), want)


# Proves: the audit reason of `record_add` ends with `platform <name>` when the record states one, and has no such part when it
# states none.
# Catches: a platform that changes the record without the audit saying so.
def test_the_record_add_audit_reason_names_the_platform() raises:
    var inv = Inv()
    var with_one = inv.add(_add_with("db-1", "0c:c4:7a:00:00:01", ProtoPlatform.PLATFORM_LINUX_ARM64))
    var until = with_one.record.value().approve_until_unix
    assert_equal(
        with_one.entry.value().reason.value(),
        "role storage; data 0c:c4:7a:00:00:01; approve until " + String(until) + "; platform linux-arm64",
    )
    var without = inv.add(_add_with("db-2", "0c:c4:7a:00:00:02", 0))
    var later = without.record.value().approve_until_unix
    assert_equal(
        without.entry.value().reason.value(),
        "role storage; data 0c:c4:7a:00:00:02; approve until " + String(later),
    )


# Proves: an add naming the Mac platform, or a number this release does not know (also a negative one), is refused
# `invalid_request`; nothing is listed, kept or audited.
# Catches: a record that `hostkeeper-pxe` could never install, or a number kept that no release can name, accepted into the
# inventory.
def test_a_platform_that_is_not_linux_is_refused_and_nothing_is_written() raises:
    var inv = Inv()
    var numbers = List[Int]()
    numbers.append(ProtoPlatform.PLATFORM_DARWIN_ARM64)
    numbers.append(99)
    numbers.append(-1)
    for i in range(len(numbers)):
        assert_equal(
            inv.add_refusal(_add_with("db-1", "0c:c4:7a:00:00:01", numbers[i])),
            _E.ENROLLMENT_REFUSAL_INVALID_REQUEST,
            "platform " + String(numbers[i]),
        )
    assert_equal(len(inv.hosts()), 0)
    var state = inv.w.rig.c.core.ops.state()
    assert_equal(len(state.inventory), 0)
    assert_equal(len(inv.w.audit()), 0)


# Proves: every platform maps to the one `hostkeeper.agent.v1` names the same way (Linux x86_64, Linux arm64, and the Mac's
# `PLATFORM_DARWIN_ARM64`).
# Catches: two platforms crossed in the mapping, or a platform added to `Platform` and not to the proto.
def test_each_platform_maps_to_the_proto_platform_of_its_name() raises:
    var all = Platform.all()
    assert_equal(len(all), 3)
    for i in range(len(all)):
        var name = platform_proto(all[i]).json_name()
        if all[i] == Platform.LINUX_X86_64:
            assert_equal(name, "PLATFORM_LINUX_X86_64")
        elif all[i] == Platform.LINUX_ARM64:
            assert_equal(name, "PLATFORM_LINUX_ARM64")
        else:
            assert_equal(name, "PLATFORM_DARWIN_ARM64")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
