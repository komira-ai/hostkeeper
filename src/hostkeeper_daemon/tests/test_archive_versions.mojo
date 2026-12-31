# =============================================================================
# test_archive_versions.mojo -- the archive version a native service left as `previous`: at its start a daemon deletes the version
# directory, the seal and the link of a `hostkeeper-archive` version that `previous` names for a service it runs natively, and
# nothing else.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/archive_versions.rs, whole (10 tests; docs/design/packages-native.md, section 10.7):
# the_archive_previous_of_a_native_service_is_deleted_with_its_seal_and_link, a_repeat_deletes_nothing,
# a_native_previous_is_kept, a_service_not_recorded_native_is_untouched,
# an_unfinished_record_a_pending_activate_a_tombstone_or_a_held_lock_keeps_it,
# a_current_without_target_json_or_a_previous_that_is_not_another_version_is_kept,
# hostkeepers_own_service_is_swept_by_the_same_rules, a_delete_failure_is_an_alert_and_the_start_goes_on,
# a_deletion_a_crash_cut_short_is_finished_by_the_next_start and
# a_record_or_a_directory_that_cannot_be_read_is_an_alert_and_nothing_is_swept.
# Not ported: none.
#
# Changes from the Rust: `sweep` takes the narrow pieces of the context (`_sweep` gives them from a daemon); the sweep's result
# is compared one version at a time (`_expect_swept`), as `ArchiveVersion.deleted` is an `Optional[String]` (none = the Rust
# `Ok(())`); `PlacedRecord` has no way to take an installed entry out, so `_without_installed` makes the record again without
# it; the rig's scratch directory is kept (`_ = apt^`) until the daemon's last use, which Mojo would otherwise end with the rig's
# last mention; the seal an archive version has is the rig's (`Versions.seal`: the tree digest and `d()`, as `Seal::new` of the
# Rust).
# =============================================================================

from libc.path_calls import FileKind
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_placed.rig import put
from hostkeeper_placed.store import InstalledEntry, PlacedRecord, Tombstone
from hostkeeper_steps._sys import (
    chmod,
    join,
    list_names,
    lstat,
    mkdir,
    mkdir_p,
    remove_tree,
    rename,
    symlink,
    unlink,
    unlink_if_there,
)
from hostkeeper_steps.record import Loaded, PendingActivate, RECORD_FILE, State

from hostkeeper_daemon.alerts import ALERT_START, alert_line
from hostkeeper_daemon.archive_versions import ArchiveVersion, sweep
from hostkeeper_config.names import Version
from hostkeeper_daemon.locks import Holder
from hostkeeper_daemon.start import startup
from hostkeeper_daemon.testing_apt import APT_SERVICE, StdApt, TestDaemon, linked, open_up, package, recorded
from hostkeeper_daemon.testing_archive import web_install, web_update
from hostkeeper_daemon.testing_assert import alerting, lines, name, succeeded
from hostkeeper_daemon.testing_native import hk_entry, succeeded_state
from hostkeeper_daemon.testing_orders import d, own_version
from hostkeeper_daemon.testing_prune import TestPrune
from hostkeeper_daemon.testing_selfupdate import HK, put_record, record_of

comptime NATIVE = "2.0.0"
"""The version of `web` the host runs."""
comptime ARCHIVE = "1.0.0"
"""The archive version an earlier daemon left as `previous`."""


def _archive_version(apt: StdApt, service: String, version: String) raises -> String:
    """An archive version of `service` as `hostkeeper-archive` staged it: no `target.json`, its own `manifest.toml` and program,
    sealed."""
    var dir = join(join(apt.rig.packages_dir, service), version)
    mkdir_p(join(dir, "bin"))
    put(join(dir, "manifest.toml"), "schema = 1\n")
    put(join(dir, "bin/hook"), "#!hook\n")
    chmod(join(dir, "bin"), 0o755)
    chmod(dir, 0o755)
    apt.rig.store.seal(service, version, d())
    return dir^


