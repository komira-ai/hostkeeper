# =============================================================================
# test_testing_drive.mojo -- the port the sequencer's tests stand on (`FakePort`, `Launched`, `write_params`, `seed`): what it answers,
# what it keeps and what it writes.
# =============================================================================
#
# New in the Mojo port: the Rust tests have no such port (they run the sequencer through the daemon's rig). A test of the sequencer is
# only as good as its port, so the port's own rules are pinned here, and the harness counts toward the package's coverage.
#
# Tests:
#   * test_a_launch_is_answered_by_its_step_then_by_the_script_then_ok -- a step with an answer ends as answered (every time), the
#     others take the script in order, and after the script a launch ends `Ok`. Catches an answer that is used up, or a script that
#     moves on for a launch it did not answer.
#   * test_a_launch_is_kept_with_what_the_sequencer_gave_it -- the directory, step, run, try, `running` flag and the parameters read
#     (their run id and kinds, or why they did not read) are kept in order, with the logs and the alerts (`<alert> <detail>`); a
#     `Launched` compares by value and writes its step. Catches a port that forgets what the sequencer launched.
#   * test_the_boot_id_is_answered_as_told -- a new port answers `boot-a`; `boot` changes it; `lose_boot_id` makes it unreadable with
#     the error given and `boot` restores it; copies of the port share all of it. Catches a boot id the test cannot control.
#   * test_a_cutover_that_reboots_writes_the_reboot_into_the_record -- with `reboot_on_apply`, the launch of that kind's apply writes
#     the boot id into the record in the launch's directory, and a launch of another step or kind writes nothing; with
#     `damage_record_on` the launch of the step overwrites the record with bytes that are not one. Catches an effect that fires on the
#     wrong step, or not at all.
#   * test_the_params_and_the_seed_are_written_as_the_hook_reads_them -- `write_params` writes the run's parameters as proto3 JSON
#     that `MaintainParams.read()` reads back (run id, kinds), `seed` saves the record and its parameters and gives a store that reads
#     the record back, and a directory that is not there is refused with the system's words. Catches a seeded turn the sequencer
#     cannot read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import MaintenanceKind

from hostkeeper_steps._sys import IoError, join, read_text
from hostkeeper_steps.clock import BootIdError
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.maintenance_machine import Launch, Outcome
from hostkeeper_steps.maintenance_record import Kind, MAINTENANCE_RECORD_FILE, MaintenanceRecord
from hostkeeper_steps.maintenance_rig import boot, kinds_of, record, service
from hostkeeper_steps.maintenance_store import MaintenanceLoaded, MaintenanceStore

from hostkeeper_daemon_maintenance.drive import RunParams, read_params
from hostkeeper_daemon_maintenance.hook_input import FileInput
from hostkeeper_daemon_maintenance.hook_params import MaintainParams
from hostkeeper_daemon_maintenance.runs import PARAMS_FILE
from hostkeeper_daemon_maintenance.testing_drive import BOOT_A, FakePort, GARBAGE, Launched, seed, write_params


