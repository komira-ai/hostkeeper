# =============================================================================
# test_steps_gaps.mojo -- failure and boundary cases of the shared modules that the
# tests of each theme do not reach: the file errors the artifact reports, the
# equality of the force journal and of the progress, a verdict of an unknown
# variant, and a state directory that cannot be looked at or written.
# =============================================================================
#
# New in the Mojo port (the Rust reaches these through `?` on `std::fs` calls, which have
# no test of their own): each test says which error of which call it holds.
# =============================================================================

from crypto import Sha256
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Step, Verdict

from hostkeeper_steps._json import parse
from hostkeeper_steps._sys import chmod, geteuid, join, lstat
from hostkeeper_steps.artifact import ArtifactError, _hash_file, _lstat, _target_of
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.force import ForcePhase, ForceRecord, ForceVerdict
from hostkeeper_steps.record import (
    RECORD_FILE,
    SCHEMA,
    HookSel,
    Progress,
    Record,
    State,
)
from hostkeeper_steps.record_json import verdict_from_value
from hostkeeper_steps.record_store import RecordError, RecordStore


def _put(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _io_errno(error: ArtifactError) -> Int:
    """The errno of an artifact error that is an I/O error; -1 for any other."""
    if error.kind != ArtifactError.IO:
        return -1
    return error.io.errno


# Proves what the artifact reads of the disk says why it failed: the facts of a name below a file are ENOTDIR (os error 20),
# the bytes of a file that is not there are ENOENT (2), and the target of a path that is no link is EINVAL (22), each as an I/O
# error of the artifact. Catches a failed read taken for an empty one.
def test_the_artifact_reports_the_error_of_a_failed_read() raises:
    var dir = scratch(test_tmpdir(), "gaps_artifact")
    _put(join(dir, "file"), "x")
    var got = -2
    try:
        _ = _lstat(join(dir, "file/below"))
    except e:
        got = _io_errno(e)
    assert_equal(got, 20)
    got = -2
    var tree = Sha256()
    try:
        _ = _hash_file(tree, join(dir, "absent"))
    except e:
        got = _io_errno(e)
    assert_equal(got, 2)
    got = -2
    try:
        _ = _target_of(join(dir, "file"))
    except e:
        got = _io_errno(e)
    assert_equal(got, 22)


def _journal(from_version: Optional[String], order_id: Optional[String]) -> ForceRecord:
    return ForceRecord(
        "2.0.0", "ab", from_version.copy(), ForcePhase.VERDICTED, 4, 3, order_id.copy(), Optional[ForceVerdict]()
    )


# Proves two journals of one force are equal, and differ by the version `current` named when the force began or by the
# coordinator's id of the order, whether one is none or both are text. Catches an equality that ignores one of them.
def test_force_journals_differ_by_the_from_version_and_the_order_id() raises:
    var base = _journal(Optional[String]("1.0.0"), Optional[String]("o-1"))
    assert_true(base == _journal(Optional[String]("1.0.0"), Optional[String]("o-1")))
    assert_true(base != _journal(Optional[String]("0.9.0"), Optional[String]("o-1")))
    assert_true(base != _journal(Optional[String](), Optional[String]("o-1")))
    assert_true(base != _journal(Optional[String]("1.0.0"), Optional[String]("o-2")))
    assert_true(base != _journal(Optional[String]("1.0.0"), Optional[String]()))


# Proves two progresses are equal only when the stderr lines kept for the step and for the failure that sent the update to
# rollback are the same lines in the same order: a list of another length and a line that differs each make them differ.
# Catches an equality that compares the count only.
def test_progress_differs_by_its_stderr_lines() raises:
    var a = Progress()
    var b = Progress()
    assert_true(a == b)
    a.stderr_tail.append("one")
    assert_true(a != b)
    b.stderr_tail.append("two")
    assert_true(a != b)
    b.stderr_tail = List[String]()
    b.stderr_tail.append("one")
    assert_true(a == b)
    a.cause_stderr_tail.append("x")
    assert_true(a != b)


# Proves a verdict that is an object named for no variant is refused in serde's words, naming the variants. Catches a verdict
# of an unknown variant that reads as one.
def test_a_verdict_object_of_an_unknown_variant_is_refused() raises:
    var said = String()
    try:
        _ = verdict_from_value(parse('{"Maybe":{}}'))
    except e:
        said = String(e)
    assert_equal(said, "unknown variant `Maybe`, expected one of `Succeeded`, `Failed`, `Deferred`, `Halt`")


def _record(var state: State) -> Record:
    return Record(
        SCHEMA, "svc", "2.0.0", "abc", "0123", None, 4, "/state/params.toml", Step.CLEANUP, 1, state^, HookSel.NEW, Progress()
    )


# Proves a state directory that cannot be looked at (a name below a file) is refused with the error of the look, ENOTDIR (os
# error 20), as an I/O error of the store. Catches a directory that cannot be read taken for a private one.
def test_a_state_directory_that_cannot_be_looked_at_is_refused() raises:
    var dir = scratch(test_tmpdir(), "gaps_private")
    _put(join(dir, "file"), "x")
    var got = -2
    try:
        RecordStore(join(dir, "file/state")).check_private()
    except e:
        if e.kind == RecordError.IO:
            got = e.io.errno
    assert_equal(got, 20)


# Proves a record that a newer updater would clear stays, and the error says why, when its directory does not let the file
# go (os error 13): the answer is an I/O error of the store, the record is still there, and once the directory is open again
# the same call clears it. Catches a clear that reports success over a record it could not remove. (Where the tests run as
# root a directory lets it go whatever its mode, so the test says so and stops.)
def test_a_record_that_cannot_be_removed_is_an_io_error() raises:
    var dir = scratch(test_tmpdir(), "gaps_clear")
    var store = RecordStore(dir)
    var reason = Optional[String]("updater_old")
    store.save(_record(State.finished(Verdict.deferred(None), reason^)))
    if geteuid() == 0:
        print("skipped: a directory of mode 0555 lets root remove a file")
        return
    chmod(dir, 0o555)
    var got = -2
    try:
        _ = store.clear_updater_old()
    except e:
        if e.kind == RecordError.IO:
            got = e.io.errno
    chmod(dir, 0o755)
    assert_equal(got, 13)
    assert_true(Bool(lstat(join(dir, RECORD_FILE))))
    assert_true(store.clear_updater_old())
    assert_false(Bool(lstat(join(dir, RECORD_FILE))))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
