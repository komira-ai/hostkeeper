# =============================================================================
# test_serial_baseline.mojo -- the serial console baseline over a scripted `systemctl` and `update-grub` and a scratch tree.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/serial_baseline_tests.rs (26 of its 27 tests): a_fresh_host_gets_the_two_files_with_the_exact_bytes,
# a_fresh_look_runs_its_steps_in_order_and_logs_them, a_second_look_writes_nothing_and_only_shows,
# a_host_with_the_baseline_present_is_left_alone, the_state_follows_the_running_kernels_command_line,
# a_running_getty_is_restarted_only_when_its_drop_in_was_written, a_stopped_getty_is_started_and_a_disabled_one_enabled,
# a_show_without_the_keys_reads_as_disabled_and_stopped, a_failed_restart_is_owed_to_the_next_look,
# a_drop_in_systemd_has_not_read_is_reloaded_and_the_getty_restarted, update_grub_runs_when_the_menu_lacks_the_argument,
# a_look_waits_for_the_recheck_interval_and_repeats_when_the_clock_goes_back, a_drifted_grub_file_is_put_back_with_update_grub,
# a_ttyama_port_writes_the_kernel_line_alone, a_host_without_update_grub_is_unsupported_and_untouched,
# an_unsupported_service_manager_runs_and_writes_nothing, a_grub_file_that_is_a_directory_fails_at_grub_file,
# an_unwritable_drop_in_fails_at_getty_drop_in, an_update_grub_that_exits_1_fails_at_update_grub,
# a_menu_still_lacking_the_argument_fails_at_grub_cfg, each_systemctl_failure_names_its_step,
# an_unreadable_command_line_fails_at_cmdline, the_state_names_are_the_wire_names, the_linux_places_are_the_hosts,
# at_host_reports_only_with_a_port and openrc_and_macos_report_service_manager_unsupported.
#
# Not ported: a_poisoned_lock_does_not_stop_the_look (a spin lock cannot be poisoned by a panic in another thread, and Mojo has
# no panic to catch).
#
# Where the Mojo differs: the sim, clock, log and host are `testing_serial`'s; a test that reassigns the host's baseline holds the
# host as a `var`; `(state, detail)` pairs are asserted by `Host.expect`; the Rust test of the Linux places compares `Path`s, here
# strings. A `Result` is a typed raise.
#
# New in the Mojo port: each_command_runs_under_its_deadline, a_command_that_cannot_be_run_fails_its_step,
# a_look_that_changes_is_logged_again, an_update_grub_that_is_a_directory_is_unsupported, the_states_print_as_rust_prints_them,
# a_recorded_failure_names_its_step_in_the_text and a_menu_that_cannot_be_written_fails_at_grub_cfg.
# =============================================================================

from libc.path_calls import FileKind
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.serial_console import GETTY_DROP_IN, GRUB_CONSOLE_FILE, SerialConsole
from hostkeeper_steps._sys import geteuid, lstat, mkdir_p, read_text, unlink

from hostkeeper_daemon_health.link_seam import SerialConsoleReport
from hostkeeper_daemon_health.platform_kind import PlatformKind
from hostkeeper_daemon_health.serial_baseline import (
    RECHECK_SECS,
    BaselinePaths,
    BaselineState,
    BaselineTools,
    Failed,
    at_host,
)
from hostkeeper_daemon_health.serial_baseline_files import parent_of
from hostkeeper_daemon_health.testing_serial import (
    UNIT,
    Host,
    RecordingLog,
    SettableClock,
    assert_lines,
    show,
    write_text,
)


def _from(lines: List[String], at: Int) -> List[String]:
    """The lines from the place `at` on."""
    var out = List[String]()
    for i in range(at, len(lines)):
        out.append(lines[i])
    return out^


def _has(lines: List[String], text: String) -> Bool:
    for line in lines:
        if line == text:
            return True
    return False


def _exists(path: String) raises -> Bool:
    return Bool(lstat(path))


def _inode(path: String) raises -> Int:
    return lstat(path).value().inode


def _old_drop_in(host: Host) raises:
    """The drop-in of a host in place, holding an older text."""
    write_text(host.paths.getty_drop_in, "old\n")


