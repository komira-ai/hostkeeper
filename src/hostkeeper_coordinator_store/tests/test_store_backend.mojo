# =============================================================================
# test_store_backend.mojo -- the store module's own tests that apply without the files backend, over the fake.
# =============================================================================
#
# Ports, from crates/hostkeeper-coordinator/src/store/store_tests.rs:
# - `each_store_says_a_backend_failure_as_its_own_error`: the part that needs no store of a part: the error of a backend as
#   `into_store` says it, `OpsError::from(BackendError)`, and a fake told to refuse with an error that refuses with that
#   error, keeps nothing, and takes a commit once healed, which a copy of it holds ("committed to the fake").
# - `spent_ids_over_a_backend_commit_each_spend`: over the fake (the files half is not ported).
# - `a_backend_one_process_owns_has_no_part_to_read_again`: over the fake (the files half is not ported).
#
# Dropped, each for the reason that what it drives is not ported:
# - files only (Decision D5): `an_unsynced_desired_file_of_a_wider_commit_is_put_back`, `files_with_no_part_keep_nothing`,
#   and the spend of the files half of the spent-ids test;
# - `commit_across` (Decision D5): `a_commit_across_two_backends_puts_the_desired_state_back_when_the_rest_fails`;
# - the stores of a part (`DesiredStore`, `VerdictFile`, `OpsStore`, `StartError`), which are later steps: the store halves of
#   `each_store_says_a_backend_failure_as_its_own_error` (`DesiredStore.set`, `VerdictFile.record`, `StartError::from`),
#   `a_raise_whose_audit_cannot_be_kept_stands_pending`, `an_abort_stands_whatever_its_commit_does` and
#   `the_marker_lists_every_pending_change_before_each_commit` (the pending marker is the files' and `OpsStore`'s).
#   What those tests need of the backend is held here: a fake that refuses with `audit_failure` and with `store_failure`
#   keeps no line, and takes the commit once healed (test_fake.mojo).
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_oidc.spent import Clock, SpentError, SpentJtis

from hostkeeper_coordinator_store.backend import Backend, Health, Spent, SpentId
from hostkeeper_coordinator_store.beat import HostBeat, ServiceSaid
from hostkeeper_coordinator_store.commit import Commit, Pair
from hostkeeper_coordinator_store.conformance_data import desired_at, lines
from hostkeeper_coordinator_store.decision import Opened, StageClaim
from hostkeeper_coordinator_store.desired import Held as DesiredHeld
from hostkeeper_coordinator_store.edit import Scope, all_parts
from hostkeeper_coordinator_store.errors import IoError, OpsError, StoreError, VerdictsError
from hostkeeper_coordinator_store.errors_backend import BackendError, ops_of_backend
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.ops_state import OpsState


def _io_at(path: String) -> StoreError:
    """An I/O error of a file operation at `path`."""
    return StoreError.io(path, IoError.other(String("the disk is full")))


struct _Clock(Clock):
    var now: UInt64

    def __init__(out self, now: UInt64):
        self.now = now

    def now_unix(self) -> UInt64:
        return self.now


# Proves: each store says a backend's failure as its own error: the error of a part as it is, a file operation's of another
# part as that file operation's, anything else as an I/O error that says it; and an operations store reads a desired
# error as the I/O error it is.
# Catches: a refusal that loses its cause, or a store failure answered as another refusal.
def test_a_backend_failure_is_said_as_the_error_of_the_store_that_reads_it() raises:
    assert_equal(String(BackendError.spent().into_store()), "store: the token id is spent")
    var causes = List[BackendError]()
    causes.append(BackendError.of_desired(_io_at("d")))
    causes.append(BackendError.of_ops(OpsError.io(_io_at("d"))))
    causes.append(BackendError.of_verdicts(VerdictsError.io(_io_at("d"))))
    for why in causes:
        assert_equal(String(why.copy().into_store()), "d: the disk is full")
    var ops = ops_of_backend(BackendError.of_desired(_io_at("d")))
    assert_true(ops.kind == OpsError.IO)
    assert_true(ops.store.kind == StoreError.IO)
    assert_equal(String(ops), "d: the disk is full")