def _previous(apt: StdApt, service: String, version: String) raises:
    """Points `previous` of `service` at `version`."""
    var link = join(join(apt.rig.packages_dir, service), "previous")
    _ = unlink_if_there(link)
    symlink(version, link)


def _moved(name: String) raises -> StdApt:
    """A host that runs `web` at `NATIVE`, installed by an order through `apt`, with the archive version `ARCHIVE` its `previous`,
    as the move left it."""
    var apt = StdApt.new(name)
    var pin = apt.publish(package(NATIVE))
    var daemon = apt.daemon()
    assert_equal(daemon.order(web_install(NATIVE, NATIVE, pin, 1)), succeeded(), "installed through apt")
    _ = _archive_version(apt, String(APT_SERVICE), ARCHIVE)
    _previous(apt, String(APT_SERVICE), ARCHIVE)
    return apt^


def _names(apt: StdApt) raises -> List[String]:
    """What `web`'s package directory holds, by name."""
    var names = list_names(join(apt.rig.packages_dir, String(APT_SERVICE)))
    for i in range(1, len(names)):
        var j = i
        while j > 0 and names[j] < names[j - 1]:
            var held = names[j].copy()
            names[j] = names[j - 1].copy()
            names[j - 1] = held^
            j -= 1
    return names^


def _is_dir(path: String) -> Bool:
    """Whether `path` is a directory (a link is not followed)."""
    try:
        var found = lstat(path)
        return Bool(found) and found.value().kind == FileKind.DIRECTORY
    except:
        return False


def _swept(version: String, deleted: Optional[String]) raises -> ArchiveVersion:
    return ArchiveVersion(name(String(APT_SERVICE)), Version.parse(version), deleted.copy())


def _sweep(daemon: TestDaemon) -> List[ArchiveVersion]:
    """The sweep of a daemon's start, over the pieces of its context."""
    return sweep(
        daemon.ctx.placer(), daemon.ctx.stores, daemon.ctx.locks, daemon.ctx.dirs, daemon.ctx.alerts
    )


def _expect_swept(got: List[ArchiveVersion], want: List[ArchiveVersion], note: String = "") raises:
    """Fails the test unless `got` is `want`, version by version."""
    assert_equal(len(got), len(want), note + ": the number of versions swept")
    for i in range(len(want)):
        assert_true(got[i] == want[i], note + ": version " + String(got[i].version) + " of " + String(got[i].service))


def _expect_nothing(got: List[ArchiveVersion], note: String = "") raises:
    """Fails the test unless nothing was swept."""
    assert_equal(len(got), 0, note + ": " + String(len(got)) + " version(s) swept")


def _one(version: String, deleted: Optional[String]) raises -> List[ArchiveVersion]:
    var out = List[ArchiveVersion]()
    out.append(_swept(version, deleted))
    return out^


def _without_installed(record: PlacedRecord, service: String) -> PlacedRecord:
    """`record` with the `installed` entry of `service` taken out and nothing else changed."""
    var out = PlacedRecord()
    out.schema = record.schema
    for each in record.tombstone_services():
        out.put_tombstone(each, record.tombstone(each).value().copy())
    for each in record.installed_services():
        if each != service:
            out.put_installed(each, record.installed_entry(each).value().copy())
    for key in record.extra_keys():
        out.set_extra(key, record.extra_value(key).value().copy())
    return out^


