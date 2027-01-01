# =============================================================================
# test_ops_commit.mojo -- a clear of a halt either happens whole or not at all, in memory and in what a restart reads.
# =============================================================================
#
# Ports, against the fake backend, the cases of crates/hostkeeper-coordinator/src/ops_commit_tests.rs that are not about the
# ops file and its halts file: `a_clear_whose_ops_file_was_not_replaced_leaves_the_halt_and_its_generation` (a clear whose commit is
# refused: the halt and the old generation stand, in memory and after a restart) and
# `a_first_change_whose_ops_file_cannot_be_written_leaves_nothing` (a first change whose commit is refused leaves nothing).
# Added, because the Rust file proves its commit atomicity through the halts file: `a_clear_that_commits_stands_in_memory_and_in_what_a_restart_reads`
# (the clear with its acknowledgement and its new generation, never one without the other) and
# `a_clear_refused_while_an_earlier_change_is_pending_waits_for_it` (no change commits ahead of an earlier one).
#
# Not ported, with the reason: `a_clear_whose_ops_file_answered_an_error_after_holding_it_stands`,
# `a_failed_clear_whose_staged_file_stays_is_removed_at_the_next_start`,
# `a_committed_clear_whose_halts_file_was_not_renamed_in_is_renamed_in_at_the_next_start`,
# `a_committed_clears_staged_file_is_renamed_in_before_the_next_change`,
# `a_clear_whose_ops_file_cannot_be_read_back_is_settled_by_the_next_start`,
# `a_start_that_cannot_rename_a_committed_staged_file_in_is_refused`, `a_staged_file_that_cannot_be_read_refuses_the_start`,
# `a_kept_report_this_release_cannot_read_is_passed_over_and_counted`,
# `a_halts_file_this_release_reads_whole_counts_nothing_passed_over`, `reports_kept_while_halted_join_to_a_halt_whose_report_cannot_be_read`,
# `a_kept_report_of_the_same_host_and_another_version_joins_nothing` and
# `a_halt_record_whose_version_cannot_be_read_is_passed_over_and_counted` are about the ops file, the halts file beside it, its
# staged copy and the steps of a file system write (`ops_file`): the files backend (Decision D5). The Postgres store keeps a halt
# and its clear in one transaction (test_pg_edits.mojo).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire.version import Version
from hostkeeper_wire.wire import UpdateResult

from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.halts import Halt, HaltAck, HaltOrigin
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps
from hostkeeper_coordinator_store.ops_store import OpsStore, Write, ops_on_fake


def _report(target: String) raises -> UpdateResult:
    """The `last_update` of a halt of `target`."""
    var text = String('{"target":"') + target + '","outcome":"failed","phase":"halt","reason":"tainted"}'
    return UpdateResult.from_json(parse_document(text))


def _halted() raises -> ServiceOps:
    """The kbf service halted by `s1` on 2.0, with one clear counted."""
    var marks = ServiceOps()
    marks.halt = Optional[Halt](
        Halt(
            String("s1"),
            String("tainted"),
            Version.parse("2.0"),
            Optional[UpdateResult](_report("2.0")),
            HaltOrigin.HOOK,
        )
    )
    marks.halt_generation = 1
    return marks^


def _cleared() raises -> ServiceOps:
    """`_halted`, cleared: `s1`'s report acknowledged and two clears counted."""
    var marks = _halted()
    var halt = marks.halt.take()
    marks.halt_acked.append(HaltAck.of_halt(halt))
    marks.halt_generation = 2
    return marks^


def _seed(store: OpsStore[Fake]) raises:
    """The change that halts kbf."""
    var open = store.open_change(Write.BEFORE_MEMORY)
    _ = open.state.services.insert("kbf", _halted())
    _ = store.land(open^, AuditEntry.new("operator", "seed"))


