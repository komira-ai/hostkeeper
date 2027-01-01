# =============================================================================
# test_decide_maintenance_order.mojo -- the `maintain` a host is sent: its kinds, scope and deadline, and what it carries of Xcode
# (decide_maintenance.mojo `ordered`, maintenance_xcode.mojo `plan` and `check_order`).
# =============================================================================
#
# Ports, at the decision (the verdict for a host, over the fleet, the runs and the kept reports), the tests of
# crates/hostkeeper-coordinator/src/maintenance_xcode_tests.rs that assert what an order carries:
#   the_order_carries_the_kept_entries_the_removals_and_the_default, a_run_of_macos_and_xcode_orders_macos_first_and_carries_both,
#   a_group_that_stops_keeping_xcode_orders_none, a_turn_with_xcode_waits_while_the_store_cannot_be_read,
#   a_started_turn_is_not_sent_its_order_again_while_the_store_cannot_be_read,
#   a_put_back_of_a_halted_mac_is_sent_while_the_store_cannot_be_read, a_turn_with_xcode_on_a_linux_host_orders_no_xcode,
# and of maintenance_xcode_check_tests.rs: the_order_of_a_probe_turn_carries_the_one_archive_named,
# a_probe_turn_of_a_run_without_an_archive_is_ordered_none, an_archive_that_left_the_store_gives_a_plain_probe_order,
# a_probe_turn_with_an_archive_is_not_sent_while_the_store_cannot_be_read, a_put_back_of_a_halted_probe_is_sent_while_the_store_cannot_be_read,
# a_group_that_stops_keeping_xcode_is_ordered_a_plain_probe, a_probe_order_not_yet_reported_is_sent_again_with_its_archive.
# Not ported here (they need the service, the store's directory or the wire form of the order; test_maintenance_xcode_calls.mojo,
# test_service_maintain.mojo and test_service_maintain_xcode.mojo port them):
# the wire halves of the order asserts (`Order::to_proto`), the moves of the store's directory away and back (the tests give the
# decision the store as read: the archives, or none), the schedule and the audit.
# New: the_order_of_a_turn_carries_its_kinds_in_the_order_they_are_applied_and_its_group_s_settings.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import (
    InstalledXcode,
    LinuxScope as AgentScope,
    MacosPath,
    MaintainAction,
    MaintenanceKind,
    MaintenanceStep,
    XcodeEntry,
)

from hostkeeper_wire import Platform

from hostkeeper_coordinator_store.maintenance_runs import Act, Kind, Step
from hostkeeper_coordinator_store.policy_maintenance import LinuxScope, XcodeDefault

from hostkeeper_coordinator_xcode.testing_store import archive
from hostkeeper_coordinator_xcode.xcode_store import Archive

from hostkeeper_coordinator_maintenance.decide_maintenance import Hold, Ordered, Verdict
from hostkeeper_coordinator_maintenance.maintenance_xcode import entry_of
from hostkeeper_coordinator_maintenance.testing_decide import (
    Basis,
    RUN,
    ORDER,
    UNIX,
    ids,
    linux_report,
    mac_report,
    scheduled,
    table,
    with_run,
)


def _installed(version: String, build: String, selected: Bool, foreign: Bool) -> InstalledXcode:
    """An Xcode a Mac reports installed: in its own directory, or, when `foreign`, in `Xcode.app`."""
    var path = "/Applications/Xcode-" + version + ".app"
    if foreign:
        path = "/Applications/Xcode.app"
    return InstalledXcode(version, build, path, selected, foreign)


def _kinds(*kinds: Kind) -> List[Kind]:
    var out = List[Kind]()
    for i in range(len(kinds)):
        out.append(kinds[i])
    return out^


def _entries(entries: List[XcodeEntry]) -> String:
    """The entries as `<version> <build> <size> <sha256>` lines."""
    var out = String()
    for i in range(len(entries)):
        out += entries[i].version + " " + entries[i].build + " " + String(entries[i].size) + " " + entries[i].sha256 + ";"
    return out^