# Proves the start deletes the archive `previous` of a native service with its seal and link and nothing more: the link, the
# directory and the seal of the archive version are gone, the native version, its seal and `current` are as they were, the
# service stays recorded as installed by `apt`, and the start's report names the version and says the start became ready. Catches
# an archive `previous` that stays on the host, or a deletion that takes more than the archive version.
def test_the_archive_previous_of_a_native_service_is_deleted_with_its_seal_and_link() raises:
    var apt = _moved("archive-deleted")
    var before = _names(apt)
    var seal = String(ARCHIVE) + ".seal"
    var seal_there = False
    for each in before:
        if each == seal:
            seal_there = True
    assert_true(seal_there, ", ".join(before))
    var started = startup(apt.rig.settings(), apt.ports(), own_version())
    var report = started.boot_report()
    _expect_swept(report.archive_versions, _one(ARCHIVE, Optional[String]()))
    var want: List[String] = ["2.0.0", "2.0.0.seal", "current"]
    assert_equal(_names(apt), want, "only the archive version went")
    assert_equal(linked(apt, "current"), Optional[String](NATIVE))
    assert_equal(recorded(started.daemon_handle()).value().installer, "apt")
    assert_true(Bool(report.ready) and report.ready.value().ok)
    started^.end()
    _ = apt^


# Proves a second sweep finds nothing and changes nothing. Catches a second start deleting again, or failing on what the first
# deleted.
def test_a_repeat_deletes_nothing() raises:
    var apt = _moved("archive-repeat")
    var daemon = apt.daemon()
    _expect_swept(_sweep(daemon), _one(ARCHIVE, Optional[String]()))
    var after = _names(apt)
    _expect_nothing(_sweep(daemon))
    assert_equal(_names(apt), after)
    _ = apt^


# Proves a native `previous` is kept: two native versions leave `previous` where it is, with its seal. Catches a native `previous`
# deleted.
def test_a_native_previous_is_kept() raises:
    var apt = StdApt.new("archive-native-previous")
    var one = apt.publish(package("1.0.0"))
    var two = apt.publish(package(NATIVE))
    var daemon = apt.daemon()
    assert_equal(daemon.order(web_install("1.0.0", "1.0.0", one, 1)), succeeded())
    assert_equal(daemon.order(web_update(NATIVE, NATIVE, two, 2)), succeeded())
    var before = _names(apt)
    _expect_nothing(_sweep(daemon))
    assert_equal(_names(apt), before)
    assert_equal(linked(apt, "previous"), Optional[String]("1.0.0"))
    _ = apt^


# Proves a service the host does not record as native loses no version: with no `installed` entry of the service (an archive
# service, or one a record never named), nothing is deleted; and an installer that is not a native one keeps its `previous` too.
# Catches a service the host does not record as native losing a version.
def test_a_service_not_recorded_native_is_untouched() raises:
    var apt = _moved("archive-not-native")
    var daemon = apt.daemon()
    var record = apt.rig.placed_record()
    assert_true(Bool(record.installed_entry(String(APT_SERVICE))), "recorded")
    apt.rig.save_placed(_without_installed(record, String(APT_SERVICE)))
    var before = _names(apt)
    _expect_nothing(_sweep(daemon))
    assert_equal(_names(apt), before)

    var installers: List[String] = ["hostkeeper-archive", "tarball"]
    for installer in installers:
        var changed = apt.rig.placed_record()
        changed.put_installed(String(APT_SERVICE), InstalledEntry(installer))
        apt.rig.save_placed(changed)
        _expect_nothing(_sweep(daemon), installer)
        assert_equal(_names(apt), before, installer)
    _ = apt^