def _clear(store: OpsStore[Fake], var cleared: ServiceOps) raises OpsError -> AuditEntry:
    """The clear of `_halted`, to the marks `cleared`."""
    var open = store.open_change(Write.BEFORE_MEMORY)
    _ = open.state.services.insert("kbf", cleared^)
    return store.land(open^, AuditEntry.new("operator", "clear_halt"))


def _restarted(fake: Fake) raises -> ServiceOps:
    """The kbf marks a restart reads: a store opened again on what the backend holds."""
    return OpsStore[Fake].open(fake.copy()).marks("kbf")


# Catches: a clear whose commit was refused lifting the halt all the same, or publishing its generation: the clear fails,
# memory and a restart keep the halt and the old generation, and the backend holds nothing of the clear.
def test_a_clear_whose_ops_file_was_not_replaced_leaves_the_halt_and_its_generation() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    _seed(store)
    var held = fake.ops()
    var commits = fake.commits()
    var cleared = _cleared()
    fake.fail()
    var refused = False
    try:
        _ = _clear(store, cleared^)
    except why:
        refused = why.kind == OpsError.IO
    assert_true(refused)
    assert_true(store.marks("kbf") == _halted())
    assert_true(_restarted(fake) == _halted())
    assert_true(fake.ops() == held)
    assert_equal(fake.commits(), commits)
    assert_false(store.halt_unwritten())


# Catches: a clear whose halt is lifted without its acknowledgement, or acknowledged without its generation: the clear stands
# whole, in memory and in what a restart reads, with its acknowledgement's report and its generation.
def test_a_clear_that_commits_stands_in_memory_and_in_what_a_restart_reads() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    _seed(store)
    _ = _clear(store, _cleared())
    var cleared = store.marks("kbf")
    assert_true(cleared == _cleared())
    assert_false(cleared.halt)
    assert_equal(len(cleared.halt_acked), 1)
    assert_true(cleared.halt_acked[0].report)
    assert_equal(cleared.halt_generation, 2)
    assert_true(_restarted(fake) == _cleared())


# Catches: the first change of a store, when its backend cannot take it, read as made or as not known because there is no state
# to read back: it fails, and leaves nothing in memory or in the backend.
def test_a_first_change_whose_ops_file_cannot_be_written_leaves_nothing() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    fake.fail()
    var refused = False
    try:
        _seed(store)
    except why:
        refused = True
    assert_true(refused)
    assert_true(store.state().is_empty())
    assert_true(fake.ops().is_empty())
    assert_equal(len(fake.audit()), 0)
    assert_equal(fake.commits(), 0)


# Catches: a clear committed ahead of an earlier change that is still pending (a halt held in memory by a failing store): the
# clear is refused while the halt cannot be committed, and once it can both land in their order, the halt first.
def test_a_clear_refused_while_an_earlier_change_is_pending_waits_for_it() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    fake.fail()
    var open = store.open_change(Write.HALT)
    _ = open.state.services.insert("kbf", _halted())
    var raised = False
    try:
        _ = store.land(open^, AuditEntry.new("coordinator", "halt"))
    except why:
        raised = why.kind == OpsError.IO
    assert_true(raised)
    assert_true(store.halt_unwritten())
    assert_true(store.marks("kbf") == _halted(), "the halt stands in memory")

    var cleared = _cleared()
    var refused = False
    try:
        _ = _clear(store, cleared^)
    except why:
        refused = why.kind == OpsError.IO
    assert_true(refused)
    assert_true(store.marks("kbf") == _halted())
    assert_equal(len(fake.audit()), 0)

    fake.heal()
    var done = _clear(store, _cleared())
    assert_equal(done.seq, 2)
    assert_equal(len(fake.audit()), 2)
    assert_equal(fake.audit()[0].action, "halt")
    assert_equal(fake.audit()[1].action, "clear_halt")
    assert_true(_restarted(fake) == _cleared())
    assert_false(store.halt_unwritten())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