def _entry_text(archive: Archive) -> String:
    var list = List[XcodeEntry]()
    list.append(entry_of(archive))
    return _entries(list)


def _mac(keep: UInt32, archives: List[Archive], xcodes: List[InstalledXcode], kinds: List[Kind]) raises -> Basis:
    """A Mac `m1` of the group `web` that keeps `keep` Xcode releases, the store holding `archives`, whose turn holds `kinds`."""
    var b = Basis()
    b.policy = table(1, 0)
    b.policy.xcode_keep = keep
    b.archives = Optional[List[Archive]](archives.copy())
    scheduled(b, ids("m1"), "web", kinds)
    b.hear("m1", mac_report(xcodes), platform=Platform.DARWIN_ARM64)
    return b^


def _order(b: Basis) raises -> Ordered:
    var verdict = b.verdict("m1")
    assert_equal(verdict.kind, Verdict.START)
    return verdict.ordered.value().copy()


def _store() raises -> List[Archive]:
    var out = List[Archive]()
    out.append(archive("26.4", "26E50", "a"))
    out.append(archive("27.1", "27A10", "b"))
    out.append(archive("27.2", "27B52", "c"))
    return out^


# Proves: with the store holding 26.4, 27.1 and 27.2 and the group keeping two, the `maintain` of a Mac that has 26.3 and 27.1
# (selected) each in its own directory, and a foreign 26.0 carries exactly the entries of 27.2 and 27.1, newest first, each with the
# store's version, build, size and SHA-256; removes 26.3 alone (never the foreign 26.0, nor the kept 27.1); and names 27.2 the
# default. Catches: an order that names every archive of the store, or none; a removal list that holds a foreign directory, which a
# person or device management put there; or a default left empty.
def test_the_order_carries_the_kept_entries_the_removals_and_the_default() raises:
    var archives = _store()
    var xcodes = List[InstalledXcode]()
    xcodes.append(_installed("26.3", "26D30", False, False))
    xcodes.append(_installed("27.1", "27A10", True, False))
    xcodes.append(_installed("26.0", "26A00", False, True))
    var b = _mac(2, archives, xcodes, _kinds(Kind.XCODE))
    var maintain = _order(b).maintain.copy()
    assert_equal(len(maintain.kinds), 1)
    assert_equal(maintain.kinds[0].value, MaintenanceKind.MAINTENANCE_KIND_XCODE)
    assert_equal(_entries(maintain.xcodes), _entry_text(archives[2]) + _entry_text(archives[1]))
    assert_equal(len(maintain.xcode_remove), 1)
    assert_equal(maintain.xcode_remove[0], "26.3")
    assert_equal(maintain.xcode_default, "27.2")


# Proves: a turn stored with `xcode` before `macos` is ordered `macos` first, and carries the Xcode entry and the default of the
# newest release. Catches: an order whose kinds follow the run's stored order, so the daemon would install an Xcode before the macOS
# it needs, or a run that drops `xcode` from a Mac that also has macOS due.
def test_a_run_of_macos_and_xcode_orders_macos_first_and_carries_both() raises:
    var archives = List[Archive]()
    archives.append(archive("27.2", "27B52", "c"))
    var b = _mac(1, archives, List[InstalledXcode](), _kinds(Kind.XCODE, Kind.MACOS))
    b.hear("m1", mac_report(List[InstalledXcode]()), platform=Platform.DARWIN_ARM64)
    var maintain = _order(b).maintain.copy()
    assert_equal(len(maintain.kinds), 2)
    assert_equal(maintain.kinds[0].value, MaintenanceKind.MAINTENANCE_KIND_MACOS)
    assert_equal(maintain.kinds[1].value, MaintenanceKind.MAINTENANCE_KIND_XCODE)
    assert_equal(_entries(maintain.xcodes), _entry_text(archives[0]))
    assert_equal(len(maintain.xcode_remove), 0)
    assert_equal(maintain.xcode_default, "27.2")


