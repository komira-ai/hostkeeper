# =============================================================================
# test_deferral_file.mojo -- the deferral and the file it is kept in, held on
# their own: the arithmetic of the retry time, the file's errors, a service
# directory that is a link, the write, and the schema.
# =============================================================================
#
# The port of the file-level tests of crates/hostkeeper-link/tests/heartbeat/
# deferral.rs (the loop-level ones are test_loop_deferral).
#
# Deviations from the Rust: the schema of kbf's agent (`kbf.rs`, a reader of the
# previous release) is not ported; the test holds the file as the three keys the
# schema has and nothing else, in the compact form the loop writes, and holds
# that a file with a key added later, or one written by that agent's own writer
# (the same three keys), reads back as the same deferral.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import (
    IoError,
    chmod,
    join,
    lstat,
    mkdir,
    mkfifo,
    read_text,
    remove_tree,
    symlink,
    unlink,
    write_private,
)

from hostkeeper_link.deferral import (
    DEFERRAL_FILE,
    FILE_MAX,
    MAX_RETRY_SECS,
    TEMP_FILE,
    Deferral,
    DeferralError,
    Deferrals,
)
from hostkeeper_link.fakes_dispatch import Rig, START_UNIX
from hostkeeper_link.fakes_ports import reason, recorded, service, version


def _write(path: String, text: String) raises:
    write_private(path, text.as_bytes())


def _a_deferral() raises -> Deferral:
    return Deferral.starting(version("2.0"), reason("drain_bound"), START_UNIX, 60)


def _load_error(deferrals: Deferrals, name: String) raises -> DeferralError:
    """The error `load` of `name` raises; fails when it raises none."""
    var which = service(name)
    try:
        _ = deferrals.load(which)
    except e:
        return e^
    raise Error("load raised no error")


def _saves(deferrals: Deferrals, name: String, deferral: Deferral) raises -> Bool:
    """Whether `save` of `deferral` for `name` succeeded."""
    try:
        deferrals.save(service(name), deferral)
        return True
    except:
        return False


def _clears(deferrals: Deferrals, name: String) raises -> Bool:
    """Whether `clear` of `name` succeeded."""
    try:
        deferrals.clear(service(name))
        return True
    except:
        return False


def _is(found: Optional[Deferral], expected: Deferral) -> Bool:
    return Bool(found) and found.value() == expected


# Proves a deferral holds a host at most the cap from its verdict, a report and a decline end at the retry time, and the
# arithmetic saturates at the end of time. Catches a deferral that holds a host longer than the cap, a report or a decline past
# the retry time, and arithmetic that wraps.
def test_a_deferral_lasts_at_most_the_cap_and_ends_at_its_retry_time() raises:
    var target = version("2.0")
    var long = Deferral.starting(target.copy(), reason("drain_bound"), 1000, 0xFFFFFFFFFFFFFFFF)
    assert_equal(long.retry_after_unix, 1000 + MAX_RETRY_SECS)
    assert_true(long.declines(target, 1000 + MAX_RETRY_SECS - 1))
    assert_false(long.declines(target, 1000 + MAX_RETRY_SECS))
    assert_false(long.declines(version("2.1"), 1000))
    assert_false(long.report(1000 + MAX_RETRY_SECS))
    assert_equal(long.report(1000).value().retry_after_secs, MAX_RETRY_SECS)
    var none = Deferral.starting(target.copy(), reason("drain_bound"), 1000, 0)
    assert_false(none.declines(target, 1000))
    assert_false(none.report(1000))
    var late = Deferral.starting(target.copy(), reason("drain_bound"), 0xFFFFFFFFFFFFFFFF - 10, 60)
    assert_equal(late.retry_after_unix, 0xFFFFFFFFFFFFFFFF)
    assert_true(late.read_at(0xFFFFFFFFFFFFFFFF - 10) == late)
    var far = long.copy()
    far.retry_after_unix = 0xFFFFFFFFFFFFFFFF
    assert_true(far.read_at(1000) == long)