# Proves an archive `previous` is kept while something still depends on it: an unfinished step record, a record that cannot be
# read, an `activate` still pending, a tombstone, an install still `pending`, and an order holding the service's lock each keep it,
# and once none of them holds it is deleted. Catches an archive `previous` deleted while something still depends on it.
def test_an_unfinished_record_a_pending_activate_a_tombstone_or_a_held_lock_keeps_it() raises:
    var apt = _moved("archive-kept")
    var daemon = apt.daemon()
    var before = _names(apt)
    var store = daemon.ctx.store(name(String(APT_SERVICE)))
    var loaded = store.load()
    assert_true(loaded.kind == Loaded.CURRENT, "a record")
    var record = loaded.record.value().copy()
    var ended = record.copy()

    # An unfinished record.
    record.state = State.pending()
    store.save(record)
    _expect_nothing(_sweep(daemon), "an unfinished record")
    # One that cannot be read.
    put(join(store.dir(), String(RECORD_FILE)), "not a record")
    _expect_nothing(_sweep(daemon), "a record that cannot be read")
    # An `activate` pending, the update ended.
    var pending = ended.copy()
    pending.progress.activate = Optional[PendingActivate](PendingActivate(NATIVE, False, Optional[String]()))
    store.save(pending)
    _expect_nothing(_sweep(daemon), "an activate pending")
    store.save(ended)

    # A tombstone, then an install still pending.
    var placed = apt.rig.placed_record()
    placed.put_tombstone(String(APT_SERVICE), Tombstone())
    apt.rig.save_placed(placed)
    _expect_nothing(_sweep(daemon), "a tombstone")
    _ = placed.remove_tombstone(String(APT_SERVICE))
    var entry = placed.installed_entry(String(APT_SERVICE)).value().copy()
    entry.pending = True
    placed.put_installed(String(APT_SERVICE), entry.copy())
    apt.rig.save_placed(placed)
    _expect_nothing(_sweep(daemon), "an install still pending")
    entry.pending = False
    placed.put_installed(String(APT_SERVICE), entry^)
    apt.rig.save_placed(placed)

    # An order holding the lock.
    var held = daemon.ctx.locks.take_for(name(String(APT_SERVICE)), Holder.uninstall())
    _expect_nothing(_sweep(daemon), "a held lock")
    held^.release()
    assert_equal(_names(apt), before, "nothing was deleted")

    # Nothing holds it any more.
    _expect_swept(_sweep(daemon), _one(ARCHIVE, Optional[String]()))
    _ = apt^


# Proves a `current` that is an archive version is not swept as though the move were over: with `current` and `previous` both
# archive versions nothing is deleted, and with `previous` naming the version `current` names, or a version that is not there, or
# one whose `target.json` cannot be read, nothing is either. Catches a `current` that is an archive version swept as though the
# move were over.
def test_a_current_without_target_json_or_a_previous_that_is_not_another_version_is_kept() raises:
    var apt = _moved("archive-current-archive")
    var daemon = apt.daemon()
    var service = join(apt.rig.packages_dir, String(APT_SERVICE))
    var link = join(service, "current")
    # `current` is an archive version too.
    _ = _archive_version(apt, String(APT_SERVICE), "1.5.0")
    unlink(link)
    symlink("1.5.0", link)
    _expect_nothing(_sweep(daemon), "current is an archive version")
    # `previous` names `current`.
    unlink(link)
    symlink(NATIVE, link)
    _previous(apt, String(APT_SERVICE), NATIVE)
    _expect_nothing(_sweep(daemon), "previous names current")
    # `previous` names a version that is not there.
    _previous(apt, String(APT_SERVICE), "0.9.0")
    _expect_nothing(_sweep(daemon), "previous names a version that is not there")
    # A `previous` whose `target.json` cannot be read is not an archive version.
    _previous(apt, String(APT_SERVICE), "1.5.0")
    put(join(service, "1.5.0/target.json"), "{")
    _expect_nothing(_sweep(daemon), "a target.json that cannot be read")
    assert_true(_is_dir(join(service, "1.5.0")))
    _ = apt^