# Proves: a Mac's turn of `xcode` scheduled while its group kept one Xcode is ordered with no Xcode entry, removal or default once
# the group's `xcode_keep` is 0 (the store is not read for such a group: the caller gives the decision none to hold). Catches: an
# order that reads what the run stored rather than the group as it is now, which would change the Xcodes of a group that has since
# chosen to leave them alone.
def test_a_group_that_stops_keeping_xcode_orders_none() raises:
    var b = _mac(0, List[Archive](), List[InstalledXcode](), _kinds(Kind.XCODE))
    var maintain = _order(b).maintain.copy()
    assert_equal(len(maintain.xcodes), 0)
    assert_equal(len(maintain.xcode_remove), 0)
    assert_equal(maintain.xcode_default, "")


# Proves: while the Xcode store cannot be read, a Mac's waiting turn with `xcode` is not started (it waits for the store), a started
# turn that has not reported is sent nothing again, and an operator's Put back queued on its halted turn is sent with the try it was
# queued under and no Xcode; once the store can be read the turn starts with the store's entry. Catches: an order sent with no entry
# because the store could not be listed, which would start a turn that installs nothing and drains the Mac for it, or a store fault
# that keeps a drained, halted Mac out of service.
def test_a_turn_with_xcode_waits_while_the_store_cannot_be_read() raises:
    var archives = List[Archive]()
    archives.append(archive("27.2", "27B52", "c"))
    var b = _mac(1, archives, List[InstalledXcode](), _kinds(Kind.XCODE))
    b.archives = Optional[List[Archive]]()
    var waits = b.verdict("m1")
    assert_equal(waits.kind, Verdict.WAITS)
    assert_equal(waits.hold, Hold.XCODE_STORE)

    b.archives = Optional[List[Archive]](archives.copy())
    assert_equal(_entries(_order(b).maintain.xcodes), _entry_text(archives[0]))
    assert_equal(b.heard("m1").kind, Verdict.START)
    assert_equal(b.state.maintenance_runs[0].hosts[0].step, Step.STAGING)

    b.archives = Optional[List[Archive]]()
    var started = b.verdict("m1")
    assert_equal(started.kind, Verdict.IN_TURN)
    assert_false(Bool(started.resend), "a started turn is not sent its order again")
    b.archives = Optional[List[Archive]](archives.copy())
    assert_equal(_entries(b.verdict("m1").resend.value().maintain.xcodes), _entry_text(archives[0]))

    b.state.maintenance_runs[0].hosts[0].step = Step.HALTED
    b.state.maintenance_runs[0].hosts[0].queued = Optional[Act](Act.PUT_BACK)
    b.state.maintenance_runs[0].hosts[0].order_try = 2
    b.archives = Optional[List[Archive]]()
    var put_back = b.verdict("m1").resend.value().copy()
    assert_equal(put_back.maintain.action.value, MaintainAction.MAINTAIN_ACTION_PUT_BACK)
    assert_equal(put_back.order_try, 2)
    assert_equal(len(put_back.maintain.xcodes), 0)
    assert_equal(put_back.maintain.xcode_default, "")


# Proves: a turn that holds `xcode` on a host that is not a Mac (here a Linux host of a group that keeps Xcode, the store holding a
# release) is ordered with no Xcode, its kinds in the order they are applied. Catches: an order that would send Xcode entries to a
# Linux host, which never reports any.
def test_a_turn_with_xcode_on_a_linux_host_orders_no_xcode() raises:
    var b = Basis()
    b.policy = table(1, 0)
    b.policy.xcode_keep = 1
    b.archives = Optional[List[Archive]](_store())
    scheduled(b, ids("l1"), "web", _kinds(Kind.LINUX, Kind.XCODE))
    var verdict = b.verdict("l1")
    assert_equal(verdict.kind, Verdict.START)
    var maintain = verdict.ordered.value().maintain.copy()
    assert_equal(len(maintain.kinds), 2)
    assert_equal(maintain.kinds[0].value, MaintenanceKind.MAINTENANCE_KIND_XCODE)
    assert_equal(maintain.kinds[1].value, MaintenanceKind.MAINTENANCE_KIND_LINUX)
    assert_equal(len(maintain.xcodes), 0)


