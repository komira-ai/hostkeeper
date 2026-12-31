# =============================================================================
# test_xcode_check.mojo -- the archive check of the `probe` kind: the archive fetched while the Mac serves, its steps run on the drained Mac.
# =============================================================================
#
# The port of the cases of crates/hostkeeper-daemon/src/maintenance_hook/xcode/{check_tests,check_steps_tests}.rs that carry the check's
# behaviour, over a scratch root, `FakeStore` and `FakePrograms`.
#
# Tests:
#   test_prepare_fetches_the_archive_into_the_check_directory -- one valid entry is fetched to `<check>/Xcode.xip`; no entry removes what
#       an earlier check left; two entries, an invalid one, a short volume, an unreadable volume and a failed fetch each defer with
#       their reason and leave no directory. Catches a check that leaves an archive in `/Applications`.
#   test_the_steps_of_a_good_archive_pass_and_leave_nothing -- the eight steps in order with their outputs and exit codes, and the
#       check directory removed. Catches a step left out or an archive left behind.
#   test_a_step_that_refuses_ends_the_steps_with_exit_one -- pkgutil not Apple's, xip failing, two apps, another build, no version list,
#       codesign failing: the verdict names the reason and the steps after it do not run. Catches a check that goes on after a refusal.
#   test_a_check_that_cannot_finish_says_so_with_no_exit_code -- no check directory, a missing archive, programs that do not start, are
#       killed or signalled, a volume short at the cutover, and an order of no archive. Catches an archive refused for the Mac's fault.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import MaintenanceProbeStep, XcodeEntry
from hostkeeper_steps._sys import join, lstat

from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.look_plist import HostPlists
from hostkeeper_daemon_maintenance.probe_kind import ArchiveSteps
from hostkeeper_daemon_maintenance.testing_look import mkdir, put, scratch
from hostkeeper_daemon_maintenance.testing_mac import FixedSpace
from hostkeeper_daemon_maintenance.testing_xcode import (
    FakePrograms,
    apple_report,
    bytes_text,
    chunks_of,
    entry_of,
    version_plist,
)
from hostkeeper_daemon_maintenance.tool_runner import ToolFailure
from hostkeeper_daemon_maintenance.words import words
from hostkeeper_daemon_maintenance.xcode_check import APPLE_SIGNED, CHECK_DIR, SW_VERS, UNAME, ArchiveCheck
from hostkeeper_daemon_maintenance.xcode_stage import CODESIGN, PKGUTIL, XIP, Stage
from hostkeeper_daemon_maintenance.xcode_store import FakeStore, GetError, StoreError

comptime GIB: UInt64 = 1024 * 1024 * 1024
comptime APP = "Xcode.app/Contents/version.plist"


def _exists(path: String) -> Bool:
    try:
        return Bool(lstat(path))
    except:
        return False


struct Rig(Movable):
    var dir: String
    var store: FakeStore
    var programs: FakePrograms

    def __init__(out self, name: String) raises:
        self.dir = scratch(name)
        mkdir(self.dir, "/Applications")
        self.store = FakeStore()
        self.programs = FakePrograms()

    def check(self, free: UInt64) -> ArchiveCheck[FakeStore, FakePrograms, FixedSpace, HostPlists]:
        return ArchiveCheck[FakeStore, FakePrograms, FixedSpace, HostPlists](
            Stage[FakeStore, FakePrograms, FixedSpace, HostPlists](
                self.store.copy(),
                self.programs.copy(),
                FixedSpace(free),
                HostPlists(HostRoot.at(self.dir)),
                HostRoot.at(self.dir),
            )
        )

    def path(self, host: String) -> String:
        return HostRoot.at(self.dir).path(host)

    def prepared(self, entry: XcodeEntry, data: List[UInt8]) raises:
        """The archive fetched into the check directory, as the prepare does."""
        self.store.then_body(chunks_of(data, 16))
        var order = List[XcodeEntry]()
        order.append(entry.copy())
        self.check(100 * GIB).prepare(order)

    def preamble(self):
        self.programs.then(String(SW_VERS), 0, "ProductVersion: 26.0\n", "")
        self.programs.then(String(UNAME), 0, "Darwin arm64\n", "")


