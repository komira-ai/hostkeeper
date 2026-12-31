# =============================================================================
# report_bounds.mojo -- the 21 bounds of a maintenance report and `check_report`, which refuses a report that breaks one.
# =============================================================================
#
# Ports crates/hostkeeper-proto/src/maintenance.rs (lines 1 to 215): the bounds of a maintenance report as the schema gives them
# field by field, and `check_report`. A message is checked field by field: first each list's count, in the order of the fields, then
# each text in the order host, Xcodes, Mac texts, due, run, look_failed, probe, refused (the Rust order). The tests port
# crates/hostkeeper-proto/tests/additions_maintenance_bounds.rs.
#
# Deviations from the Rust:
#   * The proto package is generated only, so the bounds live here (the design row of steps H1 and H22 named `hostkeeper_proto`).
#     This module is the single home of every bound: the daemon's `MAX_RUN_ID` and `MAX_APPLIED` are imported from here.
#   * `MAX_REPORT_BYTES` is kept as a constant though `check_report` does not read it, as in the Rust.
#   * `MaintenanceReportError` is a struct with a `kind` (`TOO_MANY`, `TOO_LONG`), not an enum, and its field is a `String`.
# =============================================================================

from hostkeeper_proto.agent_maintenance import MaintenanceReport

comptime MAX_REPORT_BYTES: Int = 7168
"""The most bytes a report keeping every bound encodes to."""

comptime MAX_XCODES: Int = 6
"""The most Xcodes of `xcodes`."""
comptime MAX_DUE: Int = 12
"""The most items of `due`."""
comptime MAX_MDM_CONFLICTS: Int = 16
"""The most keys of `mac.mdm_conflicts`."""
comptime MAX_APPLIED: Int = 4
"""The most kinds of `run.applied`."""
comptime MAX_ON_DEMAND: Int = 4
"""The most kinds of `on_demand`."""
comptime MAX_PROBE_STEPS: Int = 8
"""The most steps of `probe.steps`."""
comptime MAX_PROBE_NAME: Int = 32
"""The most bytes of a probe step's `name`."""
comptime MAX_PROBE_OUTPUT: Int = 128
"""The most bytes of a probe step's `output`."""

comptime MAX_OS_TEXT: Int = 32
"""The most bytes of each of `host.os_name`, `host.os_version`, `host.os_build` and `host.hardware_serial`."""
comptime MAX_KERNEL_TEXT: Int = 64
"""The most bytes of each of `host.running_kernel`, `host.newest_kernel` and `host.boot_id`."""
comptime MAX_XCODE_VERSION: Int = 16
"""The most bytes of an Xcode's `version` and of its `build`."""
comptime MAX_XCODE_PATH: Int = 128
"""The most bytes of an Xcode's `path`."""
comptime MAX_MAC_TEXT: Int = 64
"""The most bytes of `mac.command_line_tools.version` and of each key of `mac.mdm_conflicts`."""
comptime MAX_DUE_VERSION: Int = 32
"""The most bytes of a due item's `from` and of its `to`."""
comptime MAX_DUE_LABEL: Int = 64
"""The most bytes of a due item's `label`."""
comptime MAX_RUN_ID: Int = 64
"""The most bytes of `run.run_id` and of `run.order_id`."""
comptime MAX_HALTED_REASON: Int = 256
"""The most bytes of `run.halted_reason`."""
comptime MAX_LOOK_FAILED: Int = 256
"""The most bytes of `look_failed`."""
comptime MAX_REFUSAL: Int = 64
"""The most bytes of `refused.refusal`, the daemon's refusal token."""
comptime MAX_REFUSAL_DETAIL: Int = 256
"""The most bytes of `refused.detail`."""


struct MaintenanceReportError(Copyable, Equatable, Movable, Writable):
    """The bound of a maintenance report a report breaks. A field is named by its path in the report, a list's entries all by the
    list's name (`due.label`)."""

    comptime TOO_MANY: Int = 0
    """A list holds more entries than its bound."""
    comptime TOO_LONG: Int = 1
    """A text is longer than its bound."""

    var kind: Int
    var field: String
    """The path of the field, e.g. `due.label`."""
    var size: Int
    """The count (`TOO_MANY`) or the byte length (`TOO_LONG`)."""
    var max: Int
    """The bound."""

    def __init__(out self, kind: Int, field: String, size: Int, max: Int):
        self.kind = kind
        self.field = field.copy()
        self.size = size
        self.max = max

    @staticmethod
    def too_many(field: String, count: Int, max: Int) -> Self:
        """A list that holds `count` entries, more than `max`."""
        return Self(Self.TOO_MANY, field, count, max)

    @staticmethod
    def too_long(field: String, len: Int, max: Int) -> Self:
        """A text of `len` bytes, more than `max`."""
        return Self(Self.TOO_LONG, field, len, max)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.field == other.field and self.size == other.size and self.max == other.max

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.TOO_MANY:
            writer.write(self.field, " holds ", self.size, " entries, more than ", self.max)
        else:
            writer.write(self.field, " is ", self.size, " bytes, more than ", self.max)


