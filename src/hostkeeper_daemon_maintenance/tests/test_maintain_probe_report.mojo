# =============================================================================
# test_maintain_probe_report.mojo -- the host's last probe and the kinds run only when named, in the heartbeat's maintenance report
# (`RunReported`, `on_demand_of`, `last_probe`): the probe file beside the run record is carried whole while it keeps the report's
# bounds and left out when it does not read or breaks one, and a Mac's daemon, alone, lists `probe` on demand. No program runs and no
# clock is read.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/maintain_probe_report.rs, all three tests. The Mac arm of `on_demand_of` is data
# (`is_mac: Bool`; the Rust takes the platform) and is tested; the Mac's probe writer is `probe_kind`'s (test_probe_kind.mojo); here the probe file is written with `write_probe` or as plain bytes.
#
# Tests:
#   * test_a_mac_alone_lists_probe_and_every_host_lists_repair_on_demand -- a Mac lists `probe` then `repair`, any other host `repair`
#     alone; the report carries the list as given beside the facts' own fields. Catches a Linux host listed for a probe it has no
#     work for (the coordinator would order it and its hook would halt it drained), a Mac not listed for one, and a daemon that takes a
#     repair turn and does not list `repair`.
#   * test_the_last_probe_is_in_every_report_until_the_next -- the probe file written beside the run record is in every report from
#     then on, whole, and the next probe replaces it; the report keeps every bound. Catches a probe written where the report does not
#     read it, read once and dropped, or an older probe shown after a newer one.
#   * test_a_probe_file_that_breaks_a_bound_or_does_not_read_is_left_out -- a probe whose output is one byte over the bound, bytes that
#     are not a probe, a missing file and a missing directory give no probe, the rest of the report is the facts' own and passes
#     `check_report`; at the bound the probe is carried. Catches a damaged probe file carried into the report, which the coordinator
#     would refuse whole, losing every maintenance fact of the host until the file is removed.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import encode_json
from runtime_paths import test_tmpdir
from sync import SpinMutex

from hostkeeper_proto.agent_maintenance import (
    MaintenanceKind,
    MaintenanceProbe,
    MaintenanceProbeStep,
    MaintenanceReport,
)
from hostkeeper_steps._sys import join, mkdir_p, unlink, write_atomic
from hostkeeper_steps.fakes import scratch

from hostkeeper_daemon_maintenance.collect_proto import new_report
from hostkeeper_daemon_maintenance.look_ports import LookAgain, MaintenanceSource
from hostkeeper_daemon_maintenance.probe_file import PROBE_FILE, write_probe
from hostkeeper_daemon_maintenance.report_bounds import MAX_PROBE_OUTPUT, check_report
from hostkeeper_daemon_maintenance.run_state import RunReported, last_probe, on_demand_of

comptime LOOKED: UInt64 = 1_700_000_000
"""The time of the last look the fake facts report."""


struct _Looks(Movable):
    var lock: SpinMutex
    var count: Int

    def __init__(out self):
        self.lock = SpinMutex()
        self.count = 0


struct Facts(MaintenanceSource, LookAgain, Copyable, Movable):
    """Facts that report a fixed look and count how often they are asked to look again. A handle."""

    var _looks: ArcPointer[_Looks]

    def __init__(out self):
        self._looks = ArcPointer[_Looks](_Looks())

    def report(self) -> MaintenanceReport:
        var report = new_report()
        report.looked_unix = LOOKED
        return report^

    def look_again(self):
        self._looks[].lock.lock()
        self._looks[].count += 1
        self._looks[].lock.unlock()


struct _Dirs(Movable):
    var state: String
    var maintenance: String
    var base: String

    def __init__(out self, state: String, maintenance: String, base: String):
        self.state = state.copy()
        self.maintenance = maintenance.copy()
        self.base = base.copy()


def _dirs(name: String) raises -> _Dirs:
    """A daemon's state directory in a scratch directory, and the run record's directory beside it, made."""
    var base = scratch(test_tmpdir(), "dm_probe_" + name)
    var state = join(base, "state")
    var maintenance = join(base, "maintenance")
    mkdir_p(state)
    mkdir_p(maintenance)
    return _Dirs(state, maintenance, base)


