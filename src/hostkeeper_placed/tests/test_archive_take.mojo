# =============================================================================
# test_archive_take.mojo -- the paths an archive version placed: their removal when a native version is installed over it
# (`take_away_archive_paths`), their return (`restore_archive_links`), the record's forgetting of them
# (`forget_archive_paths`) and the units still enabled (`archive_enabled_units`).
# =============================================================================
#
# The port of crates/hostkeeper-placed/tests/archive.rs (a_dangling_unit_link_the_record_lists_is_removed_then_systemd_reloads,
# a_regular_unit_file_and_a_unit_link_that_resolves_are_removed_too,
# wants_links_and_files_go_only_when_they_are_the_archives_links, a_file_alone_and_a_path_already_gone_reload_nothing,
# a_directory_at_a_unit_path_is_left_alone, only_the_services_known_entries_are_touched,
# a_record_with_nothing_of_the_service_is_not_written, a_removal_that_fails_leaves_the_record_listing_the_path,
# a_reload_that_fails_is_an_error_after_the_removal, a_forget_whose_write_fails_keeps_the_entries,
# the_links_taken_away_are_put_back_where_the_path_is_free,
# a_restore_with_nothing_to_do_reloads_nothing_and_its_failures_are_errors, a_unit_entry_with_no_file_name_names_no_unit,
# the_archives_enabled_units_are_the_wants_links_the_host_still_holds).
#
# `PlacedRecord::archive_paths` and the methods Rust adds to `Placer` are free functions of `hostkeeper_placed.archive` taking
# the record or the placer. A record's objects are read in the byte order of their keys, as serde_json's map is: the paths
# of an archive version are listed, taken away and reported in the order of their names, whatever order the file wrote them
# in (the tests that depend on it write them in another order). No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_placed._sys import mkdir_p, read_text, symlink
from hostkeeper_placed.archive import (
    ArchiveKind,
    ArchivePath,
    PATHS_KEY,
    TakenAway,
    TakenLink,
    archive_enabled_units,
    archive_paths,
    forget_archive_paths,
    restore_archive_links,
    take_away_archive_paths,
)
from hostkeeper_placed.error import PlacedError
from hostkeeper_placed.fakes import FakeUnitControl, FaultFs
from hostkeeper_placed.placer import Placer
from hostkeeper_placed.rig import World, expect_list, json_member, lines, put, there
from hostkeeper_placed.store import PlacedRecord

comptime PLACED = "/var/lib/hostkeeper/placed.json"
comptime PACKAGES = "/var/lib/hostkeeper/packages"
comptime UNIT = "/etc/systemd/system/hostkeeper.service"
comptime WANTS = "/etc/systemd/system/multi-user.target.wants/hostkeeper.service"
comptime DEB_UNIT = "/usr/lib/systemd/system/hostkeeper.service"


def _unit_target(service: String, file: String) -> String:
    """Where the archive version of `service` linked its unit `file`."""
    return PACKAGES + "/" + service + "/current/units/" + file


def _entry(service: String, kind: String, link_target: String) -> String:
    """One entry of `paths` as the release before the native installers wrote it, as JSON text."""
    return (
        '{"service":"'
        + service
        + '","version":"0.1.240","kind":"'
        + kind
        + '","state":"placed","link_target":"'
        + link_target
        + '"}'
    )


def _paths(*members: String) -> String:
    """A `paths` object of `"path":entry` members, in the order given."""
    var out = String("{")
    for i in range(len(members)):
        if i > 0:
            out += ","
        out += members[i]
    return out + "}"


def _at(path: String, entry: String) -> String:
    """The member `"path":entry`."""
    return '"' + path + '":' + entry


def _seed(world: World, paths: String) raises:
    """Writes placed.json with `paths`, hostkeeper recorded as installed by `apt`, a tombstone and a key of another writer."""
    put(
        world.host(PLACED),
        '{"schema":1,"paths":'
        + paths
        + ',"reload_pending":false,"uninstalling":{"old":{}},'
        + '"installed":{"hostkeeper":{"installer":"apt","package":"hostkeeper"}},"newer_key":{"kept":true}}',
    )


