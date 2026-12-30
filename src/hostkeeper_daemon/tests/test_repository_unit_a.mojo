# =============================================================================
# test_repository_unit_a.mojo -- the repository installer's ports in the daemon that need no daemon: the ports' directories, the
# lock wait's pause on the daemon's clock and its log line, the `installed` records kept in `placed.json`, the backend of an entry,
# and how a failure of the installer becomes a verdict, a step exit or a switch error.
# =============================================================================
#
# The port of the first nineteen tests of crates/hostkeeper-daemon/src/repository_tests.rs:
# the_ports_put_the_work_directory_and_lock_beside_the_packages_directory,
# a_packages_directory_without_a_parent_keeps_its_work_inside_itself,
# the_lock_wait_pauses_on_the_daemons_clock_and_is_said_in_the_log, a_saved_record_loads_back_and_a_missing_one_is_none,
# saving_again_replaces_the_record, a_save_keeps_every_other_entry_and_the_tombstones, an_entry_that_names_no_package_is_no_record,
# saving_fills_an_entry_that_named_no_package, clear_drops_one_entry_and_keeps_the_rest,
# the_holder_is_another_service_that_records_the_package, a_corrupt_placed_json_is_a_record_error_everywhere,
# an_unreadable_placed_json_is_a_record_error, a_failed_write_or_a_held_lock_is_a_record_error,
# a_missing_state_directory_is_a_record_error, only_an_apt_entry_has_a_backend,
# a_failure_before_the_runner_is_a_failed_or_deferred_verdict, every_reason_gives_its_token_and_only_the_deferrable_ones_defer,
# a_failure_in_the_switch_ends_the_step_with_exit_1_or_75 and only_a_failure_of_the_hosts_files_is_retried_by_the_switch.
# The rest of the file is test_repository_unit_b.
#
# Not ported: the_repaired_drift_is_taken_after_a_panic_poisoned_the_map (in the second file's header): a Mojo thread cannot
# unwind, so a map is never poisoned.
#
# The ports of the Rust `Repositories::default()` are `Repositories()`; the lock's path is read from the lock itself (`InstallerLock`
# keeps it in `_path`). A saved `placed.json` is read back as canonical JSON text, `member` of the host (a string with its quotes).
# =============================================================================

from hostkeeper_hook import Class, Phase, Verdict
from hostkeeper_install.repository_config import Repositories
from hostkeeper_install.repository_outcome import Failure, Outcome, Reason
from hostkeeper_install.repository_record import PackageRecord
from hostkeeper_install.repository_tools import LockWait, Tool
from hostkeeper_install.version_fs import Owner
from hostkeeper_placed.fakes import FaultFs, Log
from hostkeeper_placed.rig import canonical_json, there
from hostkeeper_release.installer import Installer
from hostkeeper_steps._sys import read_text
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.switch import SwitchError
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.alerts import AlertSink
from hostkeeper_daemon.own_package_rules import DEFER_SECS
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.repository_ports import ClockPause, RepositoryPorts
from hostkeeper_daemon.repository_verdict import backend_of_entry, exit_of, finished, switch_error
from hostkeeper_daemon.testing_assert import lines, name
from hostkeeper_daemon.testing_clock import TestClock
from hostkeeper_daemon.testing_repository_unit import (
    Host,
    clear_error,
    entry,
    holder_error,
    load_error,
    record,
    records_on,
    save_error,
    write_placed,
)
from hostkeeper_daemon_health.testing_scratch import Scratch


def strs(*items: String) -> List[String]:
    """The strings, as a list."""
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i].copy())
    return out^


# `found` is the record of `version` (the pending one the fixture writes).
def _assert_record(found: Optional[PackageRecord], want: PackageRecord) raises:
    assert_true(Bool(found), "a record")
    assert_true(found.value() == want, "the record read is the record written")


# Proves the work directory and the lock sit beside the packages directory, and the packages directory, host root and owner are
# the ones given. Catches a work directory or lock made somewhere other than beside the packages directory.
def test_the_ports_put_the_work_directory_and_lock_beside_the_packages_directory() raises:
    var ports = RepositoryPorts("/var/lib/hostkeeper/packages", "/", Repositories(), Owner.root())
    assert_equal(ports.packages_dir, "/var/lib/hostkeeper/packages")
    assert_equal(ports.dirs.root, "/")
    assert_equal(ports.dirs.work, "/var/lib/hostkeeper/apt")
    assert_equal(ports.dirs.mirror, "/var/lib/hostkeeper/mirror")
    assert_false(Bool(ports.mirror))
    assert_equal(ports.lock._path, "/var/lib/hostkeeper/installer.lock")