def _probe(run_id: String, output: String) -> MaintenanceProbe:
    """A probe of run `run_id` whose one step wrote `output`."""
    var steps = List[MaintenanceProbeStep]()
    steps.append(MaintenanceProbeStep("console", Optional[Int32](Int32(0)), output, False))
    return MaintenanceProbe(run_id, UInt64(1_800_000_000), steps^)


def _rep(text: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += text
    return out^


def _ints(kinds: List[MaintenanceKind]) -> String:
    var out = String()
    for i in range(len(kinds)):
        if i > 0:
            out += ","
        out += String(kinds[i].value)
    return out^


def _same(got: Optional[MaintenanceProbe], want: MaintenanceProbe) raises -> Bool:
    if not got:
        return False
    return encode_json(got.value()) == encode_json(want)


def test_a_mac_alone_lists_probe_and_every_host_lists_repair_on_demand() raises:
    var probe_repair = String(MaintenanceKind.MAINTENANCE_KIND_PROBE) + "," + String(
        MaintenanceKind.MAINTENANCE_KIND_REPAIR
    )
    assert_equal(_ints(on_demand_of(True)), probe_repair)
    assert_equal(_ints(on_demand_of(False)), String(MaintenanceKind.MAINTENANCE_KIND_REPAIR))

    var dirs = _dirs("on_demand")
    var mac = RunReported[Facts](Facts(), dirs.state, on_demand_of(True)).report()
    assert_equal(_ints(mac.on_demand), probe_repair)
    assert_equal(mac.looked_unix, LOOKED)
    assert_false(Bool(mac.probe), "no probe yet")
    var linux = RunReported[Facts](Facts(), dirs.state, on_demand_of(False)).report()
    assert_equal(_ints(linux.on_demand), String(MaintenanceKind.MAINTENANCE_KIND_REPAIR))
    assert_false(Bool(linux.run))


def test_the_last_probe_is_in_every_report_until_the_next() raises:
    var dirs = _dirs("reported")
    var source = RunReported[Facts](Facts(), dirs.state, on_demand_of(True))
    var path = join(dirs.maintenance, PROBE_FILE)
    var first = _probe("run-1", "root")
    write_probe(path, first)
    assert_true(_same(source.report().probe, first))
    assert_true(_same(source.report().probe, first))
    var second = _probe("run-2", "deploy")
    write_probe(path, second)
    var report = source.report()
    assert_true(_same(report.probe, second))
    assert_false(_same(report.probe, first))
    check_report(report)


def test_a_probe_file_that_breaks_a_bound_or_does_not_read_is_left_out() raises:
    var dirs = _dirs("damaged")
    var path = join(dirs.maintenance, PROBE_FILE)
    var source = RunReported[Facts](Facts(), dirs.state, List[MaintenanceKind]())
    write_probe(path, _probe("run-1", _rep("a", MAX_PROBE_OUTPUT + 1)))
    assert_false(Bool(last_probe(dirs.maintenance)))
    var report = source.report()
    assert_false(Bool(report.probe))
    assert_equal(report.looked_unix, LOOKED)
    check_report(report)

    write_probe(path, _probe("run-1", _rep("a", MAX_PROBE_OUTPUT)))
    assert_true(Bool(last_probe(dirs.maintenance)), "at its bound it is carried")
    assert_true(Bool(source.report().probe))

    var junk = List[UInt8]()
    junk.append(UInt8(0xFF))
    junk.append(UInt8(0xFF))
    write_atomic(dirs.maintenance, PROBE_FILE, Span(junk))
    assert_false(Bool(last_probe(dirs.maintenance)))
    assert_false(Bool(source.report().probe))

    unlink(path)
    assert_false(Bool(last_probe(dirs.maintenance)))
    assert_false(Bool(last_probe(join(dirs.base, "absent"))))
    assert_false(Bool(source.report().probe))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