# Proves a fresh host gets both files with exactly the bytes the config crate defines, mode 0644, and is `applied` when the running
# kernel's console is already on the port. Catches a file written with other bytes or another mode or owner.
def test_a_fresh_host_gets_the_two_files_with_the_exact_bytes() raises:
    var host = Host("serial-fresh", "ttyS1")
    host.expect(1000, "applied", "")
    var grub = read_text(host.paths.grub_file)
    assert_equal(grub, host.port.grub_defaults())
    assert_equal(
        grub,
        'GRUB_CMDLINE_LINUX="$GRUB_CMDLINE_LINUX console=tty0 console=ttyS1,115200n8"\n'
        'GRUB_TERMINAL="console serial"\n'
        'GRUB_SERIAL_COMMAND="serial --unit=1 --speed=115200"\n',
    )
    assert_equal(read_text(host.paths.getty_drop_in), String(GETTY_DROP_IN))
    var paths = List[String]()
    paths.append(host.paths.grub_file)
    paths.append(host.paths.getty_drop_in)
    for path in paths:
        var meta = lstat(path).value()
        assert_equal(meta.mode & 0o7777, 0o644)
        assert_equal(meta.uid, geteuid())
    host.done()


# Proves one full fresh look runs update-grub, reloads, enables and starts in that order, and logs exactly those steps and the
# state. Catches a step out of order or left out, or a log line that names another file.
def test_a_fresh_look_runs_its_steps_in_order_and_logs_them() raises:
    var host = Host("serial-order", "ttyS1")
    host.expect(1000, "applied", "")
    var expected = List[String]()
    expected.append("update-grub")
    expected.append(show())
    expected.append("systemctl daemon-reload")
    expected.append(String("systemctl enable ", UNIT))
    expected.append(String("systemctl start ", UNIT))
    assert_lines(host.lines(), expected, "the runs")
    var logged = List[String]()
    logged.append(String("serial_console ttyS1: wrote ", host.paths.grub_file))
    logged.append("serial_console ttyS1: ran update-grub")
    logged.append(String("serial_console ttyS1: wrote ", host.paths.getty_drop_in))
    logged.append(String("serial_console ttyS1: enabled ", UNIT))
    logged.append(String("serial_console ttyS1: started ", UNIT))
    logged.append("serial_console ttyS1: applied")
    assert_lines(host.log.lines(), logged, "the log")
    host.done()


# Proves a second look after the recheck interval rewrites nothing (the files keep their inodes), runs only the read-only
# `systemctl show`, and logs nothing new for an unchanged state. Catches a rewrite on every look.
def test_a_second_look_writes_nothing_and_only_shows() raises:
    var host = Host("serial-idempotent", "ttyS1")
    host.expect(1000, "applied", "")
    var grub = _inode(host.paths.grub_file)
    var drop_in = _inode(host.paths.getty_drop_in)
    var runs = len(host.lines())
    var logged = host.log.lines()
    host.expect(1000 + RECHECK_SECS, "applied", "")
    assert_equal(_inode(host.paths.grub_file), grub)
    assert_equal(_inode(host.paths.getty_drop_in), drop_in)
    var shown = List[String]()
    shown.append(show())
    assert_lines(_from(host.lines(), runs), shown, "the runs of the second look")
    assert_lines(host.log.lines(), logged, "the log")
    host.done()


# Proves a host whose baseline is already present is left alone: no write, no update-grub, no daemon-reload, enable, start or
# restart; one `systemctl show` only. Catches a look that touches a host in order.
def test_a_host_with_the_baseline_present_is_left_alone() raises:
    var host = Host("serial-present", "ttyS1")
    host.in_place()
    var inode = _inode(host.paths.grub_file)
    host.expect(5, "applied", "")
    var shown = List[String]()
    shown.append(show())
    assert_lines(host.lines(), shown, "the runs")
    assert_equal(_inode(host.paths.grub_file), inode)
    var logged = List[String]()
    logged.append("serial_console ttyS1: applied")
    assert_lines(host.log.lines(), logged, "the log")
    assert_false(_has(host.log.lines(), "serial_console ttyS1: ran update-grub"), "no update-grub")
    host.done()


# Proves the state is `reboot_pending` while the running kernel's command line lacks the port's argument, and `applied` once it
# holds it. Catches a state taken from the files alone.
def test_the_state_follows_the_running_kernels_command_line() raises:
    var host = Host("serial-cmdline", "ttyS1")
    write_text(host.paths.cmdline, "BOOT_IMAGE=/vmlinuz ro console=tty0\n")
    host.expect(0, "reboot_pending", "")
    write_text(host.paths.cmdline, "ro console=ttyS1,115200n8\n")
    host.expect(RECHECK_SECS, "applied", "")
    assert_equal(host.log.lines()[len(host.log.lines()) - 1], "serial_console ttyS1: applied")
    host.done()


