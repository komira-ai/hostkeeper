# =============================================================================
# test_collect_proto.mojo -- the makers of the generated maintenance messages, which have no default and no `__eq__`.
# =============================================================================
#
# New in the Mojo port: Rust's `..Default::default()` is a maker here (`new_host`, `new_section_host`, `new_due`, `new_xcode`,
# `new_mac`, `new_report`). A message equals another when `encode_proto` gives the same bytes, and the empty message encodes to no
# bytes, so a maker's defaults are asserted both by fields and by that encoding.
#
# Tests:
#   * test_a_host_is_made_empty_or_with_the_fields_given -- `new_host()` has empty texts and boot time 0 and encodes to nothing; each
#     field given lands in its own place. Catches two texts swapped in the positional constructor.
#   * test_a_section_host_gives_the_six_fields_a_linux_collector_reads -- the six land in their fields; build and serial stay empty.
#     Catches a section host that fills the Mac's fields.
#   * test_a_due_item_has_the_fields_given -- kind, versions, flags and label as given. Catches `from_` and `to` swapped.
#   * test_an_xcode_is_made_empty_or_with_the_fields_given -- defaults empty and false; fields as given. Catches a default `selected`.
#   * test_the_mac_facts_start_unspecified_and_empty -- FileVault unspecified, false, no free size, no account, no tools, no conflicts;
#     encodes to nothing. Catches a default that is `off` rather than unspecified.
#   * test_a_report_starts_with_no_part_and_no_entry -- no host, no Mac, no run, no probe, no refusal, empty lists, zeros; encodes to
#     nothing. Catches a report that starts with an empty host, which the heartbeat would send as present.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import encode_json, encode_proto

from hostkeeper_proto.agent_maintenance import FileVaultState, MaintenanceKind

from hostkeeper_daemon_maintenance.collect_proto import (
    new_due,
    new_host,
    new_mac,
    new_report,
    new_section_host,
    new_xcode,
)


# Proves `new_host()` is the empty host (encoding to no bytes) and that every field given lands in its own place. Catches two texts
# swapped in the positional constructor.
def test_a_host_is_made_empty_or_with_the_fields_given() raises:
    var empty = new_host()
    assert_equal(empty.os_name, "")
    assert_equal(empty.os_version, "")
    assert_equal(empty.os_build, "")
    assert_equal(empty.hardware_serial, "")
    assert_equal(empty.running_kernel, "")
    assert_equal(empty.newest_kernel, "")
    assert_equal(empty.boot_id, "")
    assert_equal(empty.boot_unix, 0)
    assert_equal(encode_json(empty), "{}")
    var host = new_host("ubuntu", "24.04", "build-7", "serial-9", "6.8.0-1", "6.8.0-2", "boot-x", 1_800_000_000)
    assert_equal(host.os_name, "ubuntu")
    assert_equal(host.os_version, "24.04")
    assert_equal(host.os_build, "build-7")
    assert_equal(host.hardware_serial, "serial-9")
    assert_equal(host.running_kernel, "6.8.0-1")
    assert_equal(host.newest_kernel, "6.8.0-2")
    assert_equal(host.boot_id, "boot-x")
    assert_equal(host.boot_unix, 1_800_000_000)
    var named = new_host(os_name="alpine")
    assert_equal(named.os_name, "alpine")
    assert_equal(named.os_version, "")


# Proves the six fields a Linux collector reads land in their fields and the Mac's two stay empty. Catches a section host that fills
# the build or the serial.
def test_a_section_host_gives_the_six_fields_a_linux_collector_reads() raises:
    var host = new_section_host("debian", "12", "6.1.0-1", "6.1.0-2", "boot-y", 1_800_000_100)
    assert_equal(host.os_name, "debian")
    assert_equal(host.os_version, "12")
    assert_equal(host.os_build, "")
    assert_equal(host.hardware_serial, "")
    assert_equal(host.running_kernel, "6.1.0-1")
    assert_equal(host.newest_kernel, "6.1.0-2")
    assert_equal(host.boot_id, "boot-y")
    assert_equal(host.boot_unix, 1_800_000_100)
    assert_equal(encode_proto(host), encode_proto(new_host("debian", "12", "", "", "6.1.0-1", "6.1.0-2", "boot-y", 1_800_000_100)))


# Proves a due item holds the kind, versions, flags and label it is made with, `from_` and `to` in their own places. Catches the two
# versions swapped.
def test_a_due_item_has_the_fields_given() raises:
    var item = new_due(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_LINUX), "1.0", "1.1", True, "openssl", True)
    assert_equal(item.kind.value, MaintenanceKind.MAINTENANCE_KIND_LINUX)
    assert_equal(item.from_, "1.0")
    assert_equal(item.to, "1.1")
    assert_true(item.needs_reboot)
    assert_equal(item.label, "openssl")
    assert_true(item.security)
    var plain = new_due(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_REBOOT), "", "", False, "kernel", False)
    assert_false(plain.needs_reboot)
    assert_false(plain.security)
    assert_equal(plain.kind.value, MaintenanceKind.MAINTENANCE_KIND_REBOOT)


# Proves an Xcode is empty and not selected by default and holds the fields given. Catches a default `selected`.
def test_an_xcode_is_made_empty_or_with_the_fields_given() raises:
    var empty = new_xcode()
    assert_equal(empty.version, "")
    assert_equal(empty.build, "")
    assert_equal(empty.path, "")
    assert_false(empty.selected)
    assert_false(empty.foreign)
    assert_equal(encode_json(empty), "{}")
    var xcode = new_xcode("27.2", "27C1", "/Applications/Xcode.app", True, False)
    assert_equal(xcode.version, "27.2")
    assert_equal(xcode.build, "27C1")
    assert_equal(xcode.path, "/Applications/Xcode.app")
    assert_true(xcode.selected)
    assert_false(xcode.foreign)
    var foreign = new_xcode(foreign=True)
    assert_true(foreign.foreign)
    assert_false(foreign.selected)


# Proves the Mac facts start unspecified, false and empty, and encode to nothing. Catches a default that is `off` rather than
# unspecified.
def test_the_mac_facts_start_unspecified_and_empty() raises:
    var mac = new_mac()
    assert_equal(mac.filevault.value, FileVaultState.FILE_VAULT_STATE_UNSPECIFIED)
    assert_false(mac.authrestart_supported)
    assert_false(Bool(mac.data_free_bytes))
    assert_false(Bool(mac.update_account))
    assert_false(Bool(mac.command_line_tools))
    assert_equal(len(mac.mdm_conflicts), 0)
    assert_equal(encode_json(mac), "{}")


# Proves a report starts with no part (host, Mac, run, probe, refusal), empty lists and zeros, and encodes to nothing. Catches a report
# that starts with an empty host, which the heartbeat would send as present.
def test_a_report_starts_with_no_part_and_no_entry() raises:
    var report = new_report()
    assert_false(Bool(report.host))
    assert_false(Bool(report.mac))
    assert_false(Bool(report.run))
    assert_false(Bool(report.probe))
    assert_false(Bool(report.refused))
    assert_equal(len(report.xcodes), 0)
    assert_equal(len(report.due), 0)
    assert_equal(len(report.on_demand), 0)
    assert_equal(report.due_left_out, 0)
    assert_equal(report.looked_unix, 0)
    assert_equal(report.unparsed_lines, 0)
    assert_equal(report.look_failed, "")
    assert_equal(encode_json(report), "{}")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
