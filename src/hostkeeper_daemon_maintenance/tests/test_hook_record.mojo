# =============================================================================
# test_hook_record.mojo -- the maintenance hook's run record over the maintenance run record's file: what each kind's state reads
# from it, what the hook's two writes change (and leave), the failures that name what is wrong with the record, where the record
# is found from the parameters file, and a `cutover` that records its reboot there.
# =============================================================================
#
# The port of the six tests of crates/hostkeeper-daemon/tests/maintenance_hook_record.rs and four new tests of the host's record
# (`HostRecord`, `record_kind`, a bare file name and "/"). The record is written and read through `MaintenanceStore` in a scratch
# directory of the test, and every failure is the exact text of the Rust.
#
# Deviations from the Rust: the stopped write is the step record's `CrashGate.always()` (the Rust's `Arc::new(|_| true)`), whose
# point is written `BeforeWrite(n)` as the Rust writes it; the unreadable record's text is the store's own (`String(error)` of the
# error `load` raises), read here and compared as the Rust does; a bare file name (`beside_params("params.json")`) is the record of the
# working directory ("." here, the empty path of the Rust).
#
# Tests:
#   test_each_kind_reads_its_progress_from_the_saved_record -- each kind's state is read from the saved record: applied, reboot under
#       way (with the boot it was asked in), neither; a kind the record does not hold is pending. Catches a kind read as the progress
#       of another, an applied kind read as pending (installed again), a missing kind taken as a failure.
#   test_a_reboot_under_way_is_recorded_and_the_rest_of_the_record_is_kept -- recording a reboot under way reads back as that kind's
#       state and changes nothing else: the whole record loaded afterwards is the saved one with that one field. Catches a write that
#       drops the step, the drained services or the other kinds, which the daemon's sequencer owns.
#   test_applied_is_recorded_and_clears_the_reboot_under_way -- recording a kind applied sets it applied, clears its reboot under way
#       and changes nothing else. Catches an applied kind still holding its reboot (a later step waits on it again), or a write that
#       touches another kind.
#   test_a_record_that_is_not_this_runs_fails_naming_what_is_wrong -- no record, another run's record, a kind the record lacks, a newer
#       schema, a record that does not read and a write the store refuses each fail the read and the writes with the exact text; a
#       newer record is left as it was. Catches another run's progress taken for this run's, a missing record taken as every kind
#       pending, a newer record read as an older one and written over.
#   test_the_record_is_found_beside_the_parameters_file -- the record beside a parameters file is the one in that file's directory;
#       standard input, "", "/" have none, a bare file name has the working directory's. Catches the record looked for in the working
#       directory instead of beside the parameters, or a record invented for parameters that have no place.
#   test_a_cutover_records_its_reboot_in_the_file_beside_its_parameters -- a cutover of a kind that needs a reboot, with the record
#       beside its parameters file, writes the reboot under way and the boot id to the file before the reboot is asked for and ends
#       `reboot_under_way`; the cutover of the next boot records the kind applied, clears the reboot, installs nothing again.
#       Catches a reboot asked for with nothing on disk to find it by, or a kind installed again after its reboot.
#   test_a_host_record_without_a_store_holds_nothing_and_refuses_writes -- `HostRecord` of no store answers as `Unwired`: pending, a
#       write is not wired. Catches a host with no record that claims a write.
#   test_a_host_record_with_a_store_answers_as_the_store -- `HostRecord` over a store reads and writes the same file as the store.
#       Catches a wrapper that reads another record than the one it writes.
#   test_each_hook_kind_is_the_records_kind_of_the_same_word -- `record_kind` maps each of the six hook kinds to the record's kind of
#       the same word. Catches a kind of the hook written as another in the record.
#   test_a_record_of_kinds_the_run_does_not_name_is_not_changed -- a write of a kind the record holds leaves the other kinds' progress
#       as saved, and a read of a kind the record lacks is pending where the write of it fails. Catches a read that fails for a kind a
#       cutover has not reached.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_config.names import ServiceName
from hostkeeper_hook import Outcome
from hostkeeper_steps._sys import join, read_text, unlink
from hostkeeper_steps.clock import BootId
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.maintenance_record import Kind as RecordKind
from hostkeeper_steps.maintenance_record import MAINTENANCE_RECORD_FILE, MaintenanceRecord, RunStep
from hostkeeper_steps.maintenance_rig import services
from hostkeeper_steps.maintenance_store import MaintenanceLoaded, MaintenanceStore
from hostkeeper_steps.record_store import CrashGate

