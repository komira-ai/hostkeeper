# =============================================================================
# test_report_bounds.mojo -- the bounds of a maintenance report and `check_report`, which refuses a report that breaks one.
# =============================================================================
#
# The port of crates/hostkeeper-proto/tests/additions_maintenance_bounds.rs (its three tests), with the reports of
# tests/support/maintenance_reports.rs built here (`_at_every_bound`, `_linux_report`). The generated messages have no defaults
# and no `__eq__`, so every field is given and a report's size is that of `encode_proto`. The Rust table of 32 breaches is a list of
# closures there; here `_apply` breaks the bound of the case `i` and `_wants()` lists the refusal each case is to meet, in the same
# order.
#
# Deviations from the Rust: the error is a struct with a `kind`, not an enum, and its words come from `String(error)`.
#
# Tests:
#   * test_a_report_at_every_bound_is_accepted_within_its_budget -- the 21 constants are the numbers the schema gives; a report with
#     every list and text at its bound passes and encodes to at most 7168 bytes; so do a Linux host's report and the empty report;
#     32 two-byte characters are a label's 64 bytes and pass. Catches a constant changed from the schema's number, a report at
#     every bound refused or over its heartbeat budget, and a bound counted in characters.
#   * test_a_report_one_over_any_bound_is_refused_naming_it -- each of the 32 bounds broken by one entry or one byte gives the refusal
#     that names that list or text, its size and its bound; a two-byte character over a bound in bytes is refused; the refusal's
#     words are `<field> holds <n> entries, more than <max>` and `<field> is <n> bytes, more than <max>`. Catches a bound not
#     checked, checked one off, or checked on another field than its own.
#   * test_the_lists_are_checked_before_the_texts -- a report with too many due items and a host text too long is refused for the items.
#     Catches a list over its bound reported as one of its texts.
#   * test_the_texts_are_checked_in_the_order_the_rust_checks_them -- a report broken in two texts is refused for the one the Rust
#     checks first (host, Xcodes, Mac texts, due, run, look_failed, probe, refused). Catches a check in the order of the proto fields.
#   * test_a_text_of_a_part_that_is_absent_is_not_checked -- a report with no host, no run, no probe, no refusal and no Mac facts is
#     accepted whatever its other fields hold. Catches a check that reads a part that is not there as empty text of the wrong bound.
#   * test_the_error_says_its_kind_field_size_and_bound -- `too_many` and `too_long` hold their four values, differ from each other
#     and compare by value. Catches an error whose kind is lost in the makers.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import encode_proto

from hostkeeper_proto.agent_maintenance import (
    CommandLineToolsState,
    DueItem,
    FileVaultState,
    InstalledXcode,
    MacUpdateFacts,
    MaintainRefusal,
    MaintenanceHost,
    MaintenanceKind,
    MaintenanceProbe,
    MaintenanceProbeStep,
    MaintenanceReport,
    MaintenanceRunState,
    MaintenanceStep,
    UpdateAccountState,
)

from hostkeeper_daemon_maintenance.report_bounds import (
    MAX_APPLIED,
    MAX_DUE,
    MAX_DUE_LABEL,
    MAX_DUE_VERSION,
    MAX_HALTED_REASON,
    MAX_KERNEL_TEXT,
    MAX_LOOK_FAILED,
    MAX_MAC_TEXT,
    MAX_MDM_CONFLICTS,
    MAX_ON_DEMAND,
    MAX_OS_TEXT,
    MAX_PROBE_NAME,
    MAX_PROBE_OUTPUT,
    MAX_PROBE_STEPS,
    MAX_REFUSAL,
    MAX_REFUSAL_DETAIL,
    MAX_REPORT_BYTES,
    MAX_RUN_ID,
    MAX_XCODE_PATH,
    MAX_XCODE_VERSION,
    MAX_XCODES,
    MaintenanceReportError,
    check_report,
)


def _text(n: Int) -> String:
    """`n` bytes of text."""
    return String("a") * n


def _kind(value: Int) -> MaintenanceKind:
    return MaintenanceKind(value)