def _on_disk(world: World) raises -> String:
    """placed.json as text."""
    return world.placed_text().value()


def _parent(path: String) -> String:
    return String(path[byte = 0 : path.rfind("/").or_else(-1)])


def _link(world: World, target: String, at: String) raises:
    """Makes a link at the host path `at` whose target is `target`, written as it is."""
    mkdir_p(world.host(_parent(at)))
    symlink(target, world.host(at))


def _file(world: World, at: String, text: String) raises:
    """Writes a regular file at the host path `at`."""
    mkdir_p(world.host(_parent(at)))
    put(world.host(at), text)


def _taken(
    removed: List[String],
    links: List[TakenLink],
    left_alone: List[String],
    units: List[String],
    reloaded: Bool,
) -> TakenAway:
    return TakenAway(removed.copy(), links.copy(), left_alone.copy(), units.copy(), reloaded)


def _one_link(path: String, target: String) -> List[TakenLink]:
    var links = List[TakenLink]()
    links.append(TakenLink(path, target))
    return links^


def _take_err(placer: Placer[FaultFs, FakeUnitControl], service: String) -> Optional[PlacedError]:
    try:
        _ = take_away_archive_paths(placer, service)
    except e:
        return Optional[PlacedError](e.copy())
    return None


def _forget_err(placer: Placer[FaultFs, FakeUnitControl], service: String) -> Optional[PlacedError]:
    try:
        _ = forget_archive_paths(placer, service)
    except e:
        return Optional[PlacedError](e.copy())
    return None


def _restore_err(placer: Placer[FaultFs, FakeUnitControl], taken: TakenAway) -> Optional[PlacedError]:
    try:
        _ = restore_archive_links(placer, taken)
    except e:
        return Optional[PlacedError](e.copy())
    return None


def _index(items: List[String], text: String) -> Int:
    for i in range(len(items)):
        if items[i] == text:
            return i
    return -1


def test_a_dangling_unit_link_the_record_lists_is_removed_then_systemd_reloads() raises:
    """Proves the archive's unit link in the unit directory is removed once `current` names the native version, systemd is
    asked to reload after the removal, the record keeps the entry until it is forgotten, and forgetting leaves `paths` empty.
    Catches the dangling link hiding the package's unit, so that systemd finds none and the daemon's own unit never loads
    again."""
    var world = World.new(test_tmpdir(), "archive_dangling_unit")
    var target = _unit_target("hostkeeper", "hostkeeper.service")
    _seed(world, _paths(_at(UNIT, _entry("hostkeeper", "unit", target))))
    _link(world, target, UNIT)
    world.log.clear()

    var taken = take_away_archive_paths(world.placer(), "hostkeeper")

    assert_true(
        taken == _taken(lines(UNIT), _one_link(UNIT, target), List[String](), lines("hostkeeper.service"), True)
    )
    assert_false(there(world.host(UNIT)))
    assert_equal(json_member(json_member(json_member(_on_disk(world), "paths"), UNIT), "kind"), '"unit"')
    var events = world.events_text()
    var removed = _index(events, 'Fs(Remove("' + UNIT + '"))')
    var reloaded = _index(events, "Unit(DaemonReload)")
    assert_true(removed >= 0 and removed < reloaded, " | ".join(events))
    expect_list(world.unit_calls_text(), lines("DaemonReload"))

    assert_true(forget_archive_paths(world.placer(), "hostkeeper"))
    assert_equal(json_member(_on_disk(world), PATHS_KEY), "{}")


def test_a_regular_unit_file_and_a_unit_link_that_resolves_are_removed_too() raises:
    """Proves a unit file of the archive's at a unit path goes whatever it is: a regular file, and a link that still
    resolves, and the units are reported in the order of the record's names though the file listed them in another. Catches
    a unit kept because it is a regular file, or because its link still resolves."""
    var world = World.new(test_tmpdir(), "archive_regular_unit")
    var live = "/etc/systemd/system/hello-a.service"
    _seed(
        world,
        _paths(
            _at(UNIT, _entry("hostkeeper", "unit", _unit_target("hostkeeper", "hostkeeper.service"))),
            _at(live, _entry("hostkeeper", "unit", _unit_target("hostkeeper", "hello-a.service"))),
        ),
    )
    _file(world, UNIT, "[Service]\n")
    _file(world, "/opt/unit/hello-a.service", "[Service]\n")
    _link(world, "/opt/unit/hello-a.service", live)

    var taken = take_away_archive_paths(world.placer(), "hostkeeper")

    expect_list(taken.removed, lines(live, UNIT))
    expect_list(taken.units, lines("hello-a.service", "hostkeeper.service"))
    assert_false(there(world.host(UNIT)))
    assert_false(there(world.host(live)))
    assert_true(there(world.host("/opt/unit/hello-a.service")))