struct _Text(Copyable, Movable):
    """One text to check: its field, its value and its bound."""

    var field: String
    var text: String
    var max: Int

    def __init__(out self, field: String, text: String, max: Int):
        self.field = field.copy()
        self.text = text.copy()
        self.max = max


def _check_count(field: String, count: Int, max: Int) raises MaintenanceReportError:
    if count > max:
        raise MaintenanceReportError.too_many(field, count, max)


def _texts(report: MaintenanceReport) -> List[_Text]:
    """Every text of `report` with its bound, in the order the Rust checks them."""
    var out = List[_Text]()
    if report.host:
        ref h = report.host.value()
        out.append(_Text("host.os_name", h.os_name, MAX_OS_TEXT))
        out.append(_Text("host.os_version", h.os_version, MAX_OS_TEXT))
        out.append(_Text("host.os_build", h.os_build, MAX_OS_TEXT))
        out.append(_Text("host.hardware_serial", h.hardware_serial, MAX_OS_TEXT))
        out.append(_Text("host.running_kernel", h.running_kernel, MAX_KERNEL_TEXT))
        out.append(_Text("host.newest_kernel", h.newest_kernel, MAX_KERNEL_TEXT))
        out.append(_Text("host.boot_id", h.boot_id, MAX_KERNEL_TEXT))
    for i in range(len(report.xcodes)):
        out.append(_Text("xcodes.version", report.xcodes[i].version, MAX_XCODE_VERSION))
        out.append(_Text("xcodes.build", report.xcodes[i].build, MAX_XCODE_VERSION))
        out.append(_Text("xcodes.path", report.xcodes[i].path, MAX_XCODE_PATH))
    if report.mac:
        ref m = report.mac.value()
        if m.command_line_tools:
            out.append(_Text("mac.command_line_tools.version", m.command_line_tools.value().version, MAX_MAC_TEXT))
        for i in range(len(m.mdm_conflicts)):
            out.append(_Text("mac.mdm_conflicts", m.mdm_conflicts[i], MAX_MAC_TEXT))
    for i in range(len(report.due)):
        out.append(_Text("due.from", report.due[i].from_, MAX_DUE_VERSION))
        out.append(_Text("due.to", report.due[i].to, MAX_DUE_VERSION))
        out.append(_Text("due.label", report.due[i].label, MAX_DUE_LABEL))
    if report.run:
        ref r = report.run.value()
        out.append(_Text("run.run_id", r.run_id, MAX_RUN_ID))
        out.append(_Text("run.order_id", r.order_id, MAX_RUN_ID))
        out.append(_Text("run.halted_reason", r.halted_reason, MAX_HALTED_REASON))
    out.append(_Text("look_failed", report.look_failed, MAX_LOOK_FAILED))
    if report.probe:
        ref p = report.probe.value()
        out.append(_Text("probe.run_id", p.run_id, MAX_RUN_ID))
        for i in range(len(p.steps)):
            out.append(_Text("probe.step_name", p.steps[i].name, MAX_PROBE_NAME))
            out.append(_Text("probe.step_output", p.steps[i].output, MAX_PROBE_OUTPUT))
    if report.refused:
        ref r = report.refused.value()
        out.append(_Text("refused.run_id", r.run_id, MAX_RUN_ID))
        out.append(_Text("refused.order_id", r.order_id, MAX_RUN_ID))
        out.append(_Text("refused.refusal", r.refusal, MAX_REFUSAL))
        out.append(_Text("refused.detail", r.detail, MAX_REFUSAL_DETAIL))
    return out^


def check_report(report: MaintenanceReport) raises MaintenanceReportError:
    """Whether `report` keeps every bound: first each list's count, in the order of the fields, then each text, in the same order;
    the first bound it breaks is raised."""
    var mdm = 0
    if report.mac:
        mdm = len(report.mac.value().mdm_conflicts)
    var applied = 0
    if report.run:
        applied = len(report.run.value().applied)
    var steps = 0
    if report.probe:
        steps = len(report.probe.value().steps)
    _check_count("xcodes", len(report.xcodes), MAX_XCODES)
    _check_count("mac.mdm_conflicts", mdm, MAX_MDM_CONFLICTS)
    _check_count("due", len(report.due), MAX_DUE)
    _check_count("run.applied", applied, MAX_APPLIED)
    _check_count("probe.steps", steps, MAX_PROBE_STEPS)
    _check_count("on_demand", len(report.on_demand), MAX_ON_DEMAND)
    var texts = _texts(report)
    for i in range(len(texts)):
        if texts[i].text.byte_length() > texts[i].max:
            raise MaintenanceReportError.too_long(texts[i].field, texts[i].text.byte_length(), texts[i].max)