# Proves a running getty is restarted when its drop-in was written, and left running when it was not. Catches a getty left on its
# old command after its drop-in changed.
def test_a_running_getty_is_restarted_only_when_its_drop_in_was_written() raises:
    var host = Host("serial-restart", "ttyS1")
    host.in_place()
    _old_drop_in(host)
    host.expect(0, "applied", "")
    var expected = List[String]()
    expected.append(show())
    expected.append("systemctl daemon-reload")
    expected.append(String("systemctl restart ", UNIT))
    assert_lines(host.lines(), expected, "the runs")
    assert_true(_has(host.log.lines(), String("serial_console ttyS1: restarted ", UNIT)), "the restart is logged")
    host.done()


# Proves a stopped getty is started and a disabled one enabled when nothing was written. Catches a getty left disabled or stopped.
def test_a_stopped_getty_is_started_and_a_disabled_one_enabled() raises:
    var host = Host("serial-start", "ttyS1")
    host.in_place()
    host.sim.set_active(False)
    host.sim.set_enabled(False)
    host.expect(0, "applied", "")
    var expected = List[String]()
    expected.append(show())
    expected.append(String("systemctl enable ", UNIT))
    expected.append(String("systemctl start ", UNIT))
    assert_lines(host.lines(), expected, "the runs")
    host.done()


# Proves a show that prints nothing reads as disabled and stopped, so the getty is enabled and started. Catches a show without its
# keys read as an enabled, running getty.
def test_a_show_without_the_keys_reads_as_disabled_and_stopped() raises:
    var host = Host("serial-blank", "ttyS1")
    host.in_place()
    host.sim.fail("blank-show")
    host.expect(0, "applied", "")
    var expected = List[String]()
    expected.append(show())
    expected.append(String("systemctl enable ", UNIT))
    expected.append(String("systemctl start ", UNIT))
    assert_lines(host.lines(), expected, "the runs")
    host.done()


# Proves a restart that failed is owed to the next look: the drop-in is not written again, yet the running getty is restarted
# then, and the look is applied only after it. Catches a getty left on the stock command (and a port that falls to 9600 baud)
# after a failed restart, reported applied because the second look found its drop-in in place.
def test_a_failed_restart_is_owed_to_the_next_look() raises:
    var host = Host("serial-owed-restart", "ttyS1")
    host.in_place()
    _old_drop_in(host)
    host.sim.fail("restart")
    host.expect(0, "failed", "getty_start")
    host.sim.fail("")
    host.expect(RECHECK_SECS, "applied", "")
    var second = List[String]()
    second.append(show())
    second.append(String("systemctl restart ", UNIT))
    assert_lines(_from(host.lines(), 3), second, "the runs of the second look")
    host.expect(2 * RECHECK_SECS, "applied", "")
    var third = List[String]()
    third.append(show())
    assert_lines(_from(host.lines(), 5), third, "the runs of the third look")
    host.done()


# Proves a drop-in systemd has not read (`NeedDaemonReload=yes`: its reload failed, or the daemon stopped between the write and the
# reload) is read and the running getty restarted, although the drop-in holds the baseline's bytes and is not written again.
# Catches a getty still on its old command after a failed daemon-reload or a daemon restart, reported applied.
def test_a_drop_in_systemd_has_not_read_is_reloaded_and_the_getty_restarted() raises:
    var host = Host("serial-owed-reload", "ttyS1")
    host.in_place()
    _old_drop_in(host)
    host.sim.fail("daemon-reload")
    host.expect(0, "failed", "daemon_reload")
    host.sim.fail("")
    host.sim.set_stale(True)
    var fresh = host.rebuilt()
    var report = fresh.report()
    assert_true(Bool(report), "a report")
    assert_equal(report.value().state, "applied")
    assert_equal(report.value().detail, "")
    var expected = List[String]()
    expected.append(show())
    expected.append("systemctl daemon-reload")
    expected.append(String("systemctl restart ", UNIT))
    assert_lines(_from(host.lines(), 2), expected, "the runs of the fresh baseline")
    assert_false(host.sim.is_stale(), "the reload was run")
    host.done()