def _empty() -> MaintenanceReport:
    """The report `MaintenanceReport::default()` is: no part, no entry, zeros."""
    return MaintenanceReport(
        Optional[MaintenanceHost](),
        List[InstalledXcode](),
        Optional[MacUpdateFacts](),
        List[DueItem](),
        UInt32(0),
        UInt64(0),
        UInt32(0),
        Optional[MaintenanceRunState](),
        String(),
        Optional[MaintenanceProbe](),
        List[MaintenanceKind](),
        Optional[MaintainRefusal](),
    )


def _at_every_bound() -> MaintenanceReport:
    """A Mac's report with every list and every text at its bound, and every number at its largest."""
    var report = _empty()
    report.host = Optional[MaintenanceHost](
        MaintenanceHost(
            _text(MAX_OS_TEXT),
            _text(MAX_OS_TEXT),
            _text(MAX_OS_TEXT),
            _text(MAX_OS_TEXT),
            _text(MAX_KERNEL_TEXT),
            _text(MAX_KERNEL_TEXT),
            _text(MAX_KERNEL_TEXT),
            UInt64.MAX,
        )
    )
    for _ in range(MAX_XCODES):
        report.xcodes.append(
            InstalledXcode(_text(MAX_XCODE_VERSION), _text(MAX_XCODE_VERSION), _text(MAX_XCODE_PATH), True, True)
        )
    var conflicts = List[String]()
    for _ in range(MAX_MDM_CONFLICTS):
        conflicts.append(_text(MAX_MAC_TEXT))
    report.mac = Optional[MacUpdateFacts](
        MacUpdateFacts(
            FileVaultState(FileVaultState.FILE_VAULT_STATE_DECRYPTING),
            True,
            Optional[UInt64](UInt64.MAX),
            Optional[UpdateAccountState](UpdateAccountState(True, True, True, True)),
            Optional[CommandLineToolsState](CommandLineToolsState(True, True, _text(MAX_MAC_TEXT))),
            conflicts^,
        )
    )
    for _ in range(MAX_DUE):
        report.due.append(
            DueItem(
                _kind(MaintenanceKind.MAINTENANCE_KIND_REBOOT),
                _text(MAX_DUE_VERSION),
                _text(MAX_DUE_VERSION),
                True,
                _text(MAX_DUE_LABEL),
                True,
            )
        )
    report.due_left_out = UInt32.MAX
    report.looked_unix = UInt64.MAX
    report.unparsed_lines = UInt32.MAX
    var applied = List[MaintenanceKind]()
    for _ in range(MAX_APPLIED):
        applied.append(_kind(MaintenanceKind.MAINTENANCE_KIND_REBOOT))
    report.run = Optional[MaintenanceRunState](
        MaintenanceRunState(
            _text(MAX_RUN_ID),
            _text(MAX_RUN_ID),
            MaintenanceStep(MaintenanceStep.MAINTENANCE_STEP_HALTED),
            applied^,
            _text(MAX_HALTED_REASON),
        )
    )
    report.look_failed = _text(MAX_LOOK_FAILED)
    var steps = List[MaintenanceProbeStep]()
    for _ in range(MAX_PROBE_STEPS):
        steps.append(
            MaintenanceProbeStep(_text(MAX_PROBE_NAME), Optional[Int32](Int32.MIN), _text(MAX_PROBE_OUTPUT), True)
        )
    report.probe = Optional[MaintenanceProbe](MaintenanceProbe(_text(MAX_RUN_ID), UInt64.MAX, steps^))
    for _ in range(MAX_ON_DEMAND):
        report.on_demand.append(_kind(MaintenanceKind.MAINTENANCE_KIND_PROBE))
    report.refused = Optional[MaintainRefusal](
        MaintainRefusal(
            _text(MAX_RUN_ID), _text(MAX_RUN_ID), UInt64.MAX, _text(MAX_REFUSAL), _text(MAX_REFUSAL_DETAIL)
        )
    )
    return report^