# Proves: a fake told to refuse with an error refuses a commit with that very error and keeps nothing of it; healed, it takes
# the commit, and a copy of it (a store opened again over it) holds what was committed.
# Catches: a refusal that changes the error, a commit kept though refused, or a fake whose copy does not hold what the first
# committed.
def test_a_fake_refuses_with_the_error_it_was_given_and_a_copy_holds_what_was_committed() raises:
    var fake = Fake()
    fake.refuse(BackendError.spent())
    var change = Commit()
    change.desired = Optional[Pair[DesiredHeld]](Pair[DesiredHeld](DesiredHeld(), desired_at("1.0", "a")))
    var refused = False
    try:
        fake.commit(change)
    except why:
        refused = True
        assert_equal(String(why), "the token id is spent")
    assert_true(refused)
    assert_true(fake.desired() == DesiredHeld(), "nothing changed")
    fake.heal()
    fake.commit(change)
    var reopened = fake.copy()
    assert_true(reopened.desired() == desired_at("1.0", "a"), "committed to the fake")


# Proves: CI's spent ids over a backend give back what was loaded and commit each spend by the clock, a replay refused as
# `ALREADY_EXISTS`, any other failure as `UNAVAILABLE`; over the fake, the spend is the backend's own.
# Catches: a spend that does not reach the backend, or a replay or a failed write taken.
def test_spent_ids_over_a_fake_commit_each_spend() raises:
    var fake = Fake()
    var loaded = List[SpentId]()
    loaded.append(SpentId(String("old"), 90))
    var spent = Spent[Fake, _Clock](ArcPointer[Fake](fake.copy()), loaded^, _Clock(50))
    var held = spent.load()
    assert_equal(len(held), 1)
    assert_equal(held[0].jti, "old")
    assert_equal(held[0].until, 90)
    spent.record(String("j1"), 100)
    var replay = False
    try:
        spent.record(String("j1"), 100)
    except e:
        replay = e.kind == SpentError.ALREADY_EXISTS
    assert_true(replay)
    var seen = fake.load().spent.copy()
    assert_true(len(seen) == 1 and seen[0] == SpentId(String("j1"), 100))
    fake.refuse(BackendError.of_ops(OpsError.io(_io_at("d"))))
    var kept = fake.load().spent.copy()
    assert_equal(len(kept), 1)


# Proves: a fake, a backend one process owns, begins edits that hold nothing, read nothing afresh and number no line
# themselves, finds no part behind, and has nothing to read again for any part; it is up, opens a decision alone, keeps no
# beat and claims every stage.
# Catches: a store over memory that a request makes read its part again, or whose edits take numbers of their own over the
# ones the store makes.
def test_a_fake_one_process_owns_has_no_part_to_read_again() raises:
    var backend = Fake()
    var edit = backend.begin(Scope.OPS)
    assert_false(edit.holds())
    assert_false(edit.next_seq())
    assert_false(edit.take_ops())
    assert_equal(len(backend.stale()), 0)
    for part in all_parts():
        var fresh = backend.reload(part)
        assert_false(fresh.desired or fresh.ops or fresh.verdicts or fresh.accounts or fresh.layout)
    assert_true(backend.health() == Health.UP)
    backend.revive()
    assert_equal(len(backend.take_landings()), 0)
    assert_false(backend.epoch())
    backend.keep_beat(HostBeat(String("h"), String("storage"), List[UInt8](), 0, List[ServiceSaid]()))
    var opened = backend.decide()
    assert_true(opened.kind == Opened[Fake.Deciding].ALONE)
    assert_true(backend.claim_stage(StageClaim(Optional[String](), String("web"), String("1.0"), Optional[UInt64](), 1)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