# Proves update-grub runs when the menu lacks the argument although the GRUB file is unchanged (a repair), and not otherwise.
# Catches a menu never regenerated after it lost the argument.
def test_update_grub_runs_when_the_menu_lacks_the_argument() raises:
    var host = Host("serial-repair", "ttyS1")
    host.in_place()
    write_text(host.paths.grub_cfg, "linux /vmlinuz console=ttyS10,115200n8\n")
    host.expect(0, "applied", "")
    var expected = List[String]()
    expected.append("update-grub")
    expected.append(show())
    assert_lines(host.lines(), expected, "the runs")
    assert_true(_has(host.log.lines(), "serial_console ttyS1: ran update-grub"), "update-grub is logged")
    host.done()


# Proves a look is not repeated before the recheck interval, and is repeated when the clock goes back. Catches a look on every
# heartbeat, or none after a clock set back.
def test_a_look_waits_for_the_recheck_interval_and_repeats_when_the_clock_goes_back() raises:
    var host = Host("serial-clock", "ttyS1")
    host.in_place()
    host.look(1000)
    assert_equal(len(host.lines()), 1)
    host.look(1000 + RECHECK_SECS - 1)
    assert_equal(len(host.lines()), 1)
    host.look(1000 + RECHECK_SECS)
    assert_equal(len(host.lines()), 2)
    host.look(500)
    assert_equal(len(host.lines()), 3)
    host.done()


# Proves a GRUB file edited away is put back at the next due look, with update-grub. Catches a drifted file left as the
# operator's edit overrode it.
def test_a_drifted_grub_file_is_put_back_with_update_grub() raises:
    var host = Host("serial-drift", "ttyS1")
    host.in_place()
    host.look(0)
    write_text(host.paths.grub_file, "GRUB_TIMEOUT=0\n")
    host.expect(RECHECK_SECS, "applied", "")
    assert_equal(read_text(host.paths.grub_file), host.port.grub_defaults())
    assert_true(_has(host.lines(), "update-grub"), "update-grub ran")
    host.done()


# Proves a `ttyAMA0` port gets the kernel line alone, with no GRUB terminal. Catches a serial unit written for a port that has none.
def test_a_ttyama_port_writes_the_kernel_line_alone() raises:
    var host = Host("serial-ama", "ttyAMA0")
    write_text(host.paths.grub_cfg, "linux /vmlinuz console=ttyAMA0,115200n8\n")
    host.expect(0, "applied", "")
    assert_equal(
        read_text(host.paths.grub_file),
        'GRUB_CMDLINE_LINUX="$GRUB_CMDLINE_LINUX console=tty0 console=ttyAMA0,115200n8"\n',
    )
    host.done()


# Proves a host with no `update-grub` is `unsupported` (`update_grub`) and nothing is written or run. Catches a host without GRUB's
# generator given files it cannot use.
def test_a_host_without_update_grub_is_unsupported_and_untouched() raises:
    var host = Host("serial-no-grub", "ttyS1")
    unlink(host.tools.update_grub)
    host.baseline = host.rebuilt()
    host.expect(0, "unsupported", "update_grub")
    assert_equal(len(host.lines()), 0)
    assert_false(_exists(host.paths.grub_file), "no grub file")
    assert_false(_exists(host.paths.getty_drop_in), "no drop-in")
    var logged = List[String]()
    logged.append("serial_console ttyS1: unsupported (update_grub)")
    assert_lines(host.log.lines(), logged, "the log")
    host.done()


# Proves a host marked unsupported for its service manager runs nothing and writes nothing. Catches a baseline written under
# OpenRC.
def test_an_unsupported_service_manager_runs_and_writes_nothing() raises:
    var host = Host("serial-manager", "ttyS1")
    host.baseline = host.rebuilt().unsupported("service_manager")
    host.expect(0, "unsupported", "service_manager")
    assert_equal(len(host.lines()), 0)
    assert_false(_exists(host.paths.grub_file), "no grub file")
    host.done()


# Proves a GRUB file path that is a directory fails the look at `grub_file`, logged as an error once however many looks repeat it.
# Catches a failure that is logged on every heartbeat, or one that goes unreported.
def test_a_grub_file_that_is_a_directory_fails_at_grub_file() raises:
    var host = Host("serial-grub-dir", "ttyS1")
    mkdir_p(host.paths.grub_file)
    host.expect(0, "failed", "grub_file")
    host.expect(RECHECK_SECS, "failed", "grub_file")
    var logged = List[String]()
    logged.append("error: serial_console ttyS1: failed (grub_file)")
    assert_lines(host.log.lines(), logged, "the log")
    host.done()


