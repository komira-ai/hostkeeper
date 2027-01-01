# =============================================================================
# test_ops_pending.mojo -- the changes in memory and not yet committed, their retry and the marker that lists them.
# =============================================================================
#
# Ports the tests of ops_pending.rs and of the memory-first order of ops.rs that crates/hostkeeper-coordinator/src/store/store_tests.rs
# holds: `a_raise_whose_audit_cannot_be_kept_stands_pending`, `an_abort_stands_whatever_its_commit_does` and
# `the_marker_lists_every_pending_change_before_each_commit`, the test that H8's fake.mojo header leaves to this store because it has to
# observe each refused commit: `Fake.watch_file` reads the marker at every commit attempt, as the Rust closure of `Fake::refuse` did.
#
# Differences from the Rust tests. (1) The marker is a file also over the fake (as over the Postgres store: `--halt-marker-file`),
# in the directory the test runner gives (`test_tmpdir`), a name of its own for each test; the start-up check the Rust test ends with
# (`config::settle_unfinished`, `refuse_unfinished_halt`) is the start's, a later step's, and is reduced to its two inputs: the `read` of `Marker`
# and `unlanded`. (2) The Rust test refuses commits with a closure; the fake refuses with an error (`refuse`) or, for the one case that
# needs a commit that carries lines refused and one that carries none taken, `Fake.refuse_lines`.
# Added, because ops_pending.rs has no Rust unit test of its own beyond the three above: `a_raise_whose_audit_line_alone_fails_has_its_state_committed_without_it`,
# `the_marker_is_removed_once_nothing_is_pending_and_written_again_before_each_retry`, `a_marker_that_cannot_be_made_does_not_stop_the_commit`,
# `a_marker_is_read_as_what_it_lists_and_an_unreadable_one_lists_nothing`, `unlanded_names_the_numbers_the_committed_state_does_not_hold`,
# `pending_changes_are_committed_together_in_the_order_they_were_made`, `a_storage_first_change_waits_for_what_is_pending` and
# `a_retry_with_nothing_pending_commits_nothing`.
# Not ported: the log lines (`tracing`: no Mojo seam to read them), `take_landed` and `rewind` (they lay a commit of unknown outcome
# and a decision that did not land over memory; the Postgres store's tests drive them).
# =============================================================================

from runtime_paths import test_tmpdir
from std.os import makedirs, remove
from std.os.path import exists
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.fake import Fake, audit_failure, store_failure
from hostkeeper_coordinator_store.ops_state import Exclusion, OpsState, ServiceOps
from hostkeeper_coordinator_store.ops_store import Marker, OpsStore, Write, ops_on_fake, unlanded


def _dir(name: String) raises -> String:
    """A directory of its own for the test `name`."""
    var dir = test_tmpdir() + "/" + name
    makedirs(dir, exist_ok=True)
    return dir^


def _marker_path(name: String) raises -> String:
    """The marker file of the test `name`, with nothing at it."""
    var path = _dir(name) + "/ops.json.halts.unfinished"
    if exists(path):
        remove(path)
    return path^


def _text(path: String) raises -> String:
    with open(path, "r") as file:
        return file.read()


def _put(path: String, text: String) raises:
    with open(path, "w") as file:
        file.write(text)


def _bad(version: String) raises -> ServiceOps:
    """The marks of a service with `version` marked bad."""
    var marks = ServiceOps()
    marks.bad.append(Version.parse(version))
    return marks^


def _raise(store: OpsStore[Fake], write: Write, action: String) raises OpsError -> AuditEntry:
    """A change of `action` made in memory first, which marks 2.0 bad."""
    var open = store.open_change(write)
    try:
        _ = open.state.services.insert("web", _bad("2.0"))
    except:
        store.abandon(open^)
        raise OpsError.invalid(String("test"), String("the marks could not be built"))
    return store.land(open^, AuditEntry.new("coordinator", action))


def _exclude(store: OpsStore[Fake], write: Write, node: String) raises OpsError -> AuditEntry:
    var open = store.open_change(write)
    open.state.excluded.append(Exclusion(String("kbf"), node, String("disk replaced")))
    return store.land(open^, AuditEntry.new("operator", "exclude"))


def _refused_io(store: OpsStore[Fake], write: Write, action: String) -> Bool:
    """Whether the change is refused with the store's own error."""
    try:
        _ = _raise(store, write, action)
    except why:
        return why.kind == OpsError.IO
    return False