def _linux_report() -> MaintenanceReport:
    """A Linux host's report as a daemon words it: one security update and a reboot due, no Mac facts and no run."""
    var report = _empty()
    report.host = Optional[MaintenanceHost](
        MaintenanceHost(
            "ubuntu",
            "24.04",
            "",
            "",
            "6.8.0-49-generic",
            "6.8.0-51-generic",
            "6f1c2d4e-0b7a-4c55-9a1e-3d2b8c7f6e5a",
            UInt64(1_800_000_000),
        )
    )
    report.due.append(
        DueItem(
            _kind(MaintenanceKind.MAINTENANCE_KIND_LINUX), "3.0.13-0ubuntu3.4", "3.0.13-0ubuntu3.5", False, "openssl", True
        )
    )
    report.due.append(
        DueItem(_kind(MaintenanceKind.MAINTENANCE_KIND_REBOOT), "6.8.0-49-generic", "", True, "kernel", False)
    )
    report.looked_unix = UInt64(1_800_003_600)
    return report^


def _refusal(report: MaintenanceReport) -> Optional[MaintenanceReportError]:
    """What `check_report` refuses `report` for, or nothing."""
    try:
        check_report(report)
    except e:
        return Optional[MaintenanceReportError](e.copy())
    return Optional[MaintenanceReportError]()


def _too_many(field: String, max: Int) -> MaintenanceReportError:
    """A list one entry over its bound."""
    return MaintenanceReportError.too_many(field, max + 1, max)


def _too_long(field: String, max: Int) -> MaintenanceReportError:
    """A text one byte over its bound."""
    return MaintenanceReportError.too_long(field, max + 1, max)


def _wants() -> List[MaintenanceReportError]:
    """The refusal of each of the 32 breaches, in the order of `_apply`."""
    var w = List[MaintenanceReportError]()
    w.append(_too_many("xcodes", MAX_XCODES))
    w.append(_too_many("mac.mdm_conflicts", MAX_MDM_CONFLICTS))
    w.append(_too_many("due", MAX_DUE))
    w.append(_too_many("run.applied", MAX_APPLIED))
    w.append(_too_long("host.os_name", MAX_OS_TEXT))
    w.append(_too_long("host.os_version", MAX_OS_TEXT))
    w.append(_too_long("host.os_build", MAX_OS_TEXT))
    w.append(_too_long("host.hardware_serial", MAX_OS_TEXT))
    w.append(_too_long("host.running_kernel", MAX_KERNEL_TEXT))
    w.append(_too_long("host.newest_kernel", MAX_KERNEL_TEXT))
    w.append(_too_long("host.boot_id", MAX_KERNEL_TEXT))
    w.append(_too_long("xcodes.version", MAX_XCODE_VERSION))
    w.append(_too_long("xcodes.build", MAX_XCODE_VERSION))
    w.append(_too_long("xcodes.path", MAX_XCODE_PATH))
    w.append(_too_long("mac.command_line_tools.version", MAX_MAC_TEXT))
    w.append(_too_long("mac.mdm_conflicts", MAX_MAC_TEXT))
    w.append(_too_long("due.from", MAX_DUE_VERSION))
    w.append(_too_long("due.to", MAX_DUE_VERSION))
    w.append(_too_long("due.label", MAX_DUE_LABEL))
    w.append(_too_long("run.run_id", MAX_RUN_ID))
    w.append(_too_long("run.order_id", MAX_RUN_ID))
    w.append(_too_long("run.halted_reason", MAX_HALTED_REASON))
    w.append(_too_long("look_failed", MAX_LOOK_FAILED))
    w.append(_too_many("probe.steps", MAX_PROBE_STEPS))
    w.append(_too_many("on_demand", MAX_ON_DEMAND))
    w.append(_too_long("probe.run_id", MAX_RUN_ID))
    w.append(_too_long("probe.step_name", MAX_PROBE_NAME))
    w.append(_too_long("probe.step_output", MAX_PROBE_OUTPUT))
    w.append(_too_long("refused.run_id", MAX_RUN_ID))
    w.append(_too_long("refused.order_id", MAX_RUN_ID))
    w.append(_too_long("refused.refusal", MAX_REFUSAL))
    w.append(_too_long("refused.detail", MAX_REFUSAL_DETAIL))
    return w^