def _probe(archives: List[Archive], sha256: String) raises -> Basis:
    """A Mac `m1` whose daemon lists `probe` on demand, in a run of `probe` alone that names the archive `sha256`."""
    var b = Basis()
    b.policy = table(1, 0)
    b.policy.xcode_keep = 1
    b.archives = Optional[List[Archive]](archives.copy())
    scheduled(b, ids("m1"), "web", _kinds(Kind.PROBE))
    b.state.maintenance_runs[0].xcode_sha256 = sha256.copy()
    var report = mac_report(List[InstalledXcode]())
    report.on_demand.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_PROBE))
    b.hear("m1", report^, platform=Platform.DARWIN_ARM64)
    return b^


# Proves: the order of the probe turn of a run that names an archive carries that archive's entry alone (the store's version, build,
# size and SHA-256), with no version to remove and no default, and the kind `probe` alone; the archive is the one named though the
# store holds a newer one the group would keep, and the turn is sent again at the next heartbeat with the archive. Catches: an order
# that names the group's kept releases (so the daemon fetches the wrong archive), or asks a check to remove or select an Xcode, or
# a resend that drops the archive of a check.
def test_the_order_of_a_probe_turn_carries_the_one_archive_named() raises:
    var archives = _store()
    var b = _probe(archives, archives[1].sha256)
    var maintain = _order(b).maintain.copy()
    assert_equal(len(maintain.kinds), 1)
    assert_equal(maintain.kinds[0].value, MaintenanceKind.MAINTENANCE_KIND_PROBE)
    assert_equal(maintain.action.value, MaintainAction.MAINTAIN_ACTION_RUN)
    assert_equal(_entries(maintain.xcodes), _entry_text(archives[1]))
    assert_equal(len(maintain.xcode_remove), 0)
    assert_equal(maintain.xcode_default, "")
    assert_equal(b.heard("m1").ordered.value().order_id, String(ORDER))
    assert_equal(b.state.maintenance_runs[0].hosts[0].step, Step.STAGING)
    var again = b.verdict("m1")
    assert_equal(again.kind, Verdict.IN_TURN)
    assert_equal(_entries(again.resend.value().maintain.xcodes), _entry_text(archives[1]))


# Proves: the order of the probe turn of a run that names no archive carries no Xcode, though the group keeps Xcode and the store
# holds releases; and one that names an archive the store no longer holds, or a group that stopped keeping Xcode (the decision is
# given an empty store), is ordered a plain probe. Catches: a plain probe that is ordered to fetch an archive it was not asked to
# check, or an order naming an archive the daemon's fetch would answer `xcode_not_in_store` after draining the Mac.
def test_a_probe_turn_without_an_archive_or_with_one_gone_is_a_plain_probe() raises:
    var archives = _store()
    var plain = _probe(archives, "")
    assert_equal(len(_order(plain).maintain.xcodes), 0)
    var gone = _probe(archives, archives[2].sha256)
    gone.archives = Optional[List[Archive]](List[Archive]())
    var maintain = _order(gone).maintain.copy()
    assert_equal(len(maintain.xcodes), 0)
    assert_equal(maintain.kinds[0].value, MaintenanceKind.MAINTENANCE_KIND_PROBE)
    var other = _probe(archives, "deadbeef")
    assert_equal(len(_order(other).maintain.xcodes), 0)