from hostkeeper_daemon_maintenance.hook import HookPorts, HookStep, main_with
from hostkeeper_daemon_maintenance.hook_input import FileInput
from hostkeeper_daemon_maintenance.hook_params import Kind
from hostkeeper_daemon_maintenance.hook_ports import KindState, RecordError
from hostkeeper_daemon_maintenance.hook_store import HostRecord, StoreRecord, record_kind
from hostkeeper_daemon_maintenance.testing_hook import (
    BOOT_A,
    BOOT_B,
    RUN,
    Effects,
    FakeBootId,
    FakeKind,
    FakeKinds,
    FakeRebooter,
    fakes,
    log_of,
    rebooting,
)


def _boot(text: String) raises -> BootId:
    return BootId.uuid("the test's boot id", text)


def _failed(text: String) -> RecordError:
    return RecordError.failed(text)


def _put(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _record(kinds: List[RecordKind]) raises -> MaintenanceRecord:
    """A record of the run `RUN` with `kinds`, two services of which the first is drained, at the `apply` step with its launch
    written: every field the hook does not own set to something."""
    var names: List[String] = ["web", "db"]
    var record = MaintenanceRecord.new(String(RUN), "order-1", UInt64(3), kinds, services(names))
    record.drained = List[ServiceName]()
    record.drained.append(record.services[0].copy())
    record.step = RunStep.apply()
    record.running = True
    return record^


def _holding(dir: String, record: Optional[MaintenanceRecord]) raises -> StoreRecord:
    """A `StoreRecord` over `dir`, holding `record` when there is one."""
    if record:
        MaintenanceStore(dir).save(record.value())
    return StoreRecord(MaintenanceStore(dir))


def _on_disk(dir: String) raises -> MaintenanceRecord:
    var loaded = MaintenanceStore(dir).load()
    assert_equal(loaded.kind, MaintenanceLoaded.CURRENT)
    return loaded.record.value().copy()


def _two(a: RecordKind, b: RecordKind) -> List[RecordKind]:
    var out = List[RecordKind]()
    out.append(a)
    out.append(b)
    return out^


def _three(a: RecordKind, b: RecordKind, c: RecordKind) -> List[RecordKind]:
    var out = _two(a, b)
    out.append(c)
    return out^


def _one(a: RecordKind) -> List[RecordKind]:
    var out = List[RecordKind]()
    out.append(a)
    return out^


def _outcomes(store: StoreRecord, run_id: String, kind: Kind) raises -> List[Optional[RecordError]]:
    """What the state read, the reboot write and the applied write of `kind` of `run_id` each failed with (none: succeeded)."""
    var out = List[Optional[RecordError]]()
    try:
        _ = store.state(run_id, kind)
        out.append(Optional[RecordError]())
    except e:
        out.append(Optional[RecordError](e.copy()))
    var boot_a = _boot(BOOT_A)
    try:
        store.reboot_under_way(run_id, kind, boot_a)
        out.append(Optional[RecordError]())
    except e:
        out.append(Optional[RecordError](e.copy()))
    try:
        store.applied(run_id, kind, "1")
        out.append(Optional[RecordError]())
    except e:
        out.append(Optional[RecordError](e.copy()))
    return out^


def _all_fail_with(got: List[Optional[RecordError]], text: String) raises:
    assert_equal(len(got), 3)
    for i in range(3):
        assert_true(Bool(got[i]), text)
        assert_equal(got[i].value(), _failed(text))


def test_each_kind_reads_its_progress_from_the_saved_record() raises:
    var dir = scratch(test_tmpdir(), "mh-record-state")
    var saved = _record(_three(RecordKind.macos(), RecordKind.xcode(), RecordKind.linux()))
    saved.kinds[1].reboot_under_way = Optional[BootId](_boot(BOOT_A))
    saved.kinds[2].applied = True
    var store = _holding(dir, Optional[MaintenanceRecord](saved^))
    assert_equal(store.state(RUN, Kind.macos()), KindState.pending())
    assert_equal(store.state(RUN, Kind.xcode()), KindState.reboot_under_way(_boot(BOOT_A)))
    assert_equal(store.state(RUN, Kind.linux()), KindState.applied())
    assert_equal(store.state(RUN, Kind.reboot()), KindState.pending())


def test_a_reboot_under_way_is_recorded_and_the_rest_of_the_record_is_kept() raises:
    var dir = scratch(test_tmpdir(), "mh-record-reboot")
    var saved = _record(_two(RecordKind.linux(), RecordKind.reboot()))
    var store = _holding(dir, Optional[MaintenanceRecord](saved.copy()))
    store.reboot_under_way(RUN, Kind.linux(), _boot(BOOT_A))
    assert_equal(store.state(RUN, Kind.linux()), KindState.reboot_under_way(_boot(BOOT_A)))
    var expected = saved^
    expected.kinds[0].reboot_under_way = Optional[BootId](_boot(BOOT_A))
    assert_equal(_on_disk(dir), expected)


def test_applied_is_recorded_and_clears_the_reboot_under_way() raises:
    var dir = scratch(test_tmpdir(), "mh-record-applied")
    var saved = _record(_two(RecordKind.linux(), RecordKind.reboot()))
    saved.kinds[0].reboot_under_way = Optional[BootId](_boot(BOOT_A))
    var store = _holding(dir, Optional[MaintenanceRecord](saved.copy()))
    store.applied(RUN, Kind.linux(), "1.2.3")
    assert_equal(store.state(RUN, Kind.linux()), KindState.applied())
    var expected = saved^
    expected.kinds[0].applied = True
    expected.kinds[0].reboot_under_way = None
    assert_equal(_on_disk(dir), expected)


def test_a_record_that_is_not_this_runs_fails_naming_what_is_wrong() raises:
    var dir = scratch(test_tmpdir(), "mh-record-failures")
    var saved = _record(_one(RecordKind.linux()))

    var absent = _holding(dir, None)
    _all_fail_with(_outcomes(absent, RUN, Kind.linux()), "there is no run record")

    var store = _holding(dir, Optional[MaintenanceRecord](saved.copy()))
    var fine = _outcomes(store, RUN, Kind.linux())
    for i in range(3):
        assert_false(Bool(fine[i]))
    _all_fail_with(_outcomes(store, "run-8", Kind.linux()), "the run record holds run run-7, not run-8")
    var lacking = _outcomes(store, RUN, Kind.xcode())
    assert_false(Bool(lacking[0]))
    assert_true(Bool(lacking[1]))
    assert_true(Bool(lacking[2]))
    assert_equal(lacking[1].value(), _failed("the run record has no kind xcode"))
    assert_equal(lacking[2].value(), _failed("the run record has no kind xcode"))

    var record_file = join(dir, String(MAINTENANCE_RECORD_FILE))
    _put(record_file, '{"schema":2}')
    _all_fail_with(_outcomes(store, RUN, Kind.linux()), "the run record has schema 2, of a newer hostkeeper")
    assert_equal(read_text(record_file), '{"schema":2}')

    _put(record_file, "not json")
    var unreadable = String("")
    try:
        _ = MaintenanceStore(dir).load()
    except e:
        unreadable = String(e)
    assert_true(unreadable.byte_length() > 0)
    _all_fail_with(_outcomes(store, RUN, Kind.linux()), unreadable)

    unlink(record_file)
    MaintenanceStore(dir).save(saved)
    var stopped = StoreRecord(MaintenanceStore(dir).with_crash_gate(CrashGate.always()))
    # The store counts its writes: the first is stopped as write 1, the second as write 2.
    var first: Optional[RecordError] = None
    var boot_a = _boot(BOOT_A)
    try:
        stopped.reboot_under_way(RUN, Kind.linux(), boot_a)
    except e:
        first = Optional[RecordError](e.copy())
    var second: Optional[RecordError] = None
    try:
        stopped.applied(RUN, Kind.linux(), "1")
    except e:
        second = Optional[RecordError](e.copy())
    assert_equal(first.value(), _failed("stopped at BeforeWrite(1)"))
    assert_equal(second.value(), _failed("stopped at BeforeWrite(2)"))
    assert_equal(_on_disk(dir), saved)


def test_the_record_is_found_beside_the_parameters_file() raises:
    assert_false(Bool(StoreRecord.beside_params("-")))
    assert_false(Bool(StoreRecord.beside_params("")))
    assert_false(Bool(StoreRecord.beside_params("/")))
    assert_true(Bool(StoreRecord.beside_params("params.json")))
    var dir = scratch(test_tmpdir(), "mh-record-beside")
    var saved = _record(_one(RecordKind.linux()))
    saved.kinds[0].applied = True
    _ = _holding(dir, Optional[MaintenanceRecord](saved^))
    var beside = StoreRecord.beside_params(join(dir, "params.json"))
    assert_true(Bool(beside))
    assert_equal(beside.value().state(RUN, Kind.linux()), KindState.applied())


def test_a_cutover_records_its_reboot_in_the_file_beside_its_parameters() raises:
    var dir = scratch(test_tmpdir(), "mh-record-cutover")
    var params = join(dir, "params.json")
    _put(params, String('{"runId":"', RUN, '","kinds":["MAINTENANCE_KIND_LINUX"]}'))
    var effects = Effects()
    var kinds = FakeKinds(fakes(FakeKind.rebooting(Kind.linux(), "1.2.3", effects)))
    var store = _holding(dir, Optional[MaintenanceRecord](_record(_one(RecordKind.linux()))))
    var boot_id = FakeBootId(String(BOOT_A))
    var ports = HookPorts[FakeKinds, StoreRecord, FakeRebooter, FakeBootId](
        kinds^, store^, FakeRebooter(effects), boot_id.copy()
    )

    var stdout = String()
    assert_equal(main_with(HookStep.cutover(), FileInput(params), ports, stdout), Outcome.SUCCESS)
    assert_equal(stdout, rebooting("linux").line + "\n")
    assert_equal(effects.taken(), log_of("linux cutover", "reboot"))
    var expected = _record(_one(RecordKind.linux()))
    expected.kinds[0].reboot_under_way = Optional[BootId](_boot(BOOT_A))
    assert_equal(_on_disk(dir), expected)

    boot_id.set(BOOT_B)
    var again = String()
    assert_equal(main_with(HookStep.cutover(), FileInput(params), ports, again), Outcome.SUCCESS)
    assert_equal(effects.taken(), log_of("linux after_reboot"))
    expected.kinds[0].reboot_under_way = None
    expected.kinds[0].applied = True
    assert_equal(_on_disk(dir), expected)


def test_a_host_record_without_a_store_holds_nothing_and_refuses_writes() raises:
    var empty = HostRecord(None)
    assert_false(empty.is_wired())
    for kind in Kind.all():
        assert_equal(empty.state(RUN, kind), KindState.pending())
        var wrote = False
        var boot_a = _boot(BOOT_A)
        try:
            empty.reboot_under_way(RUN, kind, boot_a)
            wrote = True
        except e:
            assert_equal(e, RecordError.not_wired())
        assert_false(wrote)
        try:
            empty.applied(RUN, kind, "1")
            wrote = True
        except e:
            assert_equal(e, RecordError.not_wired())
        assert_false(wrote)


def test_a_host_record_with_a_store_answers_as_the_store() raises:
    var dir = scratch(test_tmpdir(), "mh-record-host")
    var store = _holding(dir, Optional[MaintenanceRecord](_record(_two(RecordKind.linux(), RecordKind.reboot()))))
    var host = HostRecord(Optional[StoreRecord](store.copy()))
    assert_true(host.is_wired())
    assert_equal(host.state(RUN, Kind.linux()), KindState.pending())
    host.reboot_under_way(RUN, Kind.linux(), _boot(BOOT_A))
    assert_equal(store.state(RUN, Kind.linux()), KindState.reboot_under_way(_boot(BOOT_A)))
    host.applied(RUN, Kind.linux(), "1")
    assert_equal(store.state(RUN, Kind.linux()), KindState.applied())
    var refused = False
    try:
        host.applied("run-8", Kind.linux(), "1")
    except e:
        refused = True
        assert_equal(e, _failed("the run record holds run run-7, not run-8"))
    assert_true(refused)


def test_each_hook_kind_is_the_records_kind_of_the_same_word() raises:
    for kind in Kind.all():
        assert_equal(record_kind(kind).name(), kind.name())
    assert_equal(record_kind(Kind.macos()), RecordKind.macos())
    assert_equal(record_kind(Kind.xcode()), RecordKind.xcode())
    assert_equal(record_kind(Kind.linux()), RecordKind.linux())
    assert_equal(record_kind(Kind.reboot()), RecordKind.reboot())
    assert_equal(record_kind(Kind.probe()), RecordKind.probe())
    assert_equal(record_kind(Kind.repair()), RecordKind.repair())


def test_a_record_of_kinds_the_run_does_not_name_is_not_changed() raises:
    var dir = scratch(test_tmpdir(), "mh-record-others")
    var saved = _record(_three(RecordKind.macos(), RecordKind.linux(), RecordKind.reboot()))
    saved.kinds[0].applied = True
    saved.kinds[2].reboot_under_way = Optional[BootId](_boot(BOOT_A))
    var store = _holding(dir, Optional[MaintenanceRecord](saved.copy()))
    store.applied(RUN, Kind.linux(), "6.8")
    var expected = saved^
    expected.kinds[1].applied = True
    assert_equal(_on_disk(dir), expected)
    assert_equal(store.state(RUN, Kind.macos()), KindState.applied())
    assert_equal(store.state(RUN, Kind.reboot()), KindState.reboot_under_way(_boot(BOOT_A)))
    assert_equal(store.state(RUN, Kind.xcode()), KindState.pending())
    var refused = False
    try:
        store.applied(RUN, Kind.xcode(), "27")
    except e:
        refused = True
        assert_equal(e, _failed("the run record has no kind xcode"))
    assert_true(refused)
    assert_equal(_on_disk(dir), expected)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