def _apply(mut r: MaintenanceReport, i: Int):
    """Breaks the bound of case `i` of `_wants()` by one entry or one byte."""
    if i == 0:
        r.xcodes.append(r.xcodes[0].copy())
    elif i == 1:
        r.mac.value().mdm_conflicts.append(String())
    elif i == 2:
        r.due.append(r.due[0].copy())
    elif i == 3:
        r.run.value().applied.append(_kind(0))
    elif i == 4:
        r.host.value().os_name += "a"
    elif i == 5:
        r.host.value().os_version += "a"
    elif i == 6:
        r.host.value().os_build += "a"
    elif i == 7:
        r.host.value().hardware_serial += "a"
    elif i == 8:
        r.host.value().running_kernel += "a"
    elif i == 9:
        r.host.value().newest_kernel += "a"
    elif i == 10:
        r.host.value().boot_id += "a"
    elif i == 11:
        r.xcodes[MAX_XCODES - 1].version += "a"
    elif i == 12:
        r.xcodes[MAX_XCODES - 1].build += "a"
    elif i == 13:
        r.xcodes[MAX_XCODES - 1].path += "a"
    elif i == 14:
        r.mac.value().command_line_tools.value().version += "a"
    elif i == 15:
        r.mac.value().mdm_conflicts[MAX_MDM_CONFLICTS - 1] += "a"
    elif i == 16:
        r.due[MAX_DUE - 1].from_ += "a"
    elif i == 17:
        r.due[MAX_DUE - 1].to += "a"
    elif i == 18:
        r.due[MAX_DUE - 1].label += "a"
    elif i == 19:
        r.run.value().run_id += "a"
    elif i == 20:
        r.run.value().order_id += "a"
    elif i == 21:
        r.run.value().halted_reason += "a"
    elif i == 22:
        r.look_failed += "a"
    elif i == 23:
        r.probe.value().steps.append(MaintenanceProbeStep(String(), Optional[Int32](), String(), False))
    elif i == 24:
        r.on_demand.append(_kind(0))
    elif i == 25:
        r.probe.value().run_id += "a"
    elif i == 26:
        r.probe.value().steps[MAX_PROBE_STEPS - 1].name += "a"
    elif i == 27:
        r.probe.value().steps[MAX_PROBE_STEPS - 1].output += "a"
    elif i == 28:
        r.refused.value().run_id += "a"
    elif i == 29:
        r.refused.value().order_id += "a"
    elif i == 30:
        r.refused.value().refusal += "a"
    else:
        r.refused.value().detail += "a"