# Proves a deferral file that cannot be used is an error naming it: too long, not JSON, a word outside its grammar, a link, a
# FIFO (refused at once, not waited on), a directory, and a service directory open to the group; a missing file or directory is
# no deferral. Catches such a file read as a deferral, read through, waited on, or reported without the file's name.
def test_a_deferral_file_that_cannot_be_used_is_an_error_naming_it() raises:
    var rig = Rig.new(test_tmpdir(), "deferral_errors")
    rig.install([recorded("x", "1.0")])
    var deferrals = Deferrals(rig.state())
    var path = deferrals.path(service("x"))
    assert_equal(path, join(rig.service_dir("x"), DEFERRAL_FILE))
    assert_false(deferrals.load(service("x")))
    assert_false(deferrals.load(service("nowhere")))
    deferrals.clear(service("nowhere"))

    _write(path, " " * (FILE_MAX + 1))
    var error = _load_error(deferrals, "x")
    assert_equal(String(error), path + " is longer than 4096 bytes")

    var not_text = List[UInt8]()
    not_text.append(UInt8(0xFF))
    write_private(path, Span(not_text))
    error = _load_error(deferrals, "x")
    assert_true(error.kind == DeferralError.JSON)
    assert_equal(String(error), path + " is not a deferral: invalid unicode code point")

    _write(path, "{")
    error = _load_error(deferrals, "x")
    assert_true(error.kind == DeferralError.JSON)
    assert_true(String(error).startswith(path + " is not a deferral: "))

    _write(path, '{"target":".bad","reason":"x","retry_after_unix":1}')
    assert_equal(String(_load_error(deferrals, "x")), path + " holds a target or a reason outside its grammar")
    _write(path, '{"target":"1.0","reason":"Bad","retry_after_unix":1}')
    assert_true(_load_error(deferrals, "x").kind == DeferralError.GRAMMAR)

    unlink(path)
    symlink(join(rig.state(), "elsewhere"), path)
    assert_true(_load_error(deferrals, "x").kind == DeferralError.IO)
    deferrals.clear(service("x"))
    assert_false(lstat(path))

    # A FIFO with no writer is refused at once, not waited on.
    mkfifo(path, 0o600)
    assert_equal(String(_load_error(deferrals, "x")), path + " is not a regular file")
    deferrals.clear(service("x"))

    mkdir(path)
    assert_true(_load_error(deferrals, "x").kind == DeferralError.NOT_REGULAR)
    remove_tree(path)

    # A service directory open to the group is refused, read or written.
    var dir = rig.service_dir("x")
    chmod(dir, 0o770)
    assert_equal(
        String(_load_error(deferrals, "x")),
        "cannot read " + path + ": " + dir + " is not a directory of this user alone",
    )
    assert_false(_saves(deferrals, "x", _a_deferral()))
    chmod(dir, 0o700)


# Proves a service directory that is a link is not followed, for a read, a write or a removal: each is refused and the file it
# points at is left alone. Catches a link followed out of the state directory.
def test_a_service_directory_that_is_a_link_is_not_followed() raises:
    var rig = Rig.new(test_tmpdir(), "deferral_dir_link")
    var elsewhere = join(rig.state(), "elsewhere")
    mkdir(elsewhere)
    chmod(elsewhere, 0o700)
    var kept = '{"target":"2.0","reason":"drain_bound","retry_after_unix":1}'
    _write(join(elsewhere, DEFERRAL_FILE), kept)
    symlink(elsewhere, rig.service_dir("x"))
    var deferrals = Deferrals(rig.state())
    assert_true(_load_error(deferrals, "x").kind == DeferralError.IO)
    assert_false(_saves(deferrals, "x", _a_deferral()))
    assert_false(_clears(deferrals, "x"))
    assert_equal(read_text(join(elsewhere, DEFERRAL_FILE)), kept)