def _seq_list(fake: Fake) -> List[UInt64]:
    var out = List[UInt64]()
    for line in fake.audit():
        out.append(line.seq)
    return out^


def _refuse_exclude(store: OpsStore[Fake], write: Write, node: String) -> Bool:
    try:
        _ = _exclude(store, write, node)
    except why:
        return why.kind == OpsError.IO
    return False


def _numbers(numbers: List[UInt64]) -> String:
    var out = List[String]()
    for n in numbers:
        out.append(String(n))
    return String(",").join(out)


# Proves: a raise whose audit line alone cannot be kept stands and is answered as made, as it always was, and stays pending
# until the line is kept with it.
# Catches: a raise refused for its audit, or one taken as written without its line.
def test_a_raise_whose_audit_cannot_be_kept_stands_pending() raises:
    var fake = Fake()
    fake.refuse(audit_failure())
    var store = ops_on_fake(fake, OpsState())
    var entry = _raise(store, Write.AFTER_MEMORY, "mark_bad")
    assert_equal(entry.seq, 1)
    assert_true(store.halt_unwritten())
    assert_equal(len(fake.audit()), 0)
    fake.heal()
    store.retry_unwritten(1)
    assert_false(store.halt_unwritten())
    assert_equal(len(fake.audit()), 1)
    assert_equal(fake.ops().services.get("web").value().bad[0].as_str(), "2.0")


# Proves: when only the lines of a raise are refused, its state is committed without them, and the lines stay pending until a
# commit takes them; the state is not committed again with them.
# Catches: a raise that stays unwritten for the sake of its audit line (a restart would lose a halt that was in force), and a line
# committed twice.
def test_a_raise_whose_audit_line_alone_fails_has_its_state_committed_without_it() raises:
    var fake = Fake()
    fake.refuse_lines(audit_failure())
    var store = ops_on_fake(fake, OpsState())
    var entry = _raise(store, Write.HALT, "halt")
    assert_equal(entry.seq, 1)
    assert_equal(fake.ops().services.get("web").value().bad[0].as_str(), "2.0")
    assert_equal(len(fake.audit()), 0)
    assert_true(store.halt_unwritten(), "its line is still pending")
    fake.heal()
    store.retry_unwritten(1)
    assert_false(store.halt_unwritten())
    assert_equal(_numbers(_seq_list(fake)), "1")
    assert_equal(fake.commits(), 2)


# Proves: the abort of a store whose commits fail is made all the same and stands pending.
# Catches: an abort lost, or refused, because storage fails.
def test_an_abort_stands_whatever_its_commit_does() raises:
    var fake = Fake()
    fake.refuse(store_failure())
    var store = ops_on_fake(fake, OpsState())
    var entry = store.escape(AuditEntry.new("operator", "abort"))
    assert_equal(entry.seq, 1)
    assert_equal(entry.action, "abort")
    assert_true(store.halt_unwritten())
    var ring = store.state().audit.copy()
    assert_equal(len(ring), 1)
    assert_true(ring[0] == entry)


# Proves: the marker is on disk, listing the audit number of every change pending, before each commit of a memory-first change
# is tried: the first lists the first change, the second both; and a start against storage that holds neither finds both listed and
# neither landed.
# Catches: a marker written after the commit (a crash between them would lose the change with no marker), or one that lists only
# the newest change pending.
def test_the_marker_lists_every_pending_change_before_each_commit() raises:
    var path = _marker_path("marker_first")
    var fake = Fake()
    fake.watch_file(path)
    fake.fail()
    var store = ops_on_fake(fake, OpsState()).with_marker(path.copy())
    assert_true(_refused_io(store, Write.AFTER_MEMORY, "mark_bad"), "storage refuses it")
    assert_true(_refused_io(store, Write.AFTER_MEMORY, "rollout_pause"), "storage refuses it")
    var seen = fake.watched()
    assert_equal(len(seen), 2)
    assert_equal(seen[0], '{"unwritten":[1]}\n')
    assert_equal(seen[1], '{"unwritten":[1,2]}\n')

    var listed = Marker.read(path).value().copy()
    assert_true(listed.kind == Marker.LISTED)
    assert_equal(_numbers(listed.numbers), "1,2")
    assert_equal(_numbers(unlanded(listed.numbers, fake.ops())), "1,2")


