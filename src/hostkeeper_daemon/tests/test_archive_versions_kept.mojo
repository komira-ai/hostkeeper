# =============================================================================
# test_archive_versions_kept.mojo -- the sweep of the archive version in the cases tests/archive_versions.rs does not make: a
# `current` whose `target.json` cannot be read, a `previous` that leads into a link loop, and a service with no step record at all.
# =============================================================================
#
# crates/hostkeeper-daemon/tests/archive_versions.rs is ported whole in test_archive_versions.mojo. Its test of the `previous`
# that "is not another version" reads `previous`'s `target.json`, never `current`'s, never a `previous` whose directory cannot
# be looked at, and every service there has a step record; the Rust helpers (`has_target`, `is_dir`, `record_ended`) fold those
# faults into "not swept" and "swept" the same way, which these tests state. They assert what the code does.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import chmod, join, list_names, mkdir_p, symlink, unlink, unlink_if_there
from hostkeeper_steps.record import RECORD_FILE
from hostkeeper_placed.rig import put

from hostkeeper_daemon.archive_versions import ArchiveVersion, sweep
from hostkeeper_config.names import Version
from hostkeeper_daemon.testing_apt import APT_SERVICE, StdApt, TestDaemon, open_up, package
from hostkeeper_daemon.testing_archive import web_install
from hostkeeper_daemon.testing_assert import name, succeeded
from hostkeeper_daemon.testing_orders import d

comptime NATIVE = "2.0.0"
"""The version of `web` the host runs."""
comptime ARCHIVE = "1.0.0"
"""The archive version an earlier daemon left as `previous`."""


# An archive version of `service` as `hostkeeper-archive` staged it: no `target.json`, sealed.
def _archive_version(apt: StdApt, service: String, version: String) raises:
    var dir = join(join(apt.rig.packages_dir, service), version)
    mkdir_p(join(dir, "bin"))
    put(join(dir, "manifest.toml"), "schema = 1\n")
    put(join(dir, "bin/hook"), "#!hook\n")
    chmod(join(dir, "bin"), 0o755)
    chmod(dir, 0o755)
    apt.rig.store.seal(service, version, d())


# A host that runs `web` at `NATIVE`, installed by an order through `apt`, with the archive version `ARCHIVE` as its `previous`.
def _moved(rig_name: String) raises -> StdApt:
    var apt = StdApt.new(rig_name)
    var pin = apt.publish(package(NATIVE))
    var daemon = apt.daemon()
    assert_equal(daemon.order(web_install(NATIVE, NATIVE, pin, 1)), succeeded(), "installed through apt")
    _archive_version(apt, String(APT_SERVICE), ARCHIVE)
    _point_previous(apt, ARCHIVE)
    return apt^


# Points `previous` of `web` at `version`, in place of what it names.
def _point_previous(apt: StdApt, version: String) raises:
    var link = join(join(apt.rig.packages_dir, String(APT_SERVICE)), "previous")
    _ = unlink_if_there(link)
    symlink(version, link)


# The sweep of a daemon's start, over the pieces of its context.
def _sweep(daemon: TestDaemon) -> List[ArchiveVersion]:
    return sweep(daemon.ctx.placer(), daemon.ctx.stores, daemon.ctx.locks, daemon.ctx.dirs, daemon.ctx.alerts)


# What `web`'s package directory holds, by name.
def _names(apt: StdApt) raises -> List[String]:
    var names = list_names(join(apt.rig.packages_dir, String(APT_SERVICE)))
    for i in range(1, len(names)):
        var j = i
        while j > 0 and names[j] < names[j - 1]:
            var held = names[j].copy()
            names[j] = names[j - 1].copy()
            names[j - 1] = held^
            j -= 1
    return names^


# Proves a `current` whose `target.json` is not the JSON of an entry is not taken for a native version: nothing is swept, and the
# archive version, its seal and the link stay. Catches a sweep that deletes the `previous` of a service whose `current` it cannot read.
def test_a_current_whose_target_json_cannot_be_read_keeps_the_previous() raises:
    var apt = _moved("archive-current-unreadable")
    var daemon = apt.daemon()
    var before = _names(apt)
    var current = join(join(apt.rig.packages_dir, String(APT_SERVICE)), NATIVE)
    open_up(current)
    unlink(join(current, "target.json"))
    put(join(current, "target.json"), "{")
    assert_equal(len(_sweep(daemon)), 0, "nothing is swept")
    assert_equal(_names(apt), before, "nothing was deleted")
    _ = apt^


# Proves a `previous` whose directory cannot be looked at (a link that leads to itself) is not an archive version: nothing is swept
# and nothing is deleted. Catches a sweep that treats a directory it cannot stat as an archive version, or that stops on it.
def test_a_previous_that_leads_into_a_link_loop_is_kept() raises:
    var apt = _moved("archive-previous-loop")
    var daemon = apt.daemon()
    var service = join(apt.rig.packages_dir, String(APT_SERVICE))
    symlink("1.7.0", join(service, "1.7.0"))
    _point_previous(apt, "1.7.0")
    var before = _names(apt)
    assert_equal(len(_sweep(daemon)), 0, "nothing is swept")
    assert_equal(_names(apt), before, "nothing was deleted")
    _ = apt^


# Proves a native service with no step record at all (its record file is gone) counts as quiet: its archive `previous` is deleted,
# as when its record ended. Catches a sweep that waits for a record a service never had, which would keep the archive version
# of every service installed without an order.
def test_a_service_with_no_step_record_is_swept() raises:
    var apt = _moved("archive-no-record")
    var daemon = apt.daemon()
    var store = daemon.ctx.store(name(String(APT_SERVICE)))
    unlink(join(store.dir(), String(RECORD_FILE)))
    var swept = _sweep(daemon)
    assert_equal(len(swept), 1)
    var want = ArchiveVersion(name(String(APT_SERVICE)), Version.parse(ARCHIVE), Optional[String]())
    assert_true(swept[0] == want, "the archive version went, with no failure")
    var kept: List[String] = ["2.0.0", "2.0.0.seal", "current"]
    assert_equal(_names(apt), kept, "only the archive version went")
    _ = apt^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