def test_wants_links_and_files_go_only_when_they_are_the_archives_links() raises:
    """Proves the deb's own `systemctl enable` link and a conffile stay, and the archive's own links of both kinds go: a
    `WantedBy=` link to the recorded unit path, and a file link written relative into the packages directory; the links are
    reported as they were written and systemd is asked to reload. Catches the removal of a `WantedBy=` link or a file that is
    not the archive's."""
    var world = World.new(test_tmpdir(), "archive_wants_files")
    var conf_ours = "/etc/hostkeeper/archive.conf"
    var conf_theirs = "/etc/hostkeeper/hostkeeper.toml"
    var wants_other = "/etc/systemd/system/timers.target.wants/hostkeeper.service"
    _seed(
        world,
        _paths(
            _at(WANTS, _entry("hostkeeper", "wants_link", UNIT)),
            _at(wants_other, _entry("hostkeeper", "wants_link", UNIT)),
            _at(conf_ours, _entry("hostkeeper", "file", PACKAGES + "/hostkeeper/current/files/a.conf")),
            _at(conf_theirs, _entry("hostkeeper", "file", PACKAGES + "/hostkeeper/current/files/t.toml")),
        ),
    )
    # The archive's `WantedBy=` link, to the unit path it recorded.
    _link(world, UNIT, WANTS)
    # The deb's `systemctl enable` link at another `WantedBy=` path the record lists.
    _link(world, DEB_UNIT, wants_other)
    # The archive's file link, written relative, into the packages directory.
    var relative = "../../var/lib/hostkeeper/packages/hostkeeper/current/files/a.conf"
    _link(world, relative, conf_ours)
    # The package's conffile, a regular file.
    _file(world, conf_theirs, "[daemon]\n")

    var taken = take_away_archive_paths(world.placer(), "hostkeeper")

    var links = _one_link(conf_ours, relative)
    links.append(TakenLink(WANTS, UNIT))
    assert_true(taken == _taken(lines(conf_ours, WANTS), links, lines(conf_theirs, wants_other), List[String](), True))
    assert_equal(world.read_link(wants_other).value(), DEB_UNIT)
    assert_equal(read_text(world.host(conf_theirs)), "[daemon]\n")


def test_a_file_alone_and_a_path_already_gone_reload_nothing() raises:
    """Proves when only an archive file link went, systemd is not asked to reload, a unit the record lists that is already
    gone is still a unit the package has to answer to, and forgetting drops both entries. Catches a reload with no unit gone,
    and a unit already gone left out of the units to check."""
    var world = World.new(test_tmpdir(), "archive_files_only")
    var conf = "/etc/hostkeeper/archive.conf"
    var target = PACKAGES + "/hostkeeper/current/files/a.conf"
    _seed(
        world,
        _paths(
            _at(conf, _entry("hostkeeper", "file", target)),
            _at(UNIT, _entry("hostkeeper", "unit", _unit_target("hostkeeper", "hostkeeper.service"))),
        ),
    )
    _link(world, target, conf)

    var taken = take_away_archive_paths(world.placer(), "hostkeeper")

    assert_true(
        taken == _taken(lines(conf), _one_link(conf, target), List[String](), lines("hostkeeper.service"), False)
    )
    assert_equal(len(world.unit_calls_text()), 0)
    assert_true(forget_archive_paths(world.placer(), "hostkeeper"))
    assert_equal(json_member(_on_disk(world), PATHS_KEY), "{}")