# Proves hostkeeper's own service is swept by the same rules: with its native package `current` and its record ended the archive
# `previous` goes; while the `activate` of the package waits, or while `current` is still the archive version, it stays. Catches
# hostkeeper's own service treated unlike the others, or its archive version deleted before its native one is the version that
# runs.
def test_hostkeepers_own_service_is_swept_by_the_same_rules() raises:
    var apt = StdApt.new("archive-hostkeeper")
    ref rig = apt.rig
    _ = rig.store.add_entry(HK, NATIVE, hk_entry(NATIVE, d()), False)
    rig.store.seal(HK, NATIVE, d())
    rig.store.link(HK, "current", NATIVE)
    var daemon = apt.daemon()
    var placed = rig.placed_record()
    placed.put_installed(HK, InstalledEntry("apt"))
    rig.save_placed(placed)
    _ = _archive_version(apt, HK, ARCHIVE)
    _previous(apt, HK, ARCHIVE)
    # The `activate` of its package waits: the archive version stays.
    var waiting = record_of(HK, succeeded_state())
    waiting.progress.activate = Optional[PendingActivate](PendingActivate(NATIVE, False, Optional[String]()))
    put_record(rig, HK, waiting)
    _expect_nothing(_sweep(daemon), "the activate waits")
    put_record(rig, HK, record_of(HK, succeeded_state()))
    # `current` is still the archive version: nothing to delete.
    var link = join(join(rig.packages_dir, HK), "current")
    unlink(link)
    symlink(ARCHIVE, link)
    _previous(apt, HK, NATIVE)
    _expect_nothing(_sweep(daemon), "current is the archive version")
    # The package is the version that runs: the archive version goes.
    unlink(link)
    symlink(NATIVE, link)
    _previous(apt, HK, ARCHIVE)
    var got = _sweep(daemon)
    var want = List[ArchiveVersion]()
    want.append(ArchiveVersion(name(HK), Version.parse(ARCHIVE), Optional[String]()))
    _expect_swept(got, want)
    _ = apt^


# Proves a failed deletion neither stops the start nor passes in silence: a seal that cannot be removed is one alert naming the
# service and the version and the result is an error, the link is already gone, and the start goes on to its readiness; a link
# that cannot be removed leaves the version untouched. Catches a failed deletion stopping the start, or passing in silence.
def test_a_delete_failure_is_an_alert_and_the_start_goes_on() raises:
    var apt = _moved("archive-delete-fails")
    # A directory where the seal is: removing it as a file fails.
    var service = join(apt.rig.packages_dir, String(APT_SERVICE))
    var seal = join(service, String(ARCHIVE) + ".seal")
    unlink(seal)
    mkdir(seal)
    var armed = alerting(apt.daemon())
    var daemon = armed[0].copy()
    var log = armed[1].copy()
    var swept_now = _sweep(daemon)
    assert_equal(len(swept_now), 1, String(len(swept_now)))
    assert_equal(String(swept_now[0].service), String(APT_SERVICE))
    assert_equal(String(swept_now[0].version), ARCHIVE)
    assert_true(Bool(swept_now[0].deleted), "the deletion failed")
    var why = swept_now[0].deleted.value()
    var want: List[String] = [
        alert_line(
            String(ALERT_START),
            "service=" + String(APT_SERVICE) + ": the archive version " + ARCHIVE + " was not deleted: " + why,
        )
    ]
    assert_equal(lines(log), want)
    assert_false(Bool(lstat(join(service, "previous"))), "the link was removed first")
    _ = apt^

    # The same, at the start: it goes on and says it is ready.
    var apt_start = _moved("archive-delete-fails-start")
    var seal_start = join(join(apt_start.rig.packages_dir, String(APT_SERVICE)), String(ARCHIVE) + ".seal")
    unlink(seal_start)
    mkdir(seal_start)
    var started = startup(apt_start.rig.settings(), apt_start.ports(), own_version())
    var report = started.boot_report()
    assert_true(Bool(report.archive_versions[0].deleted))
    assert_true(Bool(report.ready) and report.ready.value().ok)
    started^.end()
    _ = apt_start^

    # The unlink fails first when the link is not one: nothing else is touched.
    var apt_link = _moved("archive-unlink-fails")
    var service_link = join(apt_link.rig.packages_dir, String(APT_SERVICE))
    var link = join(service_link, "previous")
    unlink(link)
    symlink(ARCHIVE, link)
    chmod(service_link, 0o555)
    var daemon_link = apt_link.daemon()
    var swept_link = _sweep(daemon_link)
    chmod(service_link, 0o755)
    assert_true(len(swept_link) > 0 and Bool(swept_link[0].deleted), "the unlink failed")
    assert_true(_is_dir(join(service_link, ARCHIVE)), "the version was not touched")
    _ = apt_link^


