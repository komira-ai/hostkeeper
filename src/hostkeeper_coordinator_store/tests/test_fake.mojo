# =============================================================================
# test_fake.mojo -- the fake backend itself: what it keeps, what a test switches, and the builders of the suite's states.
# =============================================================================
#
# crates/hostkeeper-coordinator/src/store/fake.rs has no tests of its own: the conformance suite and the stores' tests
# drive it. These tests hold what those drive it for, without the stores: a copy shares what the original holds, a refused
# commit keeps nothing, health and write records are the switches the tests set, a spend by the clock, and the
# builders (`normal`, `lines`, `ring`, the states) make what the suite relies on.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.accounts import Accounts
from hostkeeper_coordinator_store.audit import Filter, Query
from hostkeeper_coordinator_store.backend import Health
from hostkeeper_coordinator_store.commit import Commit, Landing, Owned, Pair
from hostkeeper_coordinator_store.decision import StageClaim
from hostkeeper_coordinator_store.conformance_data import (
    Found,
    desired_at,
    desired_with_release,
    komira,
    lines,
    normal,
    repeated,
    rich_accounts,
    rich_layout,
    rich_ops,
    rich_verdicts,
    ring,
    users_only,
    with_host_groups,
)
from hostkeeper_coordinator_store.desired import Held as DesiredHeld
from hostkeeper_coordinator_store.edit import Part
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.fake import Fake, audit_failure, store_failure
from hostkeeper_coordinator_store.ops_state import HostOps, OpsState, ServiceOps
from hostkeeper_coordinator_store.verdicts import Held as VerdictsHeld


def _ops_commit(before: OpsState, after: OpsState) -> Commit:
    var change = Commit()
    change.ops = Optional[Pair[OpsState]](Pair[OpsState](before.copy(), after.copy()))
    return change^


# Proves: a copy of a fake holds what the original was given, and a commit through the original shows in the copy's
# load, its accessors, its audit and its newest number; a commit counts once.
# Catches: a fake whose copy is a second, empty fake, so a store opened again loses what the first committed.
def test_a_copy_of_a_fake_is_the_fake_started_again() raises:
    var fake = Fake()
    var again = fake.copy()
    var after = rich_ops()
    var change = _ops_commit(OpsState(), after)
    change.audit = lines(1, 2)
    fake.commit(change)
    assert_equal(again.commits(), 1)
    assert_true(again.ops() == after)
    assert_equal(len(again.audit()), 2)
    assert_equal(again.last_seq(), 2)
    assert_true(again.load().ops == after)
    assert_true(again.desired() == DesiredHeld())
    assert_equal(len(again.accounts().users()), 0)
    assert_true(again.layout().is_empty())
    assert_true(again.verdicts() == VerdictsHeld())
    assert_equal(Fake().last_seq(), 0)


# Proves: every part a commit names is kept as its `after`, a part it does not name is left as it was, and the audit lines
# are appended.
# Catches: a commit that overwrites a part it did not name.
def test_a_commit_keeps_the_parts_it_names_and_only_those() raises:
    var fake = Fake()
    var change = Commit()
    change.desired = Optional[Pair[DesiredHeld]](Pair[DesiredHeld](DesiredHeld(), desired_at("1.0", "a")))
    change.verdicts = Optional[Pair[VerdictsHeld]](Pair[VerdictsHeld](VerdictsHeld(), rich_verdicts()))
    fake.commit(change)
    assert_true(fake.desired() == desired_at("1.0", "a"))
    assert_true(fake.verdicts() == rich_verdicts())
    assert_true(fake.ops() == OpsState())
    var second = Commit()
    second.audit = lines(1, 1)
    fake.commit(second)
    assert_true(fake.desired() == desired_at("1.0", "a"))
    assert_equal(fake.commits(), 2)
    assert_equal(len(fake.audit()), 1)


