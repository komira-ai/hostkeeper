# =============================================================================
# test_fakes.mojo -- the fakes of the package: the recording and failing filesystem (`FaultFs`), the log
# the fakes share, the fake unit control and the fake command launcher.
# =============================================================================
#
# The port of crates/hostkeeper-placed/tests/errors.rs (log_is_shared_and_clearable, fake_launcher_records_every_run,
# fault_fs_passes_every_operation_through, fault_fs_reads_are_not_writes, failing_fault_fs_changes_nothing_and_counts_attempts,
# fault_fs_fails_the_nth_write_and_every_later_one, fault_fs_does_not_log_a_write_that_failed_on_disk, failing_read_once_fails_only_that_read,
# failing_read_persistent_fails_that_read_and_every_later_one, the_read_counter_runs_over_all_four_reads,
# fake_unit_control_records_and_fails_on_request), of crates/hostkeeper-placed/tests/tombstone.rs
# (an_empty_directory_is_removed_through_the_port, the_fake_unit_control_can_refuse_to_stop_one_unit) and of
# crates/hostkeeper-placed/tests/unit_control.rs (the_fake_keeps_which_units_are_active,
# the_fake_makes_a_unit_active_after_the_asks_it_was_told, the_fake_fails_the_calls_it_was_told_to).
#
# The fakes are handles: their copies share what they hold (the log, the counters, the active units), as the Rust ones do
# behind `Arc`. An event writes the text of the Rust `Debug` of the enum: `Write("/x")`, `SyncFile("/x")`, `SyncDir("/x")`,
# `Rename { from: "/a", to: "/b" }`, `Symlink { target: "t", link: "l" }`, `Remove("/x")`, `RemoveDir("/x")`,
# `CreateDirs("/x")`; `DaemonReload`, `Stop("a.service")`, `Start("a.service")`, `IsActive("a.service")`; `Fs(Remove("/x"))`,
# `Unit(DaemonReload)`, `Mark("hook")`. The rig's `World.snapshot` is one text that changes when anything on the disk does.
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_placed._sys import IoError, mkdir_p, symlink
from hostkeeper_placed.fakes import Event, FakeLauncher, FakeUnitControl, FaultFs, FsWrite, Log, UnitCall
from hostkeeper_placed.fs import FileKind, Fs
from hostkeeper_placed.rig import World, bytes_of, expect_list, fifo, lines, put, text_of, there
from hostkeeper_placed.unit_control import CommandLauncher, LaunchError, UnitControlError


def _events(log: Log) -> List[String]:
    """The events of the log as their texts."""
    var out = List[String]()
    for event in log.events():
        out.append(String(event))
    return out^


def _calls(runs: List[List[String]]) -> List[String]:
    """Each run as its words joined by one space."""
    var out = List[String]()
    for run in runs:
        out.append(" ".join(run))
    return out^


def _unit_err(action: String, why: String) -> UnitControlError:
    return UnitControlError(action, why)


def _is_active_err(units: FakeUnitControl, unit: String) -> Optional[UnitControlError]:
    try:
        _ = units.is_active(unit)
    except e:
        return Optional[UnitControlError](e.copy())
    return None


def _start_err(units: FakeUnitControl, unit: String) -> Optional[UnitControlError]:
    try:
        units.start_unit(unit)
    except e:
        return Optional[UnitControlError](e.copy())
    return None


def _stop_err(units: FakeUnitControl, unit: String) -> Optional[UnitControlError]:
    try:
        units.stop_unit(unit)
    except e:
        return Optional[UnitControlError](e.copy())
    return None


def _reload_err(units: FakeUnitControl) -> Optional[UnitControlError]:
    try:
        units.daemon_reload()
    except e:
        return Optional[UnitControlError](e.copy())
    return None


def _run_err(launcher: FakeLauncher, argv: List[String]) -> Optional[LaunchError]:
    try:
        launcher.run(argv)
    except e:
        return Optional[LaunchError](e.copy())
    return None


def _same_unit_error(got: Optional[UnitControlError], action: String, why: String) -> Bool:
    return Bool(got) and got.value() == _unit_err(action, why)