# Proves a deferral is written as a new file beside the old, mode 0600, and a temporary file left by a crash, or a link put in
# its place, is removed and not written through; a temporary path that cannot be removed stops the write and leaves the file as
# it was. Catches a temporary file written through, or one that stops the write.
def test_a_deferral_is_written_new_beside_and_owner_only() raises:
    var rig = Rig.new(test_tmpdir(), "deferral_write")
    rig.install([recorded("x", "1.0")])
    var deferrals = Deferrals(rig.state())
    var temp = join(rig.service_dir("x"), TEMP_FILE)
    var elsewhere = join(rig.state(), "elsewhere")
    _write(elsewhere, "kept")
    symlink(elsewhere, temp)
    var deferral = _a_deferral()
    deferrals.save(service("x"), deferral)
    assert_equal(read_text(elsewhere), "kept")
    assert_false(lstat(temp))
    var stat = lstat(deferrals.path(service("x")))
    assert_equal(stat.value().mode & 0o777, 0o600)
    assert_true(_is(deferrals.load(service("x")), deferral))

    # A temporary path that cannot be removed stops the write, and the file is left as it was.
    mkdir(temp)
    assert_false(_saves(deferrals, "x", deferral))
    assert_true(_is(deferrals.load(service("x")), deferral))


# Proves the file the loop writes is the three keys of the previous schema, in the compact form, with the target and the reason
# as text and the retry time as a number of unix seconds; and a file of that schema, with or without a key added later, reads
# back as the same deferral, a target of the other grammar (a leading letter and an underscore) written is a file only this
# loop reads. Catches a file the previous release's agent cannot read, and a file that agent wrote that this loop cannot read.
def test_files_written_by_the_loop_are_read_by_the_previous_schema() raises:
    var rig = Rig.new(test_tmpdir(), "deferral_schema")
    rig.install([recorded("x", "1.0")])
    var deferrals = Deferrals(rig.state())
    var path = deferrals.path(service("x"))
    deferrals.save(service("x"), _a_deferral())
    assert_equal(
        read_text(path),
        '{"target":"2.0","reason":"drain_bound","retry_after_unix":' + String(START_UNIX + 60) + "}",
    )

    var expected = Deferral(version("1.7+g0123456789ab"), reason("drain_bound"), START_UNIX + 30)
    var written = '{"target":"1.7+g0123456789ab","reason":"drain_bound","retry_after_unix":' + String(START_UNIX + 30)
    _write(path, written + "}")
    assert_true(_is(deferrals.load(service("x")), expected))
    _write(path, written + ',"added_later":1}')
    assert_true(_is(deferrals.load(service("x")), expected))

    var only_ours = Deferral(version("v2_0"), reason("drain_bound"), START_UNIX + 30)
    deferrals.save(service("x"), only_ours)
    assert_true(_is(deferrals.load(service("x")), only_ours))


# Proves the write of a deferral of a service with no step-record directory makes the directory, owner only, and the file
# reads back; under a state directory that is not there, the write fails with not-found and makes nothing. Catches a write that
# fails for a service whose first install deferred before anything made its directory, a directory made open to others, and a
# state directory made where there is none.
def test_a_deferral_of_a_service_with_no_directory_makes_it_owner_only() raises:
    var rig = Rig.new(test_tmpdir(), "deferral_new_directory")
    var deferrals = Deferrals(rig.state())
    deferrals.save(service("web"), _a_deferral())
    var stat = lstat(rig.service_dir("web"))
    assert_equal(stat.value().mode & 0o777, 0o700)
    assert_true(_is(deferrals.load(service("web")), _a_deferral()))

    var gone = join(rig.state(), "gone")
    var under_nothing = Deferrals(gone)
    var kind = -1
    var web = service("web")
    var wanted = _a_deferral()
    try:
        under_nothing.save(web, wanted)
    except e:
        kind = e.kind
    assert_equal(kind, IoError.NOT_FOUND)
    assert_false(lstat(gone))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