def _data() -> List[UInt8]:
    return bytes_text("an Xcode archive, a few bytes long, with a made-up body")


def _order(entry: XcodeEntry) -> List[XcodeEntry]:
    var out = List[XcodeEntry]()
    out.append(entry.copy())
    return out^


def _prepare(rig: Rig, entries: List[XcodeEntry], free: UInt64 = 100 * GIB) -> Optional[KindError]:
    try:
        rig.check(free).prepare(entries)
    except e:
        return Optional[KindError](e^)
    return None


def _names(steps: List[MaintenanceProbeStep]) -> List[String]:
    var out = List[String]()
    for i in range(len(steps)):
        out.append(steps[i].name)
    return out^


def _verdict(steps: List[MaintenanceProbeStep]) -> MaintenanceProbeStep:
    return steps[len(steps) - 1].copy()


def _expect(got: Optional[KindError], reason: String, detail: String) raises:
    assert_true(Bool(got))
    assert_true(got.value().is_deferred)
    assert_equal(got.value().reason, reason)
    assert_equal(got.value().detail, detail)


# Proves one valid entry is fetched to `<check>/Xcode.xip`, no entry removes what an earlier check left, and two entries, an invalid
# one, a short volume, an unreadable volume and a failed fetch each defer with their reason and leave no directory. Catches a check that
# leaves an archive in `/Applications`.
def test_prepare_fetches_the_archive_into_the_check_directory() raises:
    var data = _data()
    var entry = entry_of(data, "16.4", "16F6")
    var rig = Rig("xcode_check_prepare")
    rig.store.then_body(chunks_of(data, 16))
    assert_false(Bool(_prepare(rig, _order(entry))))
    assert_true(_exists(rig.path(String(CHECK_DIR) + "/Xcode.xip")))
    assert_equal(len(rig.store.reads()), 1)
    assert_false(Bool(_prepare(rig, List[XcodeEntry]())))
    assert_false(_exists(rig.path(CHECK_DIR)))
    var two = List[XcodeEntry]()
    two.append(entry.copy())
    two.append(entry.copy())
    _expect(_prepare(rig, two), "xcode_order_invalid", "a probe checks one archive; the order names 2")
    var bad = XcodeEntry("16.4", "16F6", 0, entry.sha256)
    var refused = _prepare(rig, _order(bad))
    assert_true(Bool(refused))
    assert_equal(refused.value().reason, "xcode_order_invalid")
    var size = len(data)
    _expect(
        _prepare(rig, _order(entry), UInt64(4 * size - 1)),
        "free_space_short",
        String(4 * size - 1) + " bytes are free on the volume of /Applications; the check needs " + String(4 * size),
    )
    var failed = Rig("xcode_check_prepare_fail")
    failed.store.then_not_found()
    _expect(
        _prepare(failed, _order(entry)),
        "xcode_not_in_store",
        "the store holds no archive /v1/xcode/" + entry.sha256,
    )
    assert_false(_exists(failed.path(CHECK_DIR)))
    var unreadable = ArchiveCheck[FakeStore, FakePrograms, FixedSpace, HostPlists](
        Stage[FakeStore, FakePrograms, FixedSpace, HostPlists](
            rig.store.copy(),
            rig.programs.copy(),
            FixedSpace(0, Optional[String]("statvfs failed")),
            HostPlists(HostRoot.at(rig.dir)),
            HostRoot.at(rig.dir),
        )
    )
    var seen = Optional[KindError]()
    try:
        unreadable.prepare(_order(entry))
    except e:
        seen = Optional[KindError](e^)
    _expect(seen, "free_space_unreadable", "statvfs failed")
    assert_true(unreadable.present())