# Proves: a marker removed by hand is written again before the next retry while the change is not committed; the retry that
# lands the change removes it, and nothing is pending then.
# Catches: a marker lost for the rest of the time the change is pending, and one that outlives the change.
def test_the_marker_is_removed_once_nothing_is_pending_and_written_again_before_each_retry() raises:
    var path = _marker_path("marker_retry")
    var fake = Fake()
    fake.fail()
    var store = ops_on_fake(fake, OpsState()).with_marker(path.copy())
    assert_true(_refused_io(store, Write.AFTER_MEMORY, "mark_bad"))
    assert_equal(_text(path), '{"unwritten":[1]}\n')

    remove(path)
    store.retry_unwritten(10)
    assert_true(store.halt_unwritten(), "the retry failed")
    assert_equal(_text(path), '{"unwritten":[1]}\n')

    fake.heal()
    store.retry_unwritten(20)
    assert_false(exists(path))
    assert_false(store.halt_unwritten())
    assert_equal(len(fake.audit()), 1)
    assert_true(fake.ops() == store.state())


# Proves: a marker that cannot be made (its directory is not there) does not stop the commit: the change is committed, nothing is
# pending after it, and no marker is left.
# Catches: a halt that is not committed because its marker could not be written.
def test_a_marker_that_cannot_be_made_does_not_stop_the_commit() raises:
    var path = _dir("marker_missing") + "/no_such_directory/ops.json.halts.unfinished"
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState()).with_marker(path.copy())
    _ = _raise(store, Write.AFTER_MEMORY, "mark_bad")
    assert_equal(fake.commits(), 1)
    assert_false(store.halt_unwritten())
    assert_false(exists(path))


# Proves: a marker is read as the numbers it lists, with the epoch of the database it was written at when it has one; a marker that
# is not there is none; one that cannot be read, is cut short, or is the empty marker of the release before lists nothing this
# build reads.
# Catches: a marker of the release before taken as listing nothing pending (a start would go on with a halt lost), or a torn marker
# that refuses nothing.
def test_a_marker_is_read_as_what_it_lists_and_an_unreadable_one_lists_nothing() raises:
    var dir = _dir("marker_read")
    var path = dir + "/marker"
    if exists(path):
        remove(path)
    assert_false(Marker.read(path))
    assert_false(Marker.epoch_at(path))

    _put(path, '{"unwritten":[41,42]}\n')
    var listed = Marker.read(path).value().copy()
    assert_true(listed.kind == Marker.LISTED)
    assert_equal(_numbers(listed.numbers), "41,42")
    assert_false(Marker.epoch_at(path))

    _put(path, '{"unwritten":[7],"epoch":9}\n')
    listed = Marker.read(path).value().copy()
    assert_equal(_numbers(listed.numbers), "7")
    assert_equal(Marker.epoch_at(path).value(), 9)

    var texts: List[String] = ["{}", '{"unwritten":"x"}', "{", "", '{"unwritten":[1],"later":true}']
    for text in texts:
        _put(path, text)
        var read = Marker.read(path).value().copy()
        assert_true(read.kind == Marker.UNLISTED, text)
        assert_equal(len(read.numbers), 0)

    remove(path)
    makedirs(path, exist_ok=True)
    assert_true(Marker.read(path).value().copy().kind == Marker.UNLISTED)
    assert_false(Marker.epoch_at(path))


# Proves: of the numbers a marker lists, those above the newest number of the committed state's ring are the ones that did not
# land (commits land in their order); none when every change it lists landed, all when the ring is empty.
# Catches: a start that refuses for a change that landed, or goes on over one that did not.
def test_unlanded_names_the_numbers_the_committed_state_does_not_hold() raises:
    var committed = OpsState()
    for n in range(1, 6):
        var entry = AuditEntry.new("operator", "include")
        entry.seq = UInt64(n)
        committed.audit.append(entry^)
    var numbers: List[UInt64] = [3, 5, 6, 9]
    var few: List[UInt64] = [1, 5]
    assert_equal(_numbers(unlanded(numbers, committed)), "6,9")
    assert_equal(_numbers(unlanded(few, committed)), "")
    assert_equal(_numbers(unlanded(numbers, OpsState())), "3,5,6,9")
    assert_equal(_numbers(unlanded(List[UInt64](), committed)), "")