def test_log_is_shared_and_clearable() raises:
    """Proves two handles of a log hold one list in the order of the pushes, and `clear` empties it for both. Catches a log
    that loses or keeps events."""
    var log = Log()
    assert_equal(len(log.events()), 0)
    var other = log.copy()
    log.push(Event.unit(UnitCall.daemon_reload()))
    other.push(Event.fs(FsWrite.remove("/x")))
    expect_list(_events(log), lines("Unit(DaemonReload)", 'Fs(Remove("/x"))'))
    other.clear()
    assert_equal(len(log.events()), 0)


def test_fake_launcher_records_every_run() raises:
    """Proves the fake launcher records each argument vector, succeeds by default, and fails every run with the exit code 1,
    or with the error it was given, after recording it. Catches a launcher fake that forgets runs or fails when it should
    not."""
    var launcher = FakeLauncher.new()
    assert_equal(len(launcher.runs()), 0)
    launcher.run(lines("a", "b"))
    launcher.run(lines("c"))
    expect_list(launcher.runs_text(), lines("a b", "c"))
    assert_equal(len(launcher.runs()), 2)
    assert_equal(len(launcher.runs()[0]), 2)

    var failing = FakeLauncher.failing()
    var exited = _run_err(failing, lines("a"))
    assert_true(Bool(exited))
    assert_true(exited.value() == LaunchError.exit(1))
    expect_list(failing.runs_text(), lines("a"))

    var signalled = FakeLauncher.failing_with(LaunchError.failed("ended by a signal"))
    var ended = _run_err(signalled, lines("b"))
    assert_true(Bool(ended))
    assert_true(ended.value() == LaunchError.failed("ended by a signal"))
    expect_list(signalled.runs_text(), lines("b"))


def test_fault_fs_passes_every_operation_through() raises:
    """Proves each method of a `FaultFs` does its work on the disk under the root and logs it with the host's spelling of its
    paths, and counts seven writes. Catches a FaultFs that does not pass an operation through, or logs it wrongly."""
    var world = World.new(test_tmpdir(), "fakes_passthrough")
    var fs_ = world.fs.copy()
    var dir = "/var/lib/hostkeeper/scratch/deep"
    var file = "/var/lib/hostkeeper/scratch/deep/a"
    var renamed = "/var/lib/hostkeeper/scratch/deep/b"
    var link = "/var/lib/hostkeeper/scratch/deep/l"

    assert_equal(fs_.host_path(file), world.host(file))
    assert_false(Bool(fs_.kind(dir)))
    fs_.create_dirs(dir)
    assert_true(fs_.kind(dir).value() == FileKind.DIR)
    assert_true(there(world.host(dir)))

    fs_.write(file, bytes_of("hello"))
    assert_equal(text_of(fs_.read(file)), "hello")
    assert_true(fs_.kind(file).value() == FileKind.FILE)
    fs_.sync_file(file)
    fs_.sync_dir(dir)

    fs_.rename(file, renamed)
    assert_false(there(world.host(file)))
    assert_equal(text_of(fs_.read(renamed)), "hello")

    fs_.symlink("b", link)
    assert_equal(fs_.read_link(link), "b")
    assert_true(fs_.kind(link).value() == FileKind.SYMLINK)
    expect_list(fs_.list(dir), lines("b", "l"))

    fs_.remove_file(link)
    assert_false(there(world.host(link)))

    assert_equal(fs_.writes(), UInt64(7))
    expect_list(
        world.writes_text(),
        lines(
            'CreateDirs("' + dir + '")',
            'Write("' + file + '")',
            'SyncFile("' + file + '")',
            'SyncDir("' + dir + '")',
            'Rename { from: "' + file + '", to: "' + renamed + '" }',
            'Symlink { target: "b", link: "' + link + '" }',
            'Remove("' + link + '")',
        ),
    )


def test_fault_fs_reads_are_not_writes() raises:
    """Proves reads leave the write counter and the log alone, and a missing file or a pipe is reported as it is: a pipe is
    `Other`, a missing path is none for `kind` and NotFound for `read`, `read_link` and `list`. Catches reads counted or
    logged as writes."""
    var world = World.new(test_tmpdir(), "fakes_reads")
    fifo(world.host("/a-pipe"))
    assert_true(world.fs.kind("/a-pipe").value() == FileKind.OTHER)
    var missing = "/var/lib/hostkeeper/missing"
    assert_false(Bool(world.fs.kind(missing)))
    var kinds = List[Int]()
    try:
        _ = world.fs.read(missing)
    except e:
        kinds.append(e.kind)
    try:
        _ = world.fs.read_link(missing)
    except e:
        kinds.append(e.kind)
    try:
        _ = world.fs.list(missing)
    except e:
        kinds.append(e.kind)
    assert_equal(len(kinds), 3)
    for kind in kinds:
        assert_equal(kind, IoError.NOT_FOUND)
    assert_equal(world.fs.writes(), UInt64(0))
    assert_equal(len(world.log.events()), 0)