# Proves: while the store cannot be read, a waiting probe turn of such a run is not started and a started turn that has not reported
# is sent nothing again; an operator's Put back queued on its halted turn is sent with the try it was queued under and no archive;
# once the store is back the turn is sent its order with the archive. Catches: an order sent with no archive because the store could
# not be listed, which would run a plain probe under the order id of a check, and report a pass for nothing.
def test_a_probe_turn_with_an_archive_is_not_sent_while_the_store_cannot_be_read() raises:
    var archives = _store()
    var b = _probe(archives, archives[2].sha256)
    b.archives = Optional[List[Archive]]()
    assert_equal(b.verdict("m1").hold, Hold.XCODE_STORE)
    b.archives = Optional[List[Archive]](archives.copy())
    assert_equal(b.heard("m1").kind, Verdict.START)
    b.archives = Optional[List[Archive]]()
    assert_false(Bool(b.verdict("m1").resend))
    b.archives = Optional[List[Archive]](archives.copy())
    assert_equal(_entries(b.verdict("m1").resend.value().maintain.xcodes), _entry_text(archives[2]))

    b.state.maintenance_runs[0].hosts[0].step = Step.HALTED
    b.state.maintenance_runs[0].hosts[0].queued = Optional[Act](Act.PUT_BACK)
    b.state.maintenance_runs[0].hosts[0].order_try = 2
    b.archives = Optional[List[Archive]]()
    var put_back = b.verdict("m1").resend.value().copy()
    assert_equal(put_back.maintain.action.value, MaintainAction.MAINTAIN_ACTION_PUT_BACK)
    assert_equal(put_back.order_try, 2)
    assert_equal(len(put_back.maintain.xcodes), 0)


# Proves: the order of a turn holds its kinds in the order they are applied, its group's Linux scope, `macos_major` and return time
# (a Mac's 3600 seconds and a Linux host's 1200 by default, the group's when it names one), the macOS path `install`; and its drain
# deadline is the run's (0: none) else the group's (0: none). Catches: a scope or a return time read from the wrong platform, or a
# drain deadline of 0 sent as a deadline of no seconds.
def test_the_order_of_a_turn_carries_its_kinds_in_the_order_they_are_applied_and_its_group_s_settings() raises:
    var b = Basis()
    b.policy = table(1, 0)
    scheduled(b, ids("l1"), "web", _kinds(Kind.REBOOT, Kind.LINUX))
    var maintain = _order_of(b, "l1").maintain.copy()
    assert_equal(maintain.kinds[0].value, MaintenanceKind.MAINTENANCE_KIND_LINUX)
    assert_equal(maintain.kinds[1].value, MaintenanceKind.MAINTENANCE_KIND_REBOOT)
    assert_equal(maintain.linux_scope.value, AgentScope.LINUX_SCOPE_SECURITY)
    assert_equal(maintain.macos_path.value, MacosPath.MACOS_PATH_INSTALL)
    assert_false(maintain.macos_major)
    assert_equal(maintain.return_secs, 1200)
    assert_false(Bool(maintain.drain_deadline_secs))

    b.policy.linux_scope = LinuxScope.ALL
    b.policy.macos_major = True
    b.policy.return_secs = 90
    b.policy.drain_deadline_secs = 900
    var named = _order_of(b, "l1").maintain.copy()
    assert_equal(named.linux_scope.value, AgentScope.LINUX_SCOPE_ALL)
    assert_true(named.macos_major)
    assert_equal(named.return_secs, 90)
    assert_equal(named.drain_deadline_secs.value(), 900)

    b.state.maintenance_runs[0].drain_deadline_secs = Optional[UInt64](0)
    assert_false(Bool(_order_of(b, "l1").maintain.drain_deadline_secs), "the run says none")
    b.state.maintenance_runs[0].drain_deadline_secs = Optional[UInt64](60)
    assert_equal(_order_of(b, "l1").maintain.drain_deadline_secs.value(), 60)
    b.state.maintenance_runs[0].hosts[0].step = Step.DEFERRED
    b.state.maintenance_runs[0].hosts[0].since_unix = 0
    assert_equal(_order_of(b, "l1").order_id, "maintain-run-1900000000-1-2")

    var mac = Basis()
    mac.policy = table(1, 0)
    scheduled(mac, ids("m1"), "web", _kinds(Kind.LINUX))
    mac.hear("m1", linux_report(), platform=Platform.DARWIN_ARM64)
    assert_equal(_order_of(mac, "m1").maintain.return_secs, 3600)


def _order_of(b: Basis, id: String) raises -> Ordered:
    var verdict = b.verdict(id)
    assert_equal(verdict.kind, Verdict.START)
    return verdict.ordered.value().copy()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