def test_a_directory_at_a_unit_path_is_left_alone() raises:
    """Proves a directory at a unit path is left, and is no unit to check. Catches a directory deleted or read as the
    archive's."""
    var world = World.new(test_tmpdir(), "archive_dir_unit")
    _seed(world, _paths(_at(UNIT, _entry("hostkeeper", "unit", _unit_target("hostkeeper", "hostkeeper.service")))))
    mkdir_p(world.host(UNIT))

    var taken = take_away_archive_paths(world.placer(), "hostkeeper")

    expect_list(taken.left_alone, lines(UNIT))
    expect_list(taken.units, List[String]())
    assert_true(there(world.host(UNIT)))
    assert_equal(len(world.unit_calls_text()), 0)


def test_only_the_services_known_entries_are_touched() raises:
    """Proves the removal does not reach past the service: another service's paths, an entry of a kind this daemon does not
    know and an entry with no service stay on the disk and in the record, and every other key of the record stays as it was.
    Catches the removal or the forgetting reaching another service's or an unknown entry."""
    var world = World.new(test_tmpdir(), "archive_others")
    var web = "/etc/systemd/system/web.service"
    var odd = "/etc/systemd/system/odd.service"
    var nameless = "/etc/systemd/system/nameless.service"
    var web_entry = _entry("web", "unit", _unit_target("web", "web.service"))
    var odd_entry = _entry("hostkeeper", "socket", _unit_target("hostkeeper", "odd.service"))
    var nameless_entry = '{"kind":"unit"}'
    _seed(
        world,
        _paths(
            _at(UNIT, _entry("hostkeeper", "unit", _unit_target("hostkeeper", "hostkeeper.service"))),
            _at(web, web_entry),
            _at(odd, odd_entry),
            _at(nameless, nameless_entry),
        ),
    )
    for path in lines(UNIT, web, odd, nameless):
        _link(world, _unit_target("x", "gone.service"), path)
    var before = _on_disk(world)

    var taken = take_away_archive_paths(world.placer(), "hostkeeper")

    expect_list(taken.removed, lines(UNIT))
    assert_true(there(world.host(web)) and there(world.host(odd)) and there(world.host(nameless)))
    assert_true(forget_archive_paths(world.placer(), "hostkeeper"))
    var after = _on_disk(world)
    assert_equal(
        json_member(after, "paths"),
        '{"' + nameless + '":' + nameless_entry
        + ',"' + odd + '":' + json_member(_paths(_at(odd, odd_entry)), odd)
        + ',"' + web + '":' + json_member(_paths(_at(web, web_entry)), web) + "}",
    )
    for key in lines("installed", "uninstalling", "newer_key", "schema", "reload_pending"):
        assert_equal(json_member(after, key), json_member(before, key), key)
    var listed = archive_paths(world.record(), "web")
    assert_equal(len(listed), 1)
    assert_true(
        listed[0] == ArchivePath(web, ArchiveKind.UNIT, Optional[String](_unit_target("web", "web.service")))
    )


def test_a_record_with_nothing_of_the_service_is_not_written() raises:
    """Proves a record with no `paths` key, one whose `paths` is not a map, and one that lists none of the service's give
    nothing to take away, nothing to forget, no write and no reload. Catches a write or a reload where there is nothing to
    take away."""
    var names = lines("none", "not-a-map", "others")
    for i in range(3):
        var world = World.new(test_tmpdir(), "archive_nothing_" + names[i])
        if i == 1:
            _seed(world, '["/etc/systemd/system/x.service"]')
        elif i == 2:
            _seed(world, _paths(_at("/etc/systemd/system/web.service", _entry("web", "unit", "/x"))))
        var before = world.placed_text()
        world.log.clear()

        var taken = take_away_archive_paths(world.placer(), "hostkeeper")

        assert_true(taken == TakenAway(), names[i])
        assert_false(forget_archive_paths(world.placer(), "hostkeeper"), names[i])
        assert_equal(len(world.writes_text()), 0, names[i])
        assert_equal(len(world.unit_calls_text()), 0, names[i])
        assert_equal(String(world.placed_text().or_else("-")), String(before.or_else("-")), names[i])
    assert_equal(len(archive_paths(PlacedRecord(), "hostkeeper")), 0)