# Proves the 21 constants are the numbers the schema gives; a report with every list and text at its bound passes and encodes to at most
# 7168 bytes; so do a Linux host's report and the empty one; and 32 two-byte characters, a label's 64 bytes, pass. Catches a constant
# changed from the schema's number, a report at every bound refused or over its heartbeat budget, and a bound counted in characters.
def test_a_report_at_every_bound_is_accepted_within_its_budget() raises:
    var got = List[Int]()
    got.append(MAX_XCODES)
    got.append(MAX_DUE)
    got.append(MAX_MDM_CONFLICTS)
    got.append(MAX_APPLIED)
    got.append(MAX_OS_TEXT)
    got.append(MAX_KERNEL_TEXT)
    got.append(MAX_XCODE_VERSION)
    got.append(MAX_XCODE_PATH)
    got.append(MAX_MAC_TEXT)
    got.append(MAX_DUE_VERSION)
    got.append(MAX_DUE_LABEL)
    got.append(MAX_RUN_ID)
    got.append(MAX_HALTED_REASON)
    got.append(MAX_LOOK_FAILED)
    got.append(MAX_ON_DEMAND)
    got.append(MAX_PROBE_STEPS)
    got.append(MAX_PROBE_NAME)
    got.append(MAX_PROBE_OUTPUT)
    got.append(MAX_REFUSAL)
    got.append(MAX_REFUSAL_DETAIL)
    got.append(MAX_REPORT_BYTES)
    var want: List[Int] = [6, 12, 16, 4, 32, 64, 16, 128, 64, 32, 64, 64, 256, 256, 4, 8, 32, 128, 64, 256, 7168]
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])
    var full = _at_every_bound()
    var refused = _refusal(full)
    assert_false(Bool(refused))
    var encoded = len(encode_proto(full))
    assert_true(encoded <= MAX_REPORT_BYTES)
    assert_false(Bool(_refusal(_linux_report())))
    assert_false(Bool(_refusal(_empty())))
    var wide = _linux_report()
    wide.due[0].label = String("é") * (MAX_DUE_LABEL // 2)
    assert_equal(wide.due[0].label.byte_length(), MAX_DUE_LABEL)
    assert_false(Bool(_refusal(wide)))


# Proves each of the 32 bounds, broken by one entry or one byte in a report at every bound, is refused with the list or text it names,
# its size and its bound; a two-byte character that takes a text over its bound in bytes is refused; and the refusal's words are
# `<field> holds <n> entries, more than <max>` and `<field> is <n> bytes, more than <max>`. Catches a bound not checked, checked one
# off, or checked on another field than its own.
def test_a_report_one_over_any_bound_is_refused_naming_it() raises:
    var wants = _wants()
    assert_equal(len(wants), 32)
    for i in range(len(wants)):
        var report = _at_every_bound()
        _apply(report, i)
        var got = _refusal(report)
        assert_true(Bool(got))
        assert_equal(String(got.value()), String(wants[i]))
        assert_true(got.value() == wants[i])
    var wide = _linux_report()
    wide.due[1].label = _text(MAX_DUE_LABEL - 1) + "é"
    var got = _refusal(wide)
    assert_true(Bool(got))
    assert_true(got.value() == MaintenanceReportError.too_long("due.label", MAX_DUE_LABEL + 1, MAX_DUE_LABEL))
    assert_equal(String(_too_many("due", MAX_DUE)), "due holds 13 entries, more than 12")
    assert_equal(String(_too_long("run.halted_reason", MAX_HALTED_REASON)), "run.halted_reason is 257 bytes, more than 256")


# Proves a report with both too many due items and a host text too long is refused for the items: the counts are checked before the
# texts. Catches a list over its bound reported as one of its texts.
def test_the_lists_are_checked_before_the_texts() raises:
    var report = _at_every_bound()
    report.host.value().os_name += "a"
    report.due.append(DueItem(_kind(0), "", "", False, "", False))
    var got = _refusal(report)
    assert_true(Bool(got))
    assert_true(got.value() == _too_many("due", MAX_DUE))


# Proves the texts are checked in the order host, Xcodes, Mac texts, due items, run, look_failed, probe, refused: a report broken in
# two texts is refused for the earlier. Catches a check in the order of the proto fields, which names the later text.
def test_the_texts_are_checked_in_the_order_the_rust_checks_them() raises:
    var report = _at_every_bound()
    report.look_failed += "a"
    report.due[0].label += "a"
    assert_true(_refusal(report).value() == _too_long("due.label", MAX_DUE_LABEL))
    var second = _at_every_bound()
    second.refused.value().detail += "a"
    second.probe.value().run_id += "a"
    assert_true(_refusal(second).value() == _too_long("probe.run_id", MAX_RUN_ID))
    var third = _at_every_bound()
    third.xcodes[0].path += "a"
    third.host.value().boot_id += "a"
    assert_true(_refusal(third).value() == _too_long("host.boot_id", MAX_KERNEL_TEXT))


# Proves a report whose parts are absent is accepted whatever the numbers hold, and its lists of the absent parts count as empty.
# Catches a check that reads an absent part as a bound it breaks.
def test_a_text_of_a_part_that_is_absent_is_not_checked() raises:
    var report = _empty()
    report.due_left_out = UInt32.MAX
    report.looked_unix = UInt64.MAX
    report.unparsed_lines = UInt32.MAX
    report.look_failed = _text(MAX_LOOK_FAILED)
    assert_false(Bool(_refusal(report)))


# Proves `too_many` and `too_long` hold their kind, field, size and bound, differ from each other and compare by value. Catches an
# error whose kind is lost in the makers.
def test_the_error_says_its_kind_field_size_and_bound() raises:
    var many = MaintenanceReportError.too_many("due", 13, 12)
    var long = MaintenanceReportError.too_long("due", 13, 12)
    assert_equal(many.kind, MaintenanceReportError.TOO_MANY)
    assert_equal(long.kind, MaintenanceReportError.TOO_LONG)
    assert_equal(many.field, "due")
    assert_equal(many.size, 13)
    assert_equal(many.max, 12)
    assert_true(many != long)
    assert_true(many == MaintenanceReportError(MaintenanceReportError.TOO_MANY, "due", 13, 12))
    assert_true(many != MaintenanceReportError.too_many("due", 14, 12))
    assert_true(many != MaintenanceReportError.too_many("xcodes", 13, 12))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