def test_failing_fault_fs_changes_nothing_and_counts_attempts() raises:
    """Proves with the first write failing every write method errors with its number, the tree is unchanged, nothing is
    logged and the failed attempts are counted. Catches a failing FaultFs that changes the disk, logs the attempt, or stops
    counting."""
    var world = World.new(test_tmpdir(), "fakes_failing")
    var existing = "/var/lib/hostkeeper/existing"
    put(world.host(existing), "keep")
    var before = world.snapshot()
    var fs_ = world.failing_at(1)
    var messages = List[String]()
    try:
        fs_.write("/var/lib/hostkeeper/new", bytes_of("x"))
    except e:
        messages.append(String(e))
    try:
        fs_.sync_file(existing)
    except e:
        messages.append(String(e))
    try:
        fs_.sync_dir("/var/lib/hostkeeper")
    except e:
        messages.append(String(e))
    try:
        fs_.rename(existing, "/var/lib/hostkeeper/moved")
    except e:
        messages.append(String(e))
    try:
        fs_.symlink("existing", "/var/lib/hostkeeper/newlink")
    except e:
        messages.append(String(e))
    try:
        fs_.remove_file(existing)
    except e:
        messages.append(String(e))
    try:
        fs_.create_dirs("/var/lib/hostkeeper/newdir")
    except e:
        messages.append(String(e))
    assert_equal(len(messages), 7)
    for i in range(7):
        assert_equal(messages[i], "injected failure of write " + String(i + 1))
    assert_equal(fs_.writes(), UInt64(7))
    assert_equal(world.snapshot(), before)
    assert_equal(len(world.log.events()), 0)


def test_failing_fault_fs_fails_remove_dir_too() raises:
    """Proves `remove_dir` of a `FaultFs` is logged as `RemoveDir` when it happened, and fails without touching the disk from
    the write `failing_at` names on. Catches a removal the recording filesystem does not log or does not fail."""
    var world = World.new(test_tmpdir(), "fakes_remove_dir")
    var empty = "/var/lib/hostkeeper/packages/web/1.0.0"
    mkdir_p(world.host(empty))
    world.fs.remove_dir(empty)
    assert_false(there(world.host(empty)))
    expect_list(_events(world.log), lines('Fs(RemoveDir("' + empty + '"))'))

    mkdir_p(world.host(empty))
    var failing = FaultFs.failing_at(world.root(), 1, world.log)
    var failed = False
    try:
        failing.remove_dir(empty)
    except:
        failed = True
    assert_true(failed, "the first write fails")
    assert_true(there(world.host(empty)))
    assert_equal(len(world.log.events()), 1)


def test_fault_fs_fails_the_nth_write_and_every_later_one() raises:
    """Proves with the third write failing two writes land and are logged, the third and the fourth fail with their
    numbers, and all four are counted. Catches a failure point off by one."""
    var world = World.new(test_tmpdir(), "fakes_nth")
    var fs_ = world.failing_at(3)
    var a = "/var/lib/hostkeeper/a"
    var b = "/var/lib/hostkeeper/b"
    fs_.write(a, bytes_of("1"))
    fs_.sync_file(a)
    var third = String()
    try:
        fs_.write(b, bytes_of("2"))
    except e:
        third = String(e)
    assert_equal(third, "injected failure of write 3")
    var fourth = String()
    try:
        fs_.sync_file(a)
    except e:
        fourth = String(e)
    assert_equal(fourth, "injected failure of write 4")
    assert_equal(fs_.writes(), UInt64(4))
    assert_false(there(world.host(b)))
    expect_list(world.writes_text(), lines('Write("' + a + '")', 'SyncFile("' + a + '")'))