def test_a_removal_that_fails_leaves_the_record_listing_the_path() raises:
    """Proves a removal that fails is the removal's Io error naming the path, the link is still there, the record still lists
    it and no reload ran. Catches a failed removal reported as done, or the record written without the path the removal did
    not take."""
    var world = World.new(test_tmpdir(), "archive_remove_fails")
    var target = _unit_target("hostkeeper", "hostkeeper.service")
    _seed(world, _paths(_at(UNIT, _entry("hostkeeper", "unit", target))))
    _link(world, target, UNIT)
    var fs = world.failing_at(1)

    var failed = _take_err(world.placer_on(fs), "hostkeeper")

    assert_true(Bool(failed))
    assert_equal(failed.value().kind, PlacedError.IO)
    assert_equal(failed.value().op, "remove")
    assert_equal(failed.value().path, UNIT)
    assert_true(there(world.host(UNIT)))
    assert_equal(len(archive_paths(world.record(), "hostkeeper")), 1)
    assert_equal(len(world.unit_calls_text()), 0)


def test_a_reload_that_fails_is_an_error_after_the_removal() raises:
    """Proves a failed `daemon-reload` is the units' error after the link went, and the record still lists it, so a repeat
    still names the unit to check. Catches a failed reload reported as done."""
    var world = World.new(test_tmpdir(), "archive_reload_fails")
    var target = _unit_target("hostkeeper", "hostkeeper.service")
    _seed(world, _paths(_at(UNIT, _entry("hostkeeper", "unit", target))))
    _link(world, target, UNIT)
    var units = FakeUnitControl.new(world.log)
    units.fail_reload()

    var failed = _take_err(Placer.new(world.roots, world.fs, units), "hostkeeper")

    assert_true(Bool(failed))
    assert_equal(failed.value().kind, PlacedError.UNITS)
    assert_false(there(world.host(UNIT)))
    var again = take_away_archive_paths(world.placer(), "hostkeeper")
    assert_true(again == _taken(List[String](), List[TakenLink](), List[String](), lines("hostkeeper.service"), False))


def test_a_forget_whose_write_fails_keeps_the_entries() raises:
    """Proves a forget whose write of the record fails is the write's Io error and the record still lists the path. Catches a
    record whose write fails read as forgotten."""
    var world = World.new(test_tmpdir(), "archive_forget_fails")
    _seed(world, _paths(_at(UNIT, _entry("hostkeeper", "unit", _unit_target("hostkeeper", "hostkeeper.service")))))
    var fs = world.failing_at(1)

    var failed = _forget_err(world.placer_on(fs), "hostkeeper")

    assert_true(Bool(failed))
    assert_equal(failed.value().kind, PlacedError.IO)
    assert_equal(failed.value().op, "write")
    assert_equal(len(archive_paths(world.record(), "hostkeeper")), 1)


def test_the_links_taken_away_are_put_back_where_the_path_is_free() raises:
    """Proves each link removed is put back as it was written, a path something else took meanwhile is left as it is, and
    systemd reloads once. Catches an install that failed after the take-away leaving the service with no unit systemd knows."""
    var world = World.new(test_tmpdir(), "archive_restore")
    var target = _unit_target("hostkeeper", "hostkeeper.service")
    _seed(
        world,
        _paths(_at(UNIT, _entry("hostkeeper", "unit", target)), _at(WANTS, _entry("hostkeeper", "wants_link", UNIT))),
    )
    _link(world, target, UNIT)
    _link(world, UNIT, WANTS)
    var taken = take_away_archive_paths(world.placer(), "hostkeeper")
    _file(world, UNIT, "[Service]\n")
    world.log.clear()

    var restored = restore_archive_links(world.placer(), taken)

    expect_list(restored, lines(WANTS))
    assert_equal(world.read_link(WANTS).value(), UNIT)
    assert_equal(read_text(world.host(UNIT)), "[Service]\n", "the file is kept")
    expect_list(world.unit_calls_text(), lines("DaemonReload"))