# Proves the eight steps run in order with their outputs and exit codes and the check directory is removed. Catches a step left out or
# an archive left behind.
def test_the_steps_of_a_good_archive_pass_and_leave_nothing() raises:
    var data = _data()
    var entry = entry_of(data, "16.4", "16F6")
    var rig = Rig("xcode_check_pass")
    rig.prepared(entry, data)
    rig.preamble()
    rig.programs.then(String(PKGUTIL), 0, apple_report(), "")
    rig.programs.then_making(String(XIP), "", words(String(APP)), words(version_plist("16.4", "16F6")))
    rig.programs.then(String(CODESIGN), 0, "valid on disk\n", "")
    var steps = rig.check(100 * GIB).steps(_order(entry))
    assert_equal(_names(steps), words("sw_vers", "uname", "pkgutil", "xip", "app", "version", "codesign", "verdict"))
    assert_equal(steps[0].output, "ProductVersion: 26.0")
    assert_equal(steps[1].output, "Darwin arm64")
    assert_equal(steps[2].output, String(APPLE_SIGNED))
    assert_equal(steps[2].exit_code.value(), 0)
    assert_equal(steps[4].output, "Xcode.app")
    assert_false(Bool(steps[4].exit_code))
    assert_equal(steps[5].output, "16.4 16F6")
    assert_equal(steps[6].output, "valid on disk")
    assert_equal(steps[7].output, "pass")
    assert_equal(steps[7].exit_code.value(), 0)
    assert_false(_exists(rig.path(CHECK_DIR)))


# Proves pkgutil not Apple's, xip failing, two apps, another build, no version list and codesign failing each end the steps with a
# verdict of exit 1 naming the reason. Catches a check that goes on after a refusal.
def test_a_step_that_refuses_ends_the_steps_with_exit_one() raises:
    var data = _data()
    var entry = entry_of(data, "16.4", "16F6")
    var cases = words("pkgutil", "xip", "two", "build", "nolist", "codesign")
    var reasons = words(
        "xcode_archive_not_apple: pkgutil --check-signature: its status is \"signed by a developer\", not \"signed Apple Software\"",
        "xcode_expand_failed: xip --expand exited 2: boom",
        "xcode_expand_failed: xip --expand made 2 apps, not one Xcode",
        "xcode_build_mismatch: the app is Xcode 16.4 (16F7); the order names Xcode 16.4 (16F6)",
        "xcode_build_mismatch: " + String(CHECK_DIR),
        "xcode_signature_invalid: codesign --verify exited 1: nope",
    )
    var counts = words("3", "4", "5", "6", "6", "7")  # the steps before the verdict
    for i in range(len(cases)):
        var rig = Rig("xcode_check_refuse_" + cases[i])
        rig.prepared(entry, data)
        rig.preamble()
        var report = apple_report()
        if cases[i] == "pkgutil":
            report = report.replace("signed Apple Software", "signed by a developer")
        rig.programs.then(String(PKGUTIL), 0, report, "")
        if cases[i] == "xip":
            rig.programs.then(String(XIP), 2, "", "boom")
        elif cases[i] == "two":
            rig.programs.then_making(String(XIP), "", words("A.app/x", "B.app/x"), words("1", "2"))
        elif cases[i] == "build":
            rig.programs.then_making(String(XIP), "", words(String(APP)), words(version_plist("16.4", "16F7")))
        elif cases[i] == "nolist":
            rig.programs.then_making(String(XIP), "", words("Xcode.app/other"), words("x"))
        else:
            rig.programs.then_making(String(XIP), "", words(String(APP)), words(version_plist("16.4", "16F6")))
            rig.programs.then(String(CODESIGN), 1, "", "nope")
        var steps = rig.check(100 * GIB).steps(_order(entry))
        var last = _verdict(steps)
        assert_equal(last.exit_code.value(), 1)
        if cases[i] == "nolist":
            assert_true(last.output.startswith(reasons[i]))
            assert_true(last.output.endswith("Contents/version.plist is missing"))
        else:
            assert_equal(last.output, reasons[i])
        assert_equal(len(steps), Int(counts[i]) + 1)
        assert_false(_exists(rig.path(CHECK_DIR)))