def test_fault_fs_does_not_log_a_write_that_failed_on_disk() raises:
    """Proves a write that fails in the underlying filesystem passes its error through, is counted and is not logged.
    Catches a write that fails on the disk being logged as done."""
    var world = World.new(test_tmpdir(), "fakes_disk_failure")
    var fs_ = FaultFs.new(world.root(), world.log)
    var kind = -1
    try:
        fs_.remove_file("/var/lib/hostkeeper/absent")
    except e:
        kind = e.kind
    assert_equal(kind, IoError.NOT_FOUND)
    assert_equal(fs_.writes(), UInt64(1))
    assert_equal(len(world.log.events()), 0)


def _read_op(fs_: FaultFs, which: Int) raises IoError:
    """One read of a `FaultFs` on the tree of `_read_world`: read (0), kind (1), read_link (2) or list (3)."""
    if which == 0:
        _ = fs_.read("/var/lib/hostkeeper/f")
    elif which == 1:
        _ = fs_.kind("/var/lib/hostkeeper/f")
    elif which == 2:
        _ = fs_.read_link("/var/lib/hostkeeper/l")
    else:
        _ = fs_.list("/var/lib/hostkeeper")


def _read_op_text(fs_: FaultFs, which: Int) -> String:
    """The text of the error of one read, empty when it passes."""
    try:
        _read_op(fs_, which)
    except e:
        return String(e)
    return String()


def _read_world(name: String) raises -> World:
    """A world with a file `f` and a link `l` in the state directory."""
    var world = World.new(test_tmpdir(), name)
    put(world.host("/var/lib/hostkeeper/f"), "x")
    symlink("f", world.host("/var/lib/hostkeeper/l"))
    return world^


def test_failing_read_once_fails_only_that_read() raises:
    """Proves for each of read, kind, read_link and list the second read fails with its number, the first and third pass, and
    `reads()` counts the three without a write. Catches a one-shot read fault that sticks or misses."""
    for which in range(4):
        var world = _read_world("fakes_read_once_" + String(which))
        var fs_ = FaultFs.new(world.root(), world.log).failing_read(2, False)
        assert_equal(fs_.reads(), UInt64(0))
        assert_equal(_read_op_text(fs_, which), "", "1st read of " + String(which))
        assert_equal(_read_op_text(fs_, which), "injected failure of read 2", "2nd read of " + String(which))
        assert_equal(_read_op_text(fs_, which), "", "3rd read of " + String(which))
        assert_equal(fs_.reads(), UInt64(3))
        assert_equal(fs_.writes(), UInt64(0))
        assert_equal(len(world.log.events()), 0)


def test_failing_read_persistent_fails_that_read_and_every_later_one() raises:
    """Proves for each read the second and every later read fail with their numbers, the first passes, and failed reads
    are counted. Catches a persistent read fault that heals."""
    for which in range(4):
        var world = _read_world("fakes_read_persistent_" + String(which))
        var fs_ = FaultFs.new(world.root(), world.log).failing_read(2, True)
        assert_equal(_read_op_text(fs_, which), "")
        for n in range(2, 5):
            assert_equal(_read_op_text(fs_, which), "injected failure of read " + String(n), String(which))
        assert_equal(fs_.reads(), UInt64(4))


def test_the_read_counter_runs_over_all_four_reads() raises:
    """Proves one count runs over read, kind, read_link and list, so the third read of a mixed sequence is the failing one
    whichever method it is, a filesystem with no fault set counts its reads and never fails, and another filesystem has its
    own count. Catches a read counter kept per method."""
    var world = _read_world("fakes_read_mixed")
    var fs_ = FaultFs.new(world.root(), world.log).failing_read(3, False)
    assert_equal(_read_op_text(fs_, 0), "")
    assert_equal(_read_op_text(fs_, 1), "")
    assert_equal(_read_op_text(fs_, 2), "injected failure of read 3")
    assert_equal(_read_op_text(fs_, 3), "")
    assert_equal(fs_.reads(), UInt64(4))

    var plain = FaultFs.new(world.root(), world.log)
    for which in range(4):
        assert_equal(_read_op_text(plain, which), "")
    assert_equal(plain.reads(), UInt64(4))
    assert_equal(world.fs.reads(), UInt64(0), "another filesystem has its own count")