# Proves a packages directory with no parent (the root) puts them inside itself rather than failing. Catches a root packages
# directory that has no work directory or lock.
def test_a_packages_directory_without_a_parent_keeps_its_work_inside_itself() raises:
    var ports = RepositoryPorts("/", "/", Repositories(), Owner.root())
    assert_equal(ports.dirs.work, "/apt")
    assert_equal(ports.dirs.mirror, "/mirror")
    assert_equal(ports.lock._path, "/installer.lock")


# Proves the wait for the package manager's lock pauses on the daemon's clock, of the seconds asked, and says each report in the
# daemon's log as a `lock_wait` warning naming the service, the tool, the seconds waited and the bound, and the tool's last line,
# whole. Catches a pause that sleeps on the real clock, and a report that is cut or that waits.
def test_the_lock_wait_pauses_on_the_daemons_clock_and_is_said_in_the_log() raises:
    var clock = TestClock.new()
    var said = Notes()
    var pause = ClockPause[TestClock, AlertSink](clock.copy(), AlertSink.into(said), "tierstore")
    pause.pause(7)
    pause.pause(5)
    assert_equal(clock.mono_secs(), 1012)
    pause.lock_wait(
        LockWait(
            Tool.DPKG,
            30,
            300,
            "dpkg: error: dpkg frontend lock was locked by another process with pid 2058171",
        )
    )
    assert_equal(
        lines(said),
        strs(
            "hostkeeper daemon: level=warn alert=lock_wait service=tierstore tool=dpkg waited_secs=30 bound_secs=300: dpkg: error:"
            " dpkg frontend lock was locked by another process with pid 2058171"
        ),
    )
    assert_equal(clock.mono_secs(), 1012, "a report waits for nothing")


# Proves an unwritten host has no record of a service, and a saved record reads back whole. Catches a record that is lost or
# changed on its way through `placed.json`.
def test_a_saved_record_loads_back_and_a_missing_one_is_none() raises:
    var host = Host("repo-roundtrip")
    assert_false(Bool(host.records.load(name("web"))))
    host.records.save(name("web"), record("1.0.0-1"))
    _assert_record(host.records.load(name("web")), record("1.0.0-1"))
    assert_false(Bool(host.records.load(name("api"))))
    assert_equal(host.member("installed", "web", "installer"), '"apt"')


# Proves saving over a record replaces its fields, and clears `pending` when the new record is not pending. Catches a save that
# merges with the old record.
def test_saving_again_replaces_the_record() raises:
    var host = Host("repo-resave")
    host.records.save(name("web"), record("1.0.0-1"))
    var settled = record("2.0.0-1")
    settled.pending = False
    settled.links = List[String]()
    host.records.save(name("web"), settled)
    _assert_record(host.records.load(name("web")), settled)


# Proves a save keeps the other services' entries, the tombstones, the placed paths and keys it does not know. Catches a save that
# rewrites the file from the one service's record.
def test_a_save_keeps_every_other_entry_and_the_tombstones() raises:
    var host = Host("repo-keeps")
    write_placed(
        host,
        """{
  "schema": 1,
  "paths": {},
  "uninstalling": {"gone": {"hook_done": true}},
  "installed": {"api": {"installer": "apt", "package": "api-pkg", "version": "3", "repository": "main"}},
  "newer_key": 5
}""",
    )
    host.records.save(name("web"), record("1.0.0-1"))
    assert_equal(host.member("uninstalling", "gone", "hook_done"), "true")
    assert_equal(host.member("installed", "api", "package"), '"api-pkg"')
    assert_equal(host.member("installed", "web", "version"), '"1.0.0-1"')
    assert_equal(host.member("newer_key"), "5")


# Proves an entry that names no package (a service installed by another installer, or an apt entry not yet filled) loads as no
# record. Catches an entry with a missing field being read as a record of an empty package.
def test_an_entry_that_names_no_package_is_no_record() raises:
    var host = Host("repo-nameless")
    write_placed(
        host,
        """{"schema": 1, "installed": {
  "web": {"installer": "apt"},
  "api": {"installer": "apt", "package": "p", "version": "1"},
  "db": {"installer": "apt", "package": "q", "repository": "main"}}}""",
    )
    assert_false(Bool(host.records.load(name("web"))))
    assert_false(Bool(host.records.load(name("api"))), "no repository")
    assert_false(Bool(host.records.load(name("db"))), "no version")