# Proves: a fake told to refuse refuses every commit with the error it was given and keeps none of it, and takes commits again
# once healed; `fail` refuses as a store that cannot write, and the two errors the tests refuse with read as their texts.
# Catches: a refusal that keeps half a commit, one that is not healed, or an error that loses its text.
def test_a_fake_told_to_refuse_keeps_nothing_until_it_is_healed() raises:
    var fake = Fake()
    var change = _ops_commit(OpsState(), rich_ops())
    change.audit = lines(1, 1)
    fake.fail()
    var refused = False
    try:
        fake.commit(change)
    except why:
        refused = True
        assert_equal(String(why), "fake: the fake refuses this commit")
    assert_true(refused)
    assert_equal(fake.commits(), 0)
    assert_true(fake.ops() == OpsState())
    assert_equal(len(fake.audit()), 0)
    fake.refuse(BackendError.spent())
    refused = False
    try:
        fake.commit(change)
    except why:
        refused = why.kind == BackendError.SPENT
    assert_true(refused)
    fake.refuse(audit_failure())
    refused = False
    try:
        fake.commit(change)
    except why:
        refused = True
        assert_equal(
            String(why),
            "the audit file could not be appended to, so the change is not made: the fake refuses this commit's audit",
        )
    assert_true(refused)
    fake.heal()
    fake.commit(change)
    assert_equal(fake.commits(), 1)
    assert_equal(String(store_failure()), "fake: the fake refuses this commit")


# Proves: a fake built holding an operations state, a desired state, or keeping records says so, and one a test gave a health
# answers it while still taking commits.
# Catches: a constructor that drops what it was given, or a health switch that refuses writes.
def test_a_fake_holds_what_it_is_built_with_and_answers_the_health_it_is_given() raises:
    var ops = rich_ops()
    assert_true(Fake.holding(ops.copy()).ops() == ops)
    assert_true(Fake.holding(ops.copy()).load().ops == ops)
    var held = desired_at("3.0", "c")
    assert_true(Fake.holding_desired(held.copy()).desired() == held)
    assert_false(Fake().keeps_write_records())
    assert_true(Fake.keeping_records().keeps_write_records())
    var fake = Fake()
    assert_true(fake.health() == Health.UP)
    fake.set_health(Health.LOST)
    assert_true(fake.health() == Health.LOST)
    fake.commit(Commit())
    assert_equal(fake.commits(), 1)
    assert_false(fake.audit_pruned_before())


# Proves: a spend records an id until a second, drops the ids past at the clock it is given, refuses an id spent and not
# past with the spent error, and counts as a commit; the spent ids load in the order of their ids.
# Catches: a spend that keeps a past id, or one that replays.
def test_a_spend_is_refused_until_the_id_is_past_and_counts_as_a_commit() raises:
    var fake = Fake()
    fake.spend("b", 100, 10)
    fake.spend("a", 120, 10)
    var replay = False
    try:
        fake.spend("b", 100, 99)
    except why:
        replay = why.kind == BackendError.SPENT
        assert_equal(String(why), "the token id is spent")
    assert_true(replay)
    var loaded = fake.load()
    assert_equal(len(loaded.spent), 2)
    assert_equal(loaded.spent[0].jti, "a")
    assert_equal(loaded.spent[1].jti, "b")
    fake.spend("b", 300, 100)
    loaded = fake.load()
    assert_equal(len(loaded.spent), 2)
    assert_equal(loaded.spent[1].until, 300)
    fake.spend("c", 400, 200)
    assert_equal(len(fake.load().spent), 2)
    assert_equal(fake.commits(), 4)


# Proves: `audit_page` of the fake keeps the lines after `since_seq` that the filter keeps, a limit of 0 asks for one, and
# the newest page is the last lines of those.
# Catches: a page that counts the limit before the filter, or answers none for a limit of 0.
def test_a_page_of_the_audit_is_filtered_then_cut() raises:
    var fake = Fake()
    var change = Commit()
    change.audit = lines(1, 6)
    fake.commit(change)
    var all = fake.audit_page(Query(0, 0, False, Filter()))
    assert_equal(len(all), 1)
    assert_equal(all[0].entry.seq, 1)
    var newest = fake.audit_page(Query(2, 3, True, Filter()))
    assert_equal(len(newest), 3)
    assert_equal(newest[0].entry.seq, 4)
    assert_equal(newest[2].entry.seq, 6)
    var oldest = fake.audit_page(Query(2, 3, False, Filter()))
    assert_equal(oldest[0].entry.seq, 3)
    assert_equal(len(fake.audit_page(Query(9, 3, True, Filter()))), 0)