def test_fake_unit_control_records_and_fails_on_request() raises:
    """Proves calls land in the shared log in order, and the failing fake records a stop and then fails it with the action
    and the reason of every call. Catches a fake that records the wrong call or fails when it should not."""
    var log = Log()
    var fine = FakeUnitControl.new(log)
    fine.daemon_reload()
    fine.stop_unit("a.service")
    expect_list(_events(log), lines("Unit(DaemonReload)", 'Unit(Stop("a.service"))'))
    log.clear()
    var failing = FakeUnitControl.failing(log)
    assert_true(_same_unit_error(_stop_err(failing, "a.service"), 'Stop("a.service")', "the fake fails every call"))
    expect_list(_events(log), lines('Unit(Stop("a.service"))'))


def test_the_fake_unit_control_can_refuse_to_stop_one_unit() raises:
    """Proves after `fail_stop` the stop of that one unit is recorded and fails, the stop of every other unit and
    `daemon-reload` pass, and a mark a test writes lands in its place among them. Catches a fake that cannot stand for a
    unit that will not stop, or that stops failing other calls."""
    var log = Log()
    var units = FakeUnitControl.new(log)
    units.fail_stop("web.service")
    units.stop_unit("api.service")
    log.push(Event.mark("hook"))
    var refused = _stop_err(units, "web.service")
    assert_true(Bool(refused))
    assert_equal(refused.value().why, "the fake fails this call")
    units.daemon_reload()
    expect_list(
        _events(log),
        lines('Unit(Stop("api.service"))', 'Mark("hook")', 'Unit(Stop("web.service"))', "Unit(DaemonReload)"),
    )


def test_the_fake_keeps_which_units_are_active() raises:
    """Proves a start makes a unit active, a stop makes it inactive, a unit never started is not active, `set_active` marks
    one active, and every call is in the log in order. Catches a fake that does not keep which units run."""
    var log = Log()
    var units = FakeUnitControl.new(log)
    assert_false(units.is_active("a.service"))
    units.start_unit("a.service")
    assert_true(units.is_active("a.service"))
    units.set_active("b.service")
    expect_list(units.active(), lines("a.service", "b.service"))
    units.stop_unit("a.service")
    assert_false(units.is_active("a.service"))
    expect_list(units.active(), lines("b.service"))
    expect_list(
        _events(log),
        lines(
            'Unit(IsActive("a.service"))',
            'Unit(Start("a.service"))',
            'Unit(IsActive("a.service"))',
            'Unit(Stop("a.service"))',
            'Unit(IsActive("a.service"))',
        ),
    )


def test_the_fake_makes_a_unit_active_after_the_asks_it_was_told() raises:
    """Proves a unit started with `active_after(unit, 2)` is not active for two asks and active from the third on, and the
    delay does not touch another unit. Catches a delay counted wrongly."""
    var units = FakeUnitControl.new(Log())
    units.active_after("slow.service", 2)
    units.start_unit("slow.service")
    units.start_unit("quick.service")
    assert_true(units.is_active("quick.service"))
    assert_false(units.is_active("slow.service"))
    assert_false(units.is_active("slow.service"))
    assert_true(units.is_active("slow.service"))
    assert_true(units.is_active("slow.service"))


def test_the_fake_fails_the_calls_it_was_told_to() raises:
    """Proves `fail_start` fails the start of that unit only and leaves it inactive, `fail_reload` fails `daemon-reload` only,
    each error naming the call, and the fake that fails every call fails a start and an is-active too. Catches a fault that
    reaches the wrong call."""
    var log = Log()
    var units = FakeUnitControl.new(log)
    units.fail_start("bad.service")
    assert_true(_same_unit_error(_start_err(units, "bad.service"), 'Start("bad.service")', "the fake fails this call"))
    assert_false(units.is_active("bad.service"))
    units.start_unit("good.service")
    units.daemon_reload()
    units.fail_reload()
    assert_true(_same_unit_error(_reload_err(units), "DaemonReload", "the fake fails this call"))
    units.stop_unit("good.service")
    expect_list(units.active(), List[String]())

    var failing = FakeUnitControl.failing(Log())
    assert_true(_same_unit_error(_start_err(failing, "a.service"), 'Start("a.service")', "the fake fails every call"))
    assert_true(
        _same_unit_error(_is_active_err(failing, "a.service"), 'IsActive("a.service")', "the fake fails every call")
    )
    expect_list(failing.active(), List[String]())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