# Proves a getty drop-in that cannot be written (its directory's parent is a file) fails at `getty_drop_in`. Catches a write
# failure that goes unreported.
def test_an_unwritable_drop_in_fails_at_getty_drop_in() raises:
    var host = Host("serial-dropin", "ttyS1")
    var parent = parent_of(host.paths.getty_drop_in)
    mkdir_p(parent_of(parent))
    write_text(parent, "")
    host.expect(0, "failed", "getty_drop_in")
    host.done()


# Proves a failing update-grub fails the look at `update_grub`. Catches a failed generator read as a success.
def test_an_update_grub_that_exits_1_fails_at_update_grub() raises:
    var host = Host("serial-grub-fails", "ttyS1")
    host.sim.fail("update-grub")
    host.expect(0, "failed", "update_grub")
    host.done()


# Proves a menu that still lacks the argument after update-grub fails the look at `grub_cfg`. Catches a baseline reported in place
# on a menu that does not hold the console.
def test_a_menu_still_lacking_the_argument_fails_at_grub_cfg() raises:
    var host = Host("serial-menu", "ttyS1")
    host.sim.set_menu_made(False)
    host.expect(0, "failed", "grub_cfg")
    host.done()


# Proves each systemctl failure names its step: daemon-reload, show, enable, start and restart. Catches two steps that report
# under one name.
def test_each_systemctl_failure_names_its_step() raises:
    var words: List[String] = ["daemon-reload", "show", "enable", "start"]
    var details: List[String] = ["daemon_reload", "getty", "getty_enable", "getty_start"]
    for i in range(len(words)):
        var host = Host(String("serial-fail-", words[i]), "ttyS1")
        host.sim.fail(words[i])
        host.expect(0, "failed", details[i])
    var host = Host("serial-fail-restart", "ttyS1")
    host.in_place()
    _old_drop_in(host)
    host.sim.fail("restart")
    host.expect(0, "failed", "getty_start")
    host.done()


# Proves an unreadable command line fails the look at `cmdline`. Catches a missing command line read as `reboot_pending`.
def test_an_unreadable_command_line_fails_at_cmdline() raises:
    var host = Host("serial-no-cmdline", "ttyS1")
    unlink(host.paths.cmdline)
    host.expect(0, "failed", "cmdline")
    host.done()


# Proves the state names are the closed set of the wire. Catches a renamed state, which the coordinator would not know.
def test_the_state_names_are_the_wire_names() raises:
    assert_equal(BaselineState.APPLIED.as_str(), "applied")
    assert_equal(BaselineState.REBOOT_PENDING.as_str(), "reboot_pending")
    assert_equal(BaselineState.FAILED.as_str(), "failed")
    assert_equal(BaselineState.UNSUPPORTED.as_str(), "unsupported")


# Proves the Linux places and tools are the host's real ones. Catches a place that moved off the file the seed writes.
def test_the_linux_places_are_the_hosts() raises:
    var port = SerialConsole.parse("ttyS1")
    var paths = BaselinePaths.linux(port)
    assert_equal(paths.grub_file, String(GRUB_CONSOLE_FILE))
    assert_equal(paths.getty_drop_in, port.getty_drop_in_path())
    assert_equal(paths.grub_cfg, "/boot/grub/grub.cfg")
    assert_equal(paths.cmdline, "/proc/cmdline")
    var tools = BaselineTools.linux()
    assert_equal(tools.systemctl, "/usr/bin/systemctl")
    assert_equal(tools.update_grub, "/usr/sbin/update-grub")


# Proves `at_host` gives no source without a port, and a source for each platform with one. Catches a source made for a host whose
# config names no port.
def test_at_host_reports_only_with_a_port() raises:
    var clock = SettableClock()
    var log = RecordingLog()
    var port = SerialConsole.parse("ttyS1")
    var kinds: List[PlatformKind] = [PlatformKind.LINUX, PlatformKind.OPENRC, PlatformKind.MACOS]
    for kind in kinds:
        assert_false(Bool(at_host(kind, Optional[SerialConsole](), clock, log)), "no port, no source")
        assert_true(Bool(at_host(kind, Optional[SerialConsole](port.copy()), clock, log)), "a port, a source")