def test_a_restore_with_nothing_to_do_reloads_nothing_and_its_failures_are_errors() raises:
    """Proves a restore of nothing reloads nothing, a link that cannot be made is an Io error of `link`, and a reload that
    fails is the units' error after the link was put back. Catches a reload with nothing put back, and a failure to put a
    link back passed over."""
    var world = World.new(test_tmpdir(), "archive_restore_edges")
    world.log.clear()
    assert_equal(len(restore_archive_links(world.placer(), TakenAway())), 0)
    assert_equal(len(world.unit_calls_text()), 0)

    var taken = TakenAway()
    taken.links.append(TakenLink(UNIT, "/x"))
    var fs = world.failing_at(1)
    var failed = _restore_err(world.placer_on(fs), taken)
    assert_true(Bool(failed))
    assert_equal(failed.value().kind, PlacedError.IO)
    assert_equal(failed.value().op, "link")

    var units = FakeUnitControl.new(world.log)
    units.fail_reload()
    var reload = _restore_err(Placer.new(world.roots, world.fs, units), taken)
    assert_true(Bool(reload))
    assert_equal(reload.value().kind, PlacedError.UNITS)
    assert_equal(world.read_link(UNIT).value(), "/x")


def test_a_unit_entry_with_no_file_name_names_no_unit() raises:
    """Proves a unit entry whose path names no file (the root) is left alone and is no unit to check. Catches a unit entry
    whose path names no file read as a unit."""
    var world = World.new(test_tmpdir(), "archive_no_name")
    _seed(world, _paths(_at("/", _entry("hostkeeper", "unit", "/x"))))

    var taken = take_away_archive_paths(world.placer(), "hostkeeper")

    expect_list(taken.units, List[String]())
    expect_list(taken.left_alone, lines("/"))


def test_entries_with_fields_of_the_wrong_type_are_not_the_services() raises:
    """Proves an entry whose `service` or `kind` is not text, an entry that is not an object and a `link_target` that is not
    text are read as the record reads them: the first three are no path of any service, the last is a path with no link
    target. Catches a field of the wrong type read as text, or an entry that is not an object read as one."""
    var world = World.new(test_tmpdir(), "archive_wrong_types")
    _seed(
        world,
        _paths(
            _at("/etc/a.service", '{"service":5,"kind":"unit"}'),
            _at("/etc/b.service", '"text"'),
            _at("/etc/c.service", '{"service":"hostkeeper","kind":7}'),
            _at("/etc/d.service", '{"service":"hostkeeper","kind":"unit","link_target":false}'),
        ),
    )
    var listed = archive_paths(world.record(), "hostkeeper")
    assert_equal(len(listed), 1)
    assert_true(listed[0] == ArchivePath("/etc/d.service", ArchiveKind.UNIT, None))


def test_the_calls_that_write_or_reload_are_refused_while_the_lock_is_held() raises:
    """Proves `take_away_archive_paths`, `restore_archive_links` and `forget_archive_paths` each take the lock of placed.json
    and are Locked while another holds it, leaving the disk as it was, while `archive_enabled_units` reads without it.
    Catches a call that changes the host or the record without the lock."""
    var world = World.new(test_tmpdir(), "archive_locked")
    var target = _unit_target("hostkeeper", "hostkeeper.service")
    _seed(world, _paths(_at(UNIT, _entry("hostkeeper", "unit", target))))
    _link(world, target, UNIT)
    var held = world.placer().lock()
    var placer = world.placer()
    var take = _take_err(placer, "hostkeeper")
    var restore = _restore_err(placer, TakenAway())
    var forget = _forget_err(placer, "hostkeeper")
    assert_true(Bool(take) and take.value().kind == PlacedError.LOCKED)
    assert_true(Bool(restore) and restore.value().kind == PlacedError.LOCKED)
    assert_true(Bool(forget) and forget.value().kind == PlacedError.LOCKED)
    assert_true(there(world.host(UNIT)))
    expect_list(archive_enabled_units(placer, "hostkeeper"), List[String]())
    _ = held^


