# =============================================================================
# test_bad_versions.mojo -- the local list of bad versions of the updater itself.
# =============================================================================
#
# The bad-versions tests of crates/hostkeeper-steps/tests/selfupdate_settle.rs:
# `the_list_of_bad_versions_keeps_the_last_versions_added`,
# `a_list_of_bad_versions_that_cannot_be_used_is_an_error_naming_it` and
# `a_record_and_a_bad_list_with_unknown_keys_still_load` (the record half of the last
# reads the fixture of the record that waits for the restart; its list half reads
# golden/awaiting-restart/bad-versions-later.json). The other tests of that file are the
# settlement's (test_selfupdate_settle.mojo), the runner's (test_runner_resume.mojo), or
# the record's (`a_record_with_awaiting_restart_loads_in_the_old_reader_shape`: test_record_fixtures.mojo, and
# `only_the_deferrals_of_an_old_updater_are_cleared`: test_clear_updater_old_removes_only_a_deferral_a_newer_updater_clears
# and test_a_record_that_is_not_cleared_keeps_its_bytes in test_record_ops.mojo).
#
# New in the Mojo port: the text of what is wrong with a file that is not a list (komira's
# and `_json`'s wording, where serde's carries a position), a file that is not UTF-8, a list
# with no `schema` or one of another type, and the order the keys of the written object are
# in (byte order, as a `BTreeMap` writes them).
#
# Files read, staged from //crates/hostkeeper-steps:tests/fixtures/awaiting-restart under
# golden/awaiting-restart: record.json, bad-versions-later.json.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import chmod, join, lstat, mkdir, read_text, write_atomic
from hostkeeper_steps.bad import (
    BAD_VERSIONS_FILE,
    MAX_BAD_VERSIONS,
    BadVersions,
    BadVersionsError,
)
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.record import RECORD_FILE, Loaded
from hostkeeper_steps.record_store import RecordStore


def _dir(name: String) raises -> String:
    """A new empty directory of the test."""
    return scratch(test_tmpdir(), "bad_" + name)


def _put(path: String, text: String) raises:
    """Writes the file `path` with `text`."""
    with open(path, "w") as f:
        f.write(text)


def _mode(path: String) raises -> Int:
    """The permission bits of the file `path`."""
    return lstat(path).value().mode & 0o777


def _load_err(dir: String) -> Optional[BadVersionsError]:
    """The error `BadVersions.load` fails with; none when it loads."""
    try:
        _ = BadVersions.load(dir)
    except e:
        return Optional[BadVersionsError](e.copy())
    return None


# Proves a version added is on the list and on disk (mode 0600, the pinned compact shape), that adding it again writes nothing,
# and that past the cap the oldest go first. Catches a list that loses a version, forgets one past the cap in the wrong order,
# is open to others, or is written when nothing changed.
def test_the_list_of_bad_versions_keeps_the_last_versions_added() raises:
    var s = _dir("list")
    var list = BadVersions.load(s)
    assert_equal(len(list.versions()), 0)
    assert_equal(list.path(), join(s, String(BAD_VERSIONS_FILE)))
    assert_false(list.contains("1.0.0"))
    assert_true(list.add("1.0.0"))
    var path = join(s, String(BAD_VERSIONS_FILE))
    assert_equal(read_text(path), '{"schema":1,"versions":["1.0.0"]}')
    assert_equal(_mode(path), 0o600)
    chmod(path, 0o644)
    assert_false(list.add("1.0.0"))
    assert_equal(_mode(path), 0o644)

    var again = BadVersions.load(s)
    assert_true(again.contains("1.0.0"))
    for n in range(1, MAX_BAD_VERSIONS + 1):
        assert_true(again.add("1.0." + String(n)))
    var read = BadVersions.load(s)
    var versions = read.versions()
    assert_equal(len(versions), MAX_BAD_VERSIONS)
    assert_equal(versions[0], "1.0.1")
    assert_false(read.contains("1.0.0"))
    assert_true(read.contains("1.0." + String(MAX_BAD_VERSIONS)))
    assert_equal(_mode(path), 0o600)