# Proves saving over an entry that named no package keeps its installer spelling and fills the rest. Catches a save that fails on,
# or drops, an entry that is not yet filled.
def test_saving_fills_an_entry_that_named_no_package() raises:
    var host = Host("repo-fill")
    write_placed(host, """{"schema": 1, "installed": {"web": {"installer": "apt"}}}""")
    host.records.save(name("web"), record("1.0.0-1"))
    _assert_record(host.records.load(name("web")), record("1.0.0-1"))


# Proves clear drops the one service's entry and leaves the others and the tombstones. Catches a clear that drops every entry, and
# one that fails on a service with no entry.
def test_clear_drops_one_entry_and_keeps_the_rest() raises:
    var host = Host("repo-clear")
    host.records.save(name("web"), record("1.0.0-1"))
    host.records.save(name("api"), record("2.0.0-1"))
    host.records.clear(name("web"))
    assert_false(Bool(host.records.load(name("web"))))
    _assert_record(host.records.load(name("api")), record("2.0.0-1"))
    host.records.clear(name("web"))


# Proves the holder of a package is another service that records it, never the service asking, and never an entry that names no
# package. Catches a service held against itself, and an unfilled entry holding a package.
def test_the_holder_is_another_service_that_records_the_package() raises:
    var host = Host("repo-holder")
    assert_false(Bool(host.records.holder("web-pkg", name("api"))))
    host.records.save(name("web"), record("1.0.0-1"))
    var held = host.records.holder("web-pkg", name("api"))
    assert_true(Bool(held), "web holds web-pkg")
    assert_equal(held.value().as_str(), "web")
    assert_false(Bool(host.records.holder("web-pkg", name("web"))), "the service itself holds nothing against itself")
    assert_false(Bool(host.records.holder("other-pkg", name("api"))))
    write_placed(host, """{"schema": 1, "installed": {"web": {"installer": "apt"}}}""")
    assert_false(Bool(host.records.holder("web-pkg", name("api"))))


# Proves a `placed.json` that is not valid, or breaks a rule of the record, is a record error from every operation, and is left as
# it was. Catches an operation that repairs, rewrites or panics on a damaged file.
def test_a_corrupt_placed_json_is_a_record_error_everywhere() raises:
    var names = strs("repo-corrupt-json", "repo-corrupt-schema", "repo-corrupt-name")
    var texts = strs(
        "{ not json",
        """{"schema": 9}""",
        """{"schema": 1, "installed": {"Bad Name": {"installer": "apt"}}}""",
    )
    for i in range(len(names)):
        var host = Host(names[i])
        write_placed(host, texts[i])
        var service = name("web")
        var errors = List[String]()
        errors.append(String(load_error(host.records, service)))
        errors.append(String(save_error(host.records, service, record("1"))))
        errors.append(String(clear_error(host.records, service)))
        errors.append(String(holder_error(host.records, "p", service)))
        for error in errors:
            assert_true(error.startswith("the installed record: "), error)
        assert_equal(read_text(host.placed()), texts[i])
        _ = host^  # the scratch directory lives until the file is read


# Proves a `placed.json` that cannot be read is a record error naming the read. Catches a failed read taken for an absent file.
def test_an_unreadable_placed_json_is_a_record_error() raises:
    var host = Host("repo-unreadable")
    var records = records_on(FaultFs.new(host.scratch.path, Log()).failing_read(1, True))
    var error = load_error(records, name("web"))
    assert_true("read" in String(error), String(error))
    _ = holder_error(records, "p", name("web"))


# Proves a write that fails is a record error and leaves no record, and a placed lock held elsewhere is a record error before
# anything is read or written. Catches a failed write leaving a partial file, and a held lock being waited for or ignored.
def test_a_failed_write_or_a_held_lock_is_a_record_error() raises:
    var host = Host("repo-write-fails")
    var records = records_on(FaultFs.failing_at(host.scratch.path, 1, Log()))
    _ = save_error(records, name("web"), record("1"))
    assert_false(there(host.placed()))
    var held = host.records.placer.lock()
    var error = save_error(host.records, name("web"), record("1"))
    assert_true("lock" in String(error), String(error))
    _ = clear_error(host.records, name("web"))
    _ = held^
    host.records.save(name("web"), record("1"))


# Proves a host with no state directory fails the write with a record error, not a crash. Catches a save that creates the state
# directory or aborts when it is missing.
def test_a_missing_state_directory_is_a_record_error() raises:
    var scratch = Scratch.new("repo-no-state")
    var records = records_on(FaultFs.new(scratch.path, Log()))
    _ = save_error(records, name("web"), record("1"))
    assert_false(Bool(records.load(name("web"))))
    _ = scratch^