# Proves a missing check directory, a missing archive, programs that do not start, are killed or signalled, a volume short at the
# cutover and an order of no archive each end the steps with no exit code. Catches an archive refused for the Mac's fault.
def test_a_check_that_cannot_finish_says_so_with_no_exit_code() raises:
    var data = _data()
    var entry = entry_of(data, "16.4", "16F6")
    var none = Rig("xcode_check_unfinished1")
    var steps = none.check(100 * GIB).steps(_order(entry))
    assert_equal(_names(steps), words("sw_vers", "uname", "verdict"))
    assert_true(steps[0].output.startswith("not run: "))
    assert_false(Bool(_verdict(steps).exit_code))
    assert_true(_verdict(steps).output.startswith("xcode_staging_failed: "))
    var empty = none.check(100 * GIB).steps(List[XcodeEntry]())
    assert_true(_verdict(empty).output.startswith("xcode_order_invalid: a probe checks one archive; the order names 0"))
    var nofile = Rig("xcode_check_unfinished2")
    nofile.prepared(entry, data)
    nofile.preamble()
    nofile.programs.then_failure(String(PKGUTIL), ToolFailure.spawn("gone"))
    var spawned = nofile.check(100 * GIB).steps(_order(entry))
    assert_equal(_names(spawned), words("sw_vers", "uname", "pkgutil", "verdict"))
    assert_equal(spawned[2].output, "/usr/sbin/pkgutil could not start: gone")
    assert_equal(_verdict(spawned).output, "xcode_check_unfinished: /usr/sbin/pkgutil could not start: gone")
    var killed = Rig("xcode_check_unfinished3")
    killed.prepared(entry, data)
    killed.programs.then_failure(String(SW_VERS), ToolFailure.timed_out())
    killed.programs.then_signaled(String(UNAME))
    killed.programs.then_failure(String(PKGUTIL), ToolFailure.timed_out())
    var ended = killed.check(100 * GIB).steps(_order(entry))
    assert_equal(ended[0].output, "/usr/bin/sw_vers was killed at its deadline of 60s")
    assert_equal(ended[1].output, "/usr/bin/uname was ended by a signal")
    assert_false(Bool(ended[0].exit_code))
    var short = Rig("xcode_check_unfinished4")
    short.prepared(entry, data)
    short.preamble()
    short.programs.then(String(PKGUTIL), 0, apple_report(), "")
    var size = len(data)
    var shortened = short.check(UInt64(3 * size - 1)).steps(_order(entry))
    assert_equal(
        _verdict(shortened).output,
        "free_space_short: "
        + String(3 * size - 1)
        + " bytes are free on the volume of /Applications; the check needs "
        + String(3 * size),
    )
    var unreadable = Rig("xcode_check_unfinished5")
    unreadable.prepared(entry, data)
    unreadable.preamble()
    unreadable.programs.then(String(PKGUTIL), 0, apple_report(), "")
    var check = ArchiveCheck[FakeStore, FakePrograms, FixedSpace, HostPlists](
        Stage[FakeStore, FakePrograms, FixedSpace, HostPlists](
            unreadable.store.copy(),
            unreadable.programs.copy(),
            FixedSpace(0, Optional[String]("statvfs failed")),
            HostPlists(HostRoot.at(unreadable.dir)),
            HostRoot.at(unreadable.dir),
        )
    )
    assert_equal(_verdict(check.steps(_order(entry))).output, "free_space_unreadable: statvfs failed")
    var odd = Rig("xcode_check_unfinished6")
    odd.prepared(entry, data)
    odd.preamble()
    odd.programs.then(String(PKGUTIL), 1, "", "bad")
    var refused = odd.check(100 * GIB).steps(_order(entry))
    assert_equal(_verdict(refused).output, "xcode_archive_not_apple: pkgutil --check-signature exited 1: bad")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
