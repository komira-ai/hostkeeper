# =============================================================================
# facts_join.mojo -- how the sections of a look join into the report.
# =============================================================================
#
# Ports `join`, `fill_host`, `fill_mac` and `order_due` of crates/hostkeeper-daemon/src/maintenance_facts.rs (lines 255-362): how
# the sections of a look join into the report. The host texts, the Xcodes and the Mac's facts (field by field) are as the
# collectors give them; the first section wins for a host text, a boot time, a FileVault state, a free size, an update account and
# Command Line Tools; what is due is ordered reboots first (a reboot named twice kept once), then security updates, then the rest,
# each group in the order found, at most `MAX_DUE`, the count of the rest in `due_left_out`; every text is kept to its bound. Kept
# although no Mojo collector fills the Mac's facts (the join is platform-neutral and the record format is shared with the Rust,
# B8): step H29's Mac collectors plug into it.
#
# Deviations from the Rust:
#   * `Ordering`/`sort_by_key` is a stable three-way partition (the Rust sort is stable, so the order within a group is the order
#     found, as here).
#   * `Vec::truncate` and the `u32::try_from(..).unwrap_or(u32::MAX)` of the count left out is a `UInt32` with the same saturation.
#   * A text is clipped with `clip` (= `cut_text`).
# =============================================================================

from hostkeeper_proto.agent_maintenance import DueItem, FileVaultState, MacUpdateFacts, MaintenanceHost, MaintenanceKind, MaintenanceReport

from hostkeeper_daemon_maintenance.collect import Section, clip
from hostkeeper_daemon_maintenance.collect_proto import new_host, new_mac, new_report
from hostkeeper_daemon_maintenance.report_bounds import (
    MAX_DUE,
    MAX_DUE_LABEL,
    MAX_DUE_VERSION,
    MAX_KERNEL_TEXT,
    MAX_OS_TEXT,
)
from hostkeeper_daemon_maintenance.texts import contains_name, sat_add_u32


def join(var sections: List[Section], looked_unix: UInt64) -> MaintenanceReport:
    """The report the `sections` make, in order, of a look that started at `looked_unix`: the host is always there (clipped), the
    Mac's facts only when a section gave them."""
    var host = new_host()
    var report = new_report()
    report.looked_unix = looked_unix
    var due = List[DueItem]()
    var mac = Optional[MacUpdateFacts]()
    for i in range(len(sections)):
        fill_host(host, sections[i].host)
        for x in range(len(sections[i].xcodes)):
            report.xcodes.append(sections[i].xcodes[x].copy())
        if sections[i].mac:
            var current: MacUpdateFacts
            if mac:
                current = mac.take()
            else:
                current = new_mac()
            fill_mac(current, sections[i].mac.value().copy())
            mac = Optional(current^)
        for d in range(len(sections[i].due)):
            due.append(sections[i].due[d].copy())
        report.unparsed_lines = sat_add_u32(report.unparsed_lines, sections[i].unparsed)
    host.os_name = clip(host.os_name, MAX_OS_TEXT)
    host.os_version = clip(host.os_version, MAX_OS_TEXT)
    host.os_build = clip(host.os_build, MAX_OS_TEXT)
    host.hardware_serial = clip(host.hardware_serial, MAX_OS_TEXT)
    host.running_kernel = clip(host.running_kernel, MAX_KERNEL_TEXT)
    host.newest_kernel = clip(host.newest_kernel, MAX_KERNEL_TEXT)
    host.boot_id = clip(host.boot_id, MAX_KERNEL_TEXT)
    report.host = Optional(host^)
    report.mac = mac^
    var ordered = order_due(due^)
    report.due = ordered[0].copy()
    report.due_left_out = ordered[1]
    return report^


def _fill_text(mut held: String, found: String):
    if held.byte_length() == 0:
        held = found.copy()


def fill_host(mut into: MaintenanceHost, from_: MaintenanceHost):
    """Takes from `from_` each host text `into` holds none of, and its boot time when `into` has none."""
    _fill_text(into.os_name, from_.os_name)
    _fill_text(into.os_version, from_.os_version)
    _fill_text(into.os_build, from_.os_build)
    _fill_text(into.hardware_serial, from_.hardware_serial)
    _fill_text(into.running_kernel, from_.running_kernel)
    _fill_text(into.newest_kernel, from_.newest_kernel)
    _fill_text(into.boot_id, from_.boot_id)
    if into.boot_unix == 0:
        into.boot_unix = from_.boot_unix


def fill_mac(mut into: MacUpdateFacts, var from_: MacUpdateFacts):
    """Takes from `from_` each Mac fact `into` holds none of: a FileVault state other than unspecified, `authrestart_supported`
    true, a free size, an update account and Command Line Tools; and adds each of its device-management conflicts `into` does not
    hold yet."""
    if into.filevault.value == FileVaultState.FILE_VAULT_STATE_UNSPECIFIED:
        into.filevault = from_.filevault
    into.authrestart_supported = into.authrestart_supported or from_.authrestart_supported
    if not into.data_free_bytes:
        into.data_free_bytes = from_.data_free_bytes.copy()
    if not into.update_account:
        into.update_account = from_.update_account.copy()
    if not into.command_line_tools:
        into.command_line_tools = from_.command_line_tools.copy()
    for i in range(len(from_.mdm_conflicts)):
        if not contains_name(into.mdm_conflicts, from_.mdm_conflicts[i]):
            into.mdm_conflicts.append(from_.mdm_conflicts[i].copy())


def _clip_item(mut item: DueItem):
    item.from_ = clip(item.from_, MAX_DUE_VERSION)
    item.to = clip(item.to, MAX_DUE_VERSION)
    item.label = clip(item.label, MAX_DUE_LABEL)


def order_due(var due: List[DueItem]) -> Tuple[List[DueItem], UInt32]:
    """What is due, as the report keeps it: a reboot named twice kept once, the reboots first, then the security updates, then the
    rest, each group in the order found; the first `MAX_DUE`, each text kept to its bound, and how many were left out."""
    var reboots = List[DueItem]()
    var security = List[DueItem]()
    var rest = List[DueItem]()
    var seen = List[String]()
    for i in range(len(due)):
        if due[i].kind.value == MaintenanceKind.MAINTENANCE_KIND_REBOOT:
            if contains_name(seen, due[i].label):
                continue
            seen.append(due[i].label.copy())
            reboots.append(due[i].copy())
        elif due[i].security:
            security.append(due[i].copy())
        else:
            rest.append(due[i].copy())
    var all = List[DueItem]()
    for i in range(len(reboots)):
        all.append(reboots[i].copy())
    for i in range(len(security)):
        all.append(security[i].copy())
    for i in range(len(rest)):
        all.append(rest[i].copy())
    var left_out = UInt32(0)
    if len(all) > MAX_DUE:
        var extra = len(all) - MAX_DUE
        left_out = UInt32.max if UInt64(extra) > UInt64(UInt32.max) else UInt32(extra)
    var kept = List[DueItem]()
    for i in range(min(len(all), MAX_DUE)):
        _clip_item(all[i])
        kept.append(all[i].copy())
    return (kept^, left_out)