# Proves `apt` has the repository backend and every other installer name, or none, has not. Catches a backend given to the
# installers of artifacts or to a name no installer has.
def test_only_an_apt_entry_has_a_backend() raises:
    var backend = backend_of_entry(entry("apt"))
    assert_true(Bool(backend), "a backend")
    assert_true(backend.value().installer() == Installer.APT)
    var others = strs("hostkeeper-archive", "macos-pkg", "oci-image", "tarball", "nonsense", "")
    for other in others:
        assert_false(Bool(backend_of_entry(entry(other))), other)


# The reply of the order that ended with `Failed` before the commit, for `class_` and the reason `token`.
def _failed_before_commit(class_: Class, token: String) -> Reply:
    return Reply.finished(Verdict.failed(Phase.BEFORE_COMMIT, class_), Optional[String](token), False)


# Proves a failure that fails the order before the commit point is `Failed` with its class and token, and one a later try may
# pass is `Deferred` for `DEFER_SECS`, never resent. The `package_scripts` reason is no longer produced by any installer; its token
# still maps, so a report from an older daemon is read as before. Catches a deferral read as a failure, and a failure that loses
# its class.
def test_a_failure_before_the_runner_is_a_failed_or_deferred_verdict() raises:
    assert_equal(
        finished(Failure(Reason.PACKAGE_SCRIPTS, "detail")),
        _failed_before_commit(Class.RELEASE, "package_scripts"),
    )
    assert_equal(
        finished(Failure(Reason.SIGNATURE, "detail")),
        _failed_before_commit(Class.ENVIRONMENT, "signature"),
    )
    assert_equal(
        finished(Failure(Reason.FETCH_FAILED, "detail")),
        Reply.finished(Verdict.deferred(Optional[UInt64](DEFER_SECS)), Optional[String]("fetch_failed"), False),
    )


# Proves every reason ends the order with its own token, and exactly the deferrable ones defer. Catches a reason whose token is
# another's, and a deferral that fails or a failure that defers.
def test_every_reason_gives_its_token_and_only_the_deferrable_ones_defer() raises:
    for reason in Reason.all():
        var reply = finished(Failure(reason, "x"))
        assert_true(reply.kind == Reply.FINISHED, "not finished")
        assert_true(Bool(reply.reason), "a reason")
        assert_equal(reply.reason.value(), reason.token())
        assert_equal(reply.verdict == Verdict.deferred(Optional[UInt64](DEFER_SECS)), reason.outcome() == Outcome.DEFERRED, reason.token())


# Proves a failed step ends with exit 1 and a line of class, reason and detail, and a deferred one with exit 75 and the retry hint
# too. Catches a deferred step ended with the failed exit, and a report that loses its detail.
def test_a_failure_in_the_switch_ends_the_step_with_exit_1_or_75() raises:
    var failed = exit_of(Failure(Reason.DPKG_ERROR, "dpkg said no"))
    assert_equal(failed.code, Optional[Int](1))
    assert_true(Bool(failed.last_line), "a line")
    assert_equal(
        canonical_json(failed.last_line.value()),
        canonical_json("""{"class": "release", "reason": "dpkg_error", "detail": "dpkg said no"}"""),
    )
    var deferred = exit_of(Failure(Reason.PACKAGE_MANAGER_BUSY, "locked"))
    assert_equal(deferred.code, Optional[Int](75))
    assert_true(Bool(deferred.last_line), "a line")
    assert_equal(
        canonical_json(deferred.last_line.value()),
        canonical_json(
            """{"class": "environment", "reason": "package_manager_busy", "detail": "locked", "retry_after_secs": """
            + String(DEFER_SECS)
            + "}"
        ),
    )


# Proves a failure of the host's files is a switch that failed and is tried again, with the failure's text, and every other kind
# of outcome ends the step with its exit. Catches a failure of the host's files that ends the step, and any other that is retried.
def test_only_a_failure_of_the_hosts_files_is_retried_by_the_switch() raises:
    var io = Failure(Reason.IO_ERROR, "disk full")
    assert_equal(switch_error(io), SwitchError.failed("io_error: disk full"))
    for reason in Reason.all():
        if reason == Reason.IO_ERROR:
            continue
        var failure = Failure(reason, "why")
        assert_equal(switch_error(failure), SwitchError.ended(exit_of(failure)), reason.token())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