def test_a_sync_that_fails_after_a_removal_or_a_restore_names_the_directory() raises:
    """Proves the fsync of the directory after a removal and after a put-back are Io errors of `fsync` naming the directory
    of the path. Catches a directory fsync that is swallowed after the link was removed or made."""
    var world = World.new(test_tmpdir(), "archive_sync_fails")
    var target = _unit_target("hostkeeper", "hostkeeper.service")
    _seed(world, _paths(_at(UNIT, _entry("hostkeeper", "unit", target))))
    _link(world, target, UNIT)
    var fs = world.failing_at(2)
    var removed = _take_err(world.placer_on(fs), "hostkeeper")
    assert_true(Bool(removed))
    assert_equal(removed.value().kind, PlacedError.IO)
    assert_equal(removed.value().op, "fsync")
    assert_equal(removed.value().path, "/etc/systemd/system")

    var taken = TakenAway()
    taken.links.append(TakenLink("/etc/systemd/system/other.service", "/x"))
    var again = world.failing_at(2)
    var restored = _restore_err(world.placer_on(again), taken)
    assert_true(Bool(restored))
    assert_equal(restored.value().kind, PlacedError.IO)
    assert_equal(restored.value().op, "fsync")
    assert_equal(restored.value().path, "/etc/systemd/system")


def test_the_archives_enabled_units_are_the_wants_links_the_host_still_holds() raises:
    """Proves of the `WantedBy=` links the record lists for `hello` the units are those whose path holds the archive's link
    (to the recorded unit path, or written relative into the packages directory), in the record's order; a link that is gone,
    an operator's link to another unit and a regular file are not; nothing is written; a path that cannot be looked at is an
    Io error of `inspect` naming it, and a placed.json that is not JSON is Corrupt. Catches the start starting again a unit
    an operator disabled, a unit of another service, or a unit the record lists only as a unit file, and missing one the
    archive enabled."""
    var world = World.new(test_tmpdir(), "archive_enabled")
    var unit = "/etc/systemd/system/hello@.service"
    var relative = "/etc/systemd/system/timers.target.wants/hello@e.service"
    var a = "/etc/systemd/system/multi-user.target.wants/hello@a.service"
    var b = "/etc/systemd/system/multi-user.target.wants/hello@b.service"
    var c = "/etc/systemd/system/multi-user.target.wants/hello@c.service"
    var d = "/etc/systemd/system/multi-user.target.wants/hello@d.service"
    _seed(
        world,
        _paths(
            _at(unit, _entry("hello", "unit", _unit_target("hello", "hello@.service"))),
            _at(a, _entry("hello", "wants_link", unit)),
            _at(b, _entry("hello", "wants_link", unit)),
            _at(c, _entry("hello", "wants_link", unit)),
            _at(d, _entry("hello", "wants_link", unit)),
            _at(relative, _entry("hello", "wants_link", unit)),
            _at(WANTS, _entry("hostkeeper", "wants_link", UNIT)),
        ),
    )
    _link(world, _unit_target("hello", "hello@.service"), unit)
    _link(world, unit, a)
    _link(world, DEB_UNIT, c)
    _file(world, d, "[Unit]\n")
    _link(world, "../../../../var/lib/hostkeeper/packages/hello/current/units/hello@.service", relative)
    _link(world, UNIT, WANTS)
    var before = _on_disk(world)

    var units = archive_enabled_units(world.placer(), "hello")

    expect_list(units, lines("hello@a.service", "hello@e.service"))
    assert_equal(_on_disk(world), before)
    expect_list(archive_enabled_units(world.placer(), "other"), List[String]())

    # The second read is the inspection of the first `WantedBy=` path, after the record's.
    var reads = FaultFs.new(world.root(), world.log).failing_read(2, True)
    var failed = Optional[PlacedError]()
    try:
        _ = archive_enabled_units(world.placer_on(reads), "hello")
    except e:
        failed = Optional[PlacedError](e.copy())
    assert_true(Bool(failed))
    assert_equal(failed.value().kind, PlacedError.IO)
    assert_equal(failed.value().op, "inspect")
    assert_equal(failed.value().path, a)

    put(world.host(PLACED), "not json")
    var broken = Optional[PlacedError]()
    try:
        _ = archive_enabled_units(world.placer(), "hello")
    except e:
        broken = Optional[PlacedError](e.copy())
    assert_true(Bool(broken))
    assert_equal(broken.value().kind, PlacedError.CORRUPT)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