def _names(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(name.copy())
    return out^


def _dir(name: String) raises -> String:
    var dir = scratch(test_tmpdir(), "dm_port_" + name)
    return dir^


def _launch(port: FakePort, dir: String, rec: MaintenanceRecord, step: Launch) -> Outcome:
    return port.launch(dir, rec, step, RunParams.failed("no parameters"))


def test_a_launch_is_answered_by_its_step_then_by_the_script_then_ok() raises:
    var dir = _dir("answers")
    var rec = record(kinds_of(Kind.linux()), List[String]())
    var port = FakePort()
    var script = List[Outcome]()
    script.append(Outcome.failed("first"))
    script.append(Outcome.deferred("second"))
    port.script(script^)
    port.answer("check", Outcome.failed("always"))

    assert_true(_launch(port, dir, rec, Launch.stage()) == Outcome.failed("first"))
    assert_true(_launch(port, dir, rec, Launch.check()) == Outcome.failed("always"))
    assert_true(_launch(port, dir, rec, Launch.stage()) == Outcome.deferred("second"))
    assert_true(_launch(port, dir, rec, Launch.check()) == Outcome.failed("always"))
    assert_true(_launch(port, dir, rec, Launch.stage()) == Outcome.ok())
    assert_true(_launch(port, dir, rec, Launch.apply(Kind.linux())) == Outcome.ok())
    assert_equal(len(port.steps()), 6)


def test_a_launch_is_kept_with_what_the_sequencer_gave_it() raises:
    var dir = _dir("kept")
    var turn = record(kinds_of(Kind.linux(), Kind.reboot()), _names("alpha"))
    _ = seed(dir, turn.copy())
    var port = FakePort()
    var copy = port.copy()
    var read = read_params(dir)
    _ = port.launch(dir, turn, Launch.drain(service("alpha")), read)
    _ = copy.launch(dir, turn, Launch.stage(), RunParams.failed("it does not read"))
    port.log("one line")
    copy.alert("an_alert", "with detail")

    var launches = port.launches()
    assert_equal(len(launches), 2)
    assert_equal(launches[0].dir, dir)
    assert_equal(launches[0].step, "drain alpha")
    assert_equal(launches[0].run_id, "run-1")
    assert_equal(launches[0].order_try, UInt64(1))
    assert_false(launches[0].running)
    assert_true(launches[0].params_ok)
    assert_equal(launches[0].params_error, "")
    assert_equal(launches[0].params_run_id, "run-1")
    assert_equal(launches[0].params_kinds[0], "linux")
    assert_equal(launches[0].params_kinds[1], "reboot")
    assert_equal(launches[1].step, "stage")
    assert_false(launches[1].params_ok)
    assert_equal(launches[1].params_error, "it does not read")
    assert_equal(launches[1].params_run_id, "")
    assert_equal(len(launches[1].params_kinds), 0)
    assert_equal(port.steps()[1], "stage")
    assert_equal(copy.logs()[0], "one line")
    assert_equal(port.alerts()[0], "an_alert with detail")

    assert_true(launches[0] == launches[0].copy())
    assert_true(launches[0] != launches[1])
    var other = launches[0].copy()
    other.running = True
    assert_true(launches[0] != other)
    assert_true(String(launches[0]).startswith("drain alpha"))
    assert_true(Launched(dir, "x", "r", 1, False, True, "", "r", List[String]()) != Launched(dir, "x", "r", 2, False, True, "", "r", List[String]()))


def test_the_boot_id_is_answered_as_told() raises:
    var port = FakePort()
    var copy = port.copy()
    assert_equal(String(BOOT_A), "boot-a")
    assert_equal(port.boot_id().as_str(), "boot-a")
    port.boot(boot(7))
    assert_equal(copy.boot_id().as_str(), "boot-7")
    port.lose_boot_id(BootIdError.read("the fake source", IoError.other("gone")))
    var said = String()
    try:
        _ = copy.boot_id()
    except e:
        said = String(e)
    assert_equal(said, "the boot id cannot be read from the fake source: gone")
    port.boot(boot(8))
    assert_equal(copy.boot_id().as_str(), "boot-8")


def test_a_cutover_that_reboots_writes_the_reboot_into_the_record() raises:
    var dir = _dir("effects")
    var turn = record(kinds_of(Kind.macos(), Kind.xcode()), List[String]())
    var store = seed(dir, turn.copy())
    var port = FakePort()
    port.reboot_on_apply(Kind.macos(), boot(3))

    _ = port.launch(dir, turn, Launch.stage(), RunParams.failed("x"))
    _ = port.launch(dir, turn, Launch.apply(Kind.xcode()), RunParams.failed("x"))
    assert_false(Bool(store.load().record.value().kinds[0].reboot_under_way))
    assert_false(Bool(store.load().record.value().kinds[1].reboot_under_way))

    _ = port.launch(dir, turn, Launch.apply(Kind.macos()), RunParams.failed("x"))
    var loaded = store.load()
    assert_equal(loaded.kind, MaintenanceLoaded.CURRENT)
    assert_true(loaded.record.value().kinds[0].reboot_under_way.value() == boot(3))
    assert_false(Bool(loaded.record.value().kinds[1].reboot_under_way))

    port.damage_record_on("check")
    _ = port.launch(dir, turn, Launch.stage(), RunParams.failed("x"))
    assert_equal(store.load().kind, MaintenanceLoaded.CURRENT)
    _ = port.launch(dir, turn, Launch.check(), RunParams.failed("x"))
    assert_equal(read_text(join(dir, MAINTENANCE_RECORD_FILE)), String(GARBAGE))


def test_the_params_and_the_seed_are_written_as_the_hook_reads_them() raises:
    var dir = _dir("seed")
    var kinds = List[MaintenanceKind]()
    kinds.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_REBOOT))
    kinds.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_LINUX))
    write_params(dir, "run-9", kinds)
    var read = MaintainParams.read[FileInput](FileInput(join(dir, PARAMS_FILE)))
    assert_equal(read.run_id(), "run-9")
    assert_equal(len(read.kinds()), 2)
    assert_equal(read.kinds()[0].name(), "linux")
    assert_equal(read.kinds()[1].name(), "reboot")

    var other = _dir("seed_record")
    var turn = record(kinds_of(Kind.reboot(), Kind.linux()), _names("alpha"))
    var store = seed(other, turn.copy())
    var loaded = store.load()
    assert_equal(loaded.kind, MaintenanceLoaded.CURRENT)
    assert_true(loaded.record.value() == turn)
    var seeded = read_params(other)
    assert_true(seeded.is_ok())
    assert_equal(seeded.params.value().run_id(), "run-1")
    assert_equal(len(seeded.params.value().kinds()), 2)

    var refused = String()
    try:
        _ = seed(join(other, "absent"), turn^)
    except e:
        refused = String(e)
    assert_true(refused.find("No such file or directory").or_else(-1) >= 0, refused)
    var failed = String()
    try:
        write_params(join(other, "absent"), "run-1", kinds)
    except e:
        failed = String(e)
    assert_true(failed.find("No such file or directory").or_else(-1) >= 0, failed)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