# Proves: `lines` numbers each line and varies who, what, service, host and reason as the suite counts on; `ring` is the
# entries of the lines; `normal` leaves out an entry at its default and nothing else; `users_only` drops the tokens alone.
# Catches: a builder that drifts, so a clause passes over a state that differs from what the suite means.
def test_the_builders_make_what_the_clauses_count_on() raises:
    var held = lines(1, 8)
    assert_equal(len(held), 8)
    assert_equal(held[0].by, "coordinator")
    assert_equal(held[0].action, "halt")
    assert_equal(held[0].detail.service.value(), "kbf")
    assert_equal(held[0].detail.node_id.value(), "s1")
    assert_equal(held[2].by, "alice")
    assert_false(held[3].detail.service)
    assert_equal(held[4].detail.service.value(), "kbf")
    assert_equal(held[6].detail.service.value(), "web")
    assert_false(held[4].detail.node_id)
    assert_equal(held[0].at_unix, 1_800_000_001)
    assert_equal(held[0].detail.reason.value(), "change 1")
    var entries = ring(held)
    assert_equal(len(entries), 8)
    assert_equal(entries[7].seq, 8)
    assert_equal(len(lines(3, 2)), 0)
    var state = OpsState()
    _ = state.hosts.insert("s8", HostOps())
    _ = state.services.insert("idle", ServiceOps())
    assert_true(normal(state) == OpsState())
    var ops = rich_ops()
    assert_equal(len(ops.hosts), 2)
    assert_equal(len(normal(ops).hosts), 1)
    assert_equal(len(ops.rollouts), 2)
    assert_equal(len(ops.inventory), 2)
    assert_true(ops.inventory[0].platform)
    assert_true(len(ops.maintenance_runs) > 0)
    var accounts = rich_accounts()
    assert_equal(len(accounts.users()), 2)
    assert_equal(len(accounts.tokens()), 2)
    var bare = users_only(accounts)
    assert_equal(len(bare.users()), 2)
    assert_equal(len(bare.tokens()), 0)
    assert_equal(repeated("ab", 3), "ababab")
    assert_equal(len(rich_layout().sled_list()), 4)
    assert_equal(len(rich_layout().sled_item_list()), 5)
    assert_false(rich_verdicts() == VerdictsHeld())
    var release = desired_with_release("2.0", "c")
    assert_equal(len(release.releases), 1)
    assert_equal(len(release.digests), 1)
    assert_equal(komira(1).name, "komira")
    var with_groups = desired_at("1.0", "a")
    var more = rich_ops()
    with_host_groups(with_groups, more)
    assert_equal(len(with_groups.host_groups.groups), 2)
    assert_equal(more.inventory[1].host_group, "web")
    assert_equal(String(Found(String("x"))), "x")
    assert_true(Found(String("x")) == Found(String("x")))
    assert_true(Found(String("x")) != Found(String("y")))


# Proves: a claim of a plan's stage is won by default, lost once `lose_claims` says another coordinator entered the stage first,
# refused with the error `refuse_claims` was given, and won again after `heal`.
# Catches: a fake whose stage claim a test cannot make lose or fail (the plan's lost-claim and failed-claim paths unreachable).
def test_a_claim_of_a_stage_is_won_lost_or_refused_as_the_test_says() raises:
    """A claim of a stage is won, lost or refused as the test says."""
    var fake = Fake()
    var claim = StageClaim(Optional[String](), String("web"), String("1.0"), Optional[UInt64](), 1)
    assert_true(fake.claim_stage(claim))
    fake.lose_claims()
    assert_false(fake.claim_stage(claim))
    fake.refuse_claims(store_failure())
    var refused = False
    try:
        _ = fake.claim_stage(claim)
    except:
        refused = True
    assert_true(refused)
    fake.heal()
    assert_true(fake.claim_stage(claim))