# Proves: changes made in memory while the store cannot commit are committed together by the first retry that can, as one
# commit of the difference, their lines in the order they were made, and memory is what was committed.
# Catches: a retry that commits one change at a time (a crash between them leaves half), or out of order.
def test_pending_changes_are_committed_together_in_the_order_they_were_made() raises:
    var fake = Fake()
    fake.fail()
    var store = ops_on_fake(fake, OpsState())
    assert_true(_refused_io(store, Write.AFTER_MEMORY, "mark_bad"))
    assert_true(_refused_io(store, Write.HALT, "halt"))
    assert_equal(fake.commits(), 0)
    fake.heal()
    store.retry_unwritten(5)
    assert_equal(fake.commits(), 1)
    assert_equal(_numbers(_seq_list(fake)), "1,2")
    assert_true(fake.ops() == store.state())
    assert_false(store.halt_unwritten())


# Proves: no change is committed ahead of an earlier one: while what is pending cannot be committed a storage-first change is
# refused and leaves memory as it was (the pending change stands); once it can, the pending change lands first, in a commit of its
# own, and the change after it.
# Catches: a clearing change committed over a halt that is not written yet, and one that stays in memory after it was refused.
def test_a_storage_first_change_waits_for_what_is_pending() raises:
    var fake = Fake()
    fake.fail()
    var store = ops_on_fake(fake, OpsState())
    var held = _refuse_exclude(store, Write.AFTER_MEMORY, "n1")
    assert_true(held)
    assert_true(_refuse_exclude(store, Write.BEFORE_MEMORY, "n2"))
    assert_equal(len(store.state().excluded), 1)
    assert_equal(store.state().excluded[0].node_id, "n1")
    assert_true(store.halt_unwritten())

    fake.heal()
    var done = _exclude(store, Write.BEFORE_MEMORY, "n3")
    assert_equal(done.seq, 2)
    assert_equal(fake.commits(), 2)
    assert_equal(_numbers(_seq_list(fake)), "1,2")
    assert_equal(len(fake.ops().excluded), 2)
    assert_equal(fake.ops().excluded[0].node_id, "n1")
    assert_equal(fake.ops().excluded[1].node_id, "n3")
    assert_false(store.halt_unwritten())


# Proves: a retry with nothing pending commits nothing and leaves nothing marked.
# Catches: a retry at every heartbeat that writes the state again when there is nothing to write.
def test_a_retry_with_nothing_pending_commits_nothing() raises:
    var path = _marker_path("marker_idle")
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState()).with_marker(path.copy())
    store.retry_unwritten(1)
    assert_equal(fake.commits(), 0)
    assert_false(store.halt_unwritten())
    assert_false(exists(path))
    _ = _exclude(store, Write.BEFORE_MEMORY, "n1")
    store.retry_unwritten(2)
    assert_equal(fake.commits(), 1)
    assert_false(exists(path))


# Proves: a failed retry is logged at most once every `UNWRITTEN_LOG_EVERY` seconds, and a commit that lands starts that count over: a
# failure that comes soon after a landed commit is logged, as the first one of its run.
# Catches: a rate limit that survives a recovery, so that a halt's error line is lost when the store fails again within a minute.
def test_a_landed_commit_starts_the_rate_limit_of_the_failure_log_over() raises:
    var fake = Fake()
    fake.fail()
    var store = ops_on_fake(fake, OpsState())
    assert_true(_refused_io(store, Write.HALT, "halt"))
    assert_true(store.unwritten_logged_at() == Optional[UInt64]())
    store.retry_unwritten(100)
    assert_true(store.unwritten_logged_at() == Optional[UInt64](100))
    store.retry_unwritten(110)
    assert_true(store.unwritten_logged_at() == Optional[UInt64](100), "a second failure within the minute is not logged")
    store.retry_unwritten(160)
    assert_true(store.unwritten_logged_at() == Optional[UInt64](160), "a minute later it is")

    fake.heal()
    store.retry_unwritten(161)
    assert_false(store.halt_unwritten())
    assert_true(store.unwritten_logged_at() == Optional[UInt64](), "the commit that landed clears it")

    fake.fail()
    assert_true(_refused_io(store, Write.HALT, "halt"))
    store.retry_unwritten(170)
    assert_true(store.unwritten_logged_at() == Optional[UInt64](170), "a failure after the recovery is logged")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