# Proves under OpenRC and on a Mac the report is `unsupported` (`service_manager`), through the baseline `at_host` builds with the
# unsupported mark. Catches a serial baseline attempted where there is no `serial-getty@` unit.
def test_openrc_and_macos_report_service_manager_unsupported() raises:
    var host = Host("serial-openrc", "ttyS1")
    var kinds: List[PlatformKind] = [PlatformKind.OPENRC, PlatformKind.MACOS]
    for kind in kinds:
        var source = at_host(kind, Optional[SerialConsole](host.port.copy()), host.clock, host.log)
        assert_true(Bool(source), "a source")
        var report = source.value().report()
        assert_true(Bool(report), "a report")
        assert_equal(report.value().copy(), SerialConsoleReport("ttyS1", "unsupported", "service_manager"))
    host.done()


# Proves each command is run under its own deadline: update-grub 40 seconds and every systemctl 20, in milliseconds. Catches a
# deadline given in seconds, or one command run under another's.
def test_each_command_runs_under_its_deadline() raises:
    var host = Host("serial-deadlines", "ttyS1")
    host.expect(0, "applied", "")
    var seen = host.sim.deadlines()
    assert_equal(len(seen), 5)
    assert_equal(seen[0], UInt64(40_000))
    for i in range(1, 5):
        assert_equal(seen[i], UInt64(20_000))
    host.done()


# Proves a command that cannot be run at all (not one that exits non-zero) fails the same step. Catches a run error that escapes the
# look instead of ending it `failed`.
def test_a_command_that_cannot_be_run_fails_its_step() raises:
    var host = Host("serial-run-error", "ttyS1")
    host.sim.fail_run("update-grub")
    host.expect(0, "failed", "update_grub")
    host.sim.fail_run("show")
    host.expect(RECHECK_SECS, "failed", "getty")
    host.done()


# Proves a look whose outcome changed is logged again, an error with the `error: ` mark, and the recovery plainly. Catches a state
# change that goes unlogged after a failure was logged once.
def test_a_look_that_changes_is_logged_again() raises:
    var host = Host("serial-changes", "ttyS1")
    host.sim.fail("update-grub")
    host.expect(0, "failed", "update_grub")
    host.sim.fail("")
    host.expect(RECHECK_SECS, "applied", "")
    var lines = host.log.lines()
    assert_true(_has(lines, "error: serial_console ttyS1: failed (update_grub)"), "the failure")
    assert_equal(lines[len(lines) - 1], "serial_console ttyS1: applied")
    host.done()


# Proves an `update-grub` that is a directory is no generator: the host is `unsupported`. Catches `exists` where `is_file` is meant.
def test_an_update_grub_that_is_a_directory_is_unsupported() raises:
    var host = Host("serial-grub-is-dir", "ttyS1")
    unlink(host.tools.update_grub)
    mkdir_p(host.tools.update_grub)
    assert_true(lstat(host.tools.update_grub).value().kind == FileKind.DIRECTORY, "a directory")
    host.expect(0, "unsupported", "update_grub")
    assert_equal(len(host.lines()), 0)
    host.done()


# Proves a menu `update-grub` cannot write (a directory is at its path) leaves the look failed at `grub_cfg`, and that the sim notes
# the failed write among its runs. Catches a menu left unread that is reported as made.
def test_a_menu_that_cannot_be_written_fails_at_grub_cfg() raises:
    var host = Host("serial-menu-dir", "ttyS1")
    mkdir_p(host.paths.grub_cfg)
    host.expect(0, "failed", "grub_cfg")
    var runs = host.lines()
    assert_equal(len(runs), 2)
    assert_equal(runs[0], "update-grub")
    assert_true(runs[1].startswith("the menu was not written: "), "the failed write is noted")
    host.done()


# Proves the states and a failure print as Rust prints them: the state's case name, the failure's step. Catches a text that
# changes what a log or a test reads.
def test_the_states_print_as_rust_prints_them() raises:
    assert_equal(String(BaselineState.APPLIED), "Applied")
    assert_equal(String(BaselineState.REBOOT_PENDING), "RebootPending")
    assert_equal(String(BaselineState.FAILED), "Failed")
    assert_equal(String(BaselineState.UNSUPPORTED), "Unsupported")
    assert_true(BaselineState.FAILED != BaselineState.APPLIED, "the states differ")


# Proves a recorded failure's text is its step, as the look's detail is. Catches a failure that prints another text.
def test_a_recorded_failure_names_its_step_in_the_text() raises:
    assert_equal(String(Failed("cmdline")), "cmdline")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