# Proves: a commit of unknown outcome the fake is told to settle is handed out once by `take_landings`, by the original and by a
# copy alike, as the Postgres store hands out the commits it settled after a lost session.
# Catches: a settled commit handed out twice, or lost to the copy of the fake that a coordinator started again holds.
def test_a_commit_the_fake_settles_is_handed_out_once() raises:
    """A commit the fake settles is handed out once."""
    var fake = Fake()
    assert_equal(len(fake.take_landings()), 0)
    fake.copy().settle(Landing(String("tx-1"), True, Optional[Owned]()))
    fake.settle(Landing(String("tx-2"), False, Optional[Owned]()))
    var handed = fake.take_landings()
    assert_equal(len(handed), 2)
    assert_equal(handed[0].id, "tx-1")
    assert_true(handed[0].landed)
    assert_equal(handed[1].id, "tx-2")
    assert_false(handed[1].landed)
    assert_equal(len(fake.take_landings()), 0)


# Proves: a commit that carries an operations state is refused after `refuse_ops` while one that carries a desired state is taken,
# and the other way after `refuse_desired`; a refused commit keeps nothing and `heal` takes every commit again.
# Catches: a switch that refuses a part the commit does not carry, or keeps what it refused.
def test_a_commit_is_refused_by_the_part_it_carries() raises:
    """A commit is refused by the part it carries."""
    var fake = Fake()
    fake.refuse_ops(store_failure())
    var ops_only = _ops_commit(OpsState(), rich_ops())
    var refused_ops = False
    try:
        fake.commit(ops_only)
    except _:
        refused_ops = True
    assert_true(refused_ops)
    assert_true(fake.ops() == OpsState())
    var desired_only = Commit()
    desired_only.desired = Optional[Pair[DesiredHeld]](Pair[DesiredHeld](DesiredHeld(), desired_at("1.0", "a")))
    fake.commit(desired_only)
    assert_true(fake.desired() == desired_at("1.0", "a"))
    assert_equal(fake.commits(), 1)

    fake.heal()
    fake.refuse_desired(store_failure())
    fake.commit(_ops_commit(OpsState(), rich_ops()))
    assert_true(fake.ops() == rich_ops())
    var refused_desired = False
    try:
        fake.commit(desired_only)
    except _:
        refused_desired = True
    assert_true(refused_desired)
    assert_equal(fake.commits(), 2)
    fake.heal()
    fake.commit(desired_only)
    assert_equal(fake.commits(), 3)


# Proves: a commit that carries accounts is refused after `refuse_accounts` while one that carries an operations state is taken, a refused
# commit keeps nothing, and `heal` takes the accounts again.
# Catches: a switch that refuses a commit with no accounts, or keeps the accounts it refused.
def test_a_commit_that_carries_accounts_is_refused_by_refuse_accounts() raises:
    var fake = Fake()
    fake.refuse_accounts(store_failure())
    var accounts_only = Commit()
    accounts_only.accounts = Optional[Pair[Accounts]](Pair[Accounts](Accounts(), rich_accounts()))
    var refused = False
    try:
        fake.commit(accounts_only)
    except _:
        refused = True
    assert_true(refused)
    assert_true(fake.accounts() == Accounts())
    assert_equal(fake.commits(), 0)
    fake.commit(_ops_commit(OpsState(), rich_ops()))
    assert_equal(fake.commits(), 1)
    fake.heal()
    fake.commit(accounts_only)
    assert_true(fake.accounts() == rich_accounts())
    assert_equal(fake.commits(), 2)


# Proves: `mark_stale` makes `stale` name a part (by name, in any case) until `reload` reads that part, `refreshed` says whether `reload` was asked
# for a part, a name that is no part is ignored, and a part marked is named once for each mark.
# Catches: a fake whose staleness cannot be set, so the invalidation of a store another coordinator wrote is never exercised.
def test_mark_stale_names_a_part_until_it_is_reloaded() raises:
    var fake = Fake()
    assert_equal(len(fake.stale()), len(Fake().stale()))
    var before = len(fake.stale())
    assert_false(fake.refreshed("ACCOUNTS"))
    fake.mark_stale("accounts")
    fake.mark_stale("no such part")
    var named = fake.stale()
    assert_equal(len(named), before + 1)
    assert_equal(named[before].index, Part.ACCOUNTS.index)
    _ = fake.reload(Part.ACCOUNTS)
    assert_equal(len(fake.stale()), before)
    assert_true(fake.refreshed("ACCOUNTS"))
    assert_false(fake.refreshed("OPS"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