# Proves a deletion a crash cut short is finished by the next start: after the link is gone and the tree renamed to its temporary
# name, the start's sweep of leftovers removes the renamed tree and the seal, and nothing more is deleted; after the link is gone
# with the version whole, no start deletes it, and the next confirmed switch's prune, keeping no newest others (`--keep-versions
# 0`), deletes it. Catches a deletion a crash cut short that the next start does not finish.
def test_a_deletion_a_crash_cut_short_is_finished_by_the_next_start() raises:
    var apt = _moved("archive-crash")
    var service = join(apt.rig.packages_dir, String(APT_SERVICE))
    # The crash after the rename: the link gone, the tree under its temporary name, the seal.
    unlink(join(service, "previous"))
    rename(join(service, ARCHIVE), join(service, ".stage-prune-0123456789abcdef"))
    var started = startup(apt.rig.settings(), apt.ports(), own_version())
    assert_equal(len(started.boot_report().archive_versions), 0)
    var want: List[String] = ["2.0.0", "2.0.0.seal", "current"]
    assert_equal(_names(apt), want)
    started^.end()
    _ = apt^

    # The crash before the rename: the link gone, the version whole, no start deletes it, and the next confirmed switch does.
    var early = _moved("archive-crash-early")
    var service_early = join(early.rig.packages_dir, String(APT_SERVICE))
    unlink(join(service_early, "previous"))
    var started_early = startup(early.rig.settings(), early.ports(), own_version())
    assert_equal(len(started_early.boot_report().archive_versions), 0)
    assert_true(_is_dir(join(service_early, ARCHIVE)), "a start does not look past `previous`")
    started_early^.end()
    var three = early.publish(package("3.0.0"))
    var ports = early.ports()
    ports.prune = TestPrune.layout()
    var daemon = early.rig.daemon_with(ports^).keeping_versions(0)
    assert_equal(daemon.order(web_update("3.0.0", "3.0.0", three, 2)), succeeded())
    assert_false(Bool(lstat(join(service_early, ARCHIVE))), "the prune deleted it")
    assert_false(Bool(lstat(join(service_early, String(ARCHIVE) + ".seal"))))
    _ = early^


# Proves a sweep stops at what it cannot read: a `placed.json` that cannot be read and a packages directory that cannot be listed
# are each one alert, with the text of its cause, and nothing is deleted. Catches a sweep that goes on past what it cannot read.
def test_a_record_or_a_directory_that_cannot_be_read_is_an_alert_and_nothing_is_swept() raises:
    var apt = _moved("archive-unreadable")
    var armed = alerting(apt.daemon())
    var daemon = armed[0].copy()
    var log = armed[1].copy()
    put(apt.rig.placed_record_path(), "not json")
    _expect_nothing(_sweep(daemon))
    var seen = lines(log)
    assert_equal(len(seen), 1, ", ".join(seen))
    assert_true(
        seen[0].startswith(
            alert_line(String(ALERT_START), "placed.json cannot be read, so no archive version is deleted: ")
        ),
        ", ".join(seen),
    )
    _ = apt^

    var apt_dir = _moved("archive-unlistable")
    var armed_dir = alerting(apt_dir.daemon())
    var daemon_dir = armed_dir[0].copy()
    var log_dir = armed_dir[1].copy()
    open_up(apt_dir.rig.packages_dir)
    remove_tree(apt_dir.rig.packages_dir)
    put(apt_dir.rig.packages_dir, "x")
    _expect_nothing(_sweep(daemon_dir))
    var seen_dir = lines(log_dir)
    assert_equal(len(seen_dir), 1, ", ".join(seen_dir))
    assert_true(
        seen_dir[0].startswith(
            alert_line(
                String(ALERT_START), "the package directory cannot be listed, so no archive version is deleted: "
            )
        ),
        ", ".join(seen_dir),
    )
    _ = apt_dir^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