# Proves a file that is not the list's object, and one that is a directory, are errors naming the file, with the text each is
# worded in; a list that cannot be written is an error and leaves no file. Catches a list that cannot be read or written being
# taken for an empty one.
def test_a_list_of_bad_versions_that_cannot_be_used_is_an_error_naming_it() raises:
    var s = _dir("errors")
    var path = join(s, String(BAD_VERSIONS_FILE))
    var cases = List[String]()
    cases.append("not json")
    cases.append("[]")
    cases.append('{"versions":"1.0.0"}')
    cases.append("{}")
    cases.append('{"versions":[1]}')
    for i in range(len(cases)):
        _put(path, cases[i])
        var err = _load_err(s)
        assert_true(Bool(err), cases[i])
        assert_equal(err.value().kind, BadVersionsError.GARBAGE, cases[i])
        assert_equal(err.value().path, path, cases[i])
        assert_true(path in String(err.value()), cases[i])
    _put(path, "{}")
    assert_equal(
        String(_load_err(s).value()),
        path + " is not a list of bad versions: missing field `versions`",
    )
    _put(path, "[]")
    assert_equal(
        String(_load_err(s).value()),
        path + " is not a list of bad versions: invalid type: sequence, expected struct Shape",
    )
    _put(path, '{"versions":"1.0.0"}')
    assert_equal(
        String(_load_err(s).value()),
        path + ' is not a list of bad versions: invalid type: string "1.0.0", expected a sequence',
    )
    _put(path, '{"versions":[1]}')
    assert_equal(
        String(_load_err(s).value()),
        path + " is not a list of bad versions: invalid type: integer `1`, expected a string",
    )
    var raw: List[UInt8] = [UInt8(0xFF), UInt8(0xFE)]
    write_atomic(s, String(BAD_VERSIONS_FILE), Span(raw))
    var not_utf8 = _load_err(s)
    assert_equal(not_utf8.value().kind, BadVersionsError.GARBAGE)
    assert_equal(
        String(not_utf8.value()),
        path + " is not a list of bad versions: invalid unicode code point",
    )

    var dir = _dir("errors_dir")
    var as_dir = join(dir, String(BAD_VERSIONS_FILE))
    mkdir(as_dir)
    var io = _load_err(dir)
    assert_equal(io.value().kind, BadVersionsError.IO)
    assert_equal(io.value().path, as_dir)
    assert_true(as_dir in String(io.value()))
    assert_true(String(io.value()).startswith("cannot use the list of bad versions " + as_dir + ": "))

    var unwritable = _dir("errors_unwritable")
    var list = BadVersions.load(unwritable)
    mkdir(join(unwritable, String(BAD_VERSIONS_FILE) + ".tmp"))
    var failed = False
    try:
        _ = list.add("1.0.0")
    except e:
        failed = True
        assert_equal(e.kind, BadVersionsError.IO)
        assert_equal(e.path, join(unwritable, String(BAD_VERSIONS_FILE)))
    assert_true(failed)
    assert_false(Bool(lstat(join(unwritable, String(BAD_VERSIONS_FILE)))))


# Proves a list of a later release (a newer schema, a key this one does not know) is read for its versions and written again
# with that key and that schema kept, the keys in byte order, and a record that waits for the restart with keys no release
# writes still loads. Catches a reader that a key of a later release breaks, or a write that drops what it does not know.
def test_a_record_and_a_bad_list_with_unknown_keys_still_load() raises:
    var s = _dir("unknown")
    var record = read_text("golden/awaiting-restart/record.json")
    record = record.replace('"schema": 1,', '"schema": 1,\n  "written_by_a_later_release": 1,')
    record = record.replace('"awaiting_restart": {', '"awaiting_restart": {\n      "later": "x",')
    _put(join(s, String(RECORD_FILE)), record)
    var loaded = RecordStore(s).load()
    assert_equal(loaded.kind, Loaded.CURRENT)
    assert_equal(loaded.record.value().progress.awaiting_restart.value().version, "1.5.0")

    var path = join(s, String(BAD_VERSIONS_FILE))
    _put(path, read_text("golden/awaiting-restart/bad-versions-later.json"))
    var list = BadVersions.load(s)
    var versions = list.versions()
    assert_equal(len(versions), 2)
    assert_equal(versions[0], "1.4.0")
    assert_equal(versions[1], "1.5.0")
    assert_true(list.add("1.6.0"))
    assert_equal(
        read_text(path),
        '{"lifted_by":"a key of a later release","schema":2,"versions":["1.4.0","1.5.0","1.6.0"]}',
    )


# Proves a list with no `schema` is read and written with schema 1, and a `schema` of another type is kept as it is. Catches a
# reader that requires the schema, or a write that rewrites the one it found.
def test_the_schema_is_not_required_and_is_kept_as_found() raises:
    var s = _dir("schema")
    var path = join(s, String(BAD_VERSIONS_FILE))
    _put(path, '{"versions":["a"]}')
    var plain = BadVersions.load(s)
    assert_true(plain.add("b"))
    assert_equal(read_text(path), '{"schema":1,"versions":["a","b"]}')
    _put(path, '{"schema":"x","versions":[]}')
    var odd = BadVersions.load(s)
    assert_true(odd.add('v"1'))
    assert_equal(read_text(path), '{"schema":"x","versions":["v\\"1"]}')


# Proves keys of the list that are the start of one another are written in byte order, the shorter first, whatever order the file
# had them in. Catches a write that puts `version` before `versio`, or a key before the one it starts.
def test_a_key_that_starts_another_is_written_before_it() raises:
    var s = _dir("prefix")
    var path = join(s, String(BAD_VERSIONS_FILE))
    _put(path, '{"schema":1,"version":1,"versio":2,"versions":[]}')
    var list = BadVersions.load(s)
    assert_true(list.add("x"))
    assert_equal(read_text(path), '{"schema":1,"versio":2,"version":1,"versions":["x"]}')


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
