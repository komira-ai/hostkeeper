# =============================================================================
# test_account_store.mojo -- the accounts held over a backend: a change is durable before memory holds it, and a refused one changes nothing.
# =============================================================================
#
# Owned by group G4 (accounts). Ports the store half of crates/hostkeeper-coordinator/src/accounts_tests.rs:
# `a_change_is_durable_before_memory_holds_it_and_a_refused_one_changes_nothing` over the fake backend. The tests of the file store
# (`the_file_store_writes_a_private_file_beside_the_state_file_and_reads_it_at_start`, `a_file_that_cannot_be_written_leaves_the_accounts_as_they_were`)
# are not ported: the Mojo store is Postgres only.
# New: `stale` and `refresh` (the accounts the backend holds are read again), the begin and the read that fail, and the restart that reloads.
# A change here is an `AccountsEdit`; the edits below call the builders of account_builders.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.accounts import Accounts, User
from hostkeeper_coordinator_store.errors_accounts import AccountsError
from hostkeeper_coordinator_store.edit import Fresh
from hostkeeper_coordinator_store.fake import Fake, store_failure

from hostkeeper_coordinator_api.account_builders import with_user
from hostkeeper_coordinator_api.account_store import AccountStore, AccountsEdit

comptime HASH: StaticString = "$argon2id$v=19$m=19456,t=2,p=1$c2FsdHNhbHQ$aGFzaA"


def _user(name: String) -> User:
    var u = User()
    u.name = name.copy()
    u.hash = String(HASH)
    u.enabled = True
    u.created_by = "coordinator"
    u.created_at = 1_800_000_000
    return u^


def _with(users: List[String]) raises -> Accounts:
    var held = Accounts()
    for i in range(len(users)):
        held = with_user(held, _user(users[i]))
    return held^


struct _Add(AccountsEdit):
    """The change that makes the user `name`."""

    var name: String

    def __init__(out self, name: String):
        self.name = name.copy()

    def apply(mut self, held: Accounts) raises AccountsError -> Accounts:
        return with_user(held, _user(self.name))


struct _Same(AccountsEdit):
    """The change that leaves the accounts as they are."""

    def __init__(out self):
        pass

    def apply(mut self, held: Accounts) raises AccountsError -> Accounts:
        return held.copy()


def _change[E: AccountsEdit](store: AccountStore[Fake], var edit: E) -> Optional[AccountsError]:
    try:
        store.change(edit)
    except e:
        return Optional[AccountsError](e.copy())
    return None


# Proves: a change is committed to the backend before memory holds it, a change that changes nothing writes nothing, a refused edit commits nothing,
# a store that cannot write answers `IO` and leaves memory and the backend as they were, and after the heal the same change is made.
# Catches: a user that exists in memory and not in the database, or a restart that forgets a user.
def test_a_change_is_durable_before_memory_holds_it_and_a_refused_one_changes_nothing() raises:
    var fake = Fake()
    var store = AccountStore[Fake](fake.copy(), Accounts())
    assert_false(Bool(_change(store, _Add("alice"))))
    assert_equal(fake.commits(), UInt64(1))
    assert_true(fake.accounts() == _with(List[String]("alice")))
    assert_true(store.snapshot() == _with(List[String]("alice")))

    assert_false(Bool(_change(store, _Same())))
    assert_equal(fake.commits(), UInt64(1), "a change that changes nothing writes nothing")

    var taken = _change(store, _Add("alice"))
    assert_equal(taken.value().kind, AccountsError.TAKEN)
    assert_equal(fake.commits(), UInt64(1), "a refused edit commits nothing")

    fake.fail()
    var failed = _change(store, _Add("bob"))
    assert_equal(failed.value().kind, AccountsError.IO)
    assert_true(store.snapshot() == _with(List[String]("alice")))
    assert_true(fake.accounts() == _with(List[String]("alice")))
    fake.heal()
    assert_false(Bool(_change(store, _Add("bob"))))
    assert_true(store.snapshot() == _with(List[String]("alice", "bob")))


# Proves: `user` reads one user from memory, none for a name that is not one, and a copy of the store shares the held accounts.
# Catches: a copy that holds accounts of its own, so a user made through one is unknown to the other.
def test_a_user_is_read_by_name_and_a_copy_of_the_store_shares_what_it_holds() raises:
    var fake = Fake()
    var store = AccountStore[Fake](fake.copy(), Accounts())
    assert_false(Bool(store.user("alice")))
    assert_false(Bool(_change(store, _Add("alice"))))
    assert_equal(store.user("alice").value().name, "alice")
    assert_false(Bool(store.user("bob")))


# Proves: a store started over what the backend holds (a restart) reads the accounts that were made, and a fresh store over an empty backend holds none.
# Catches: a restart that starts with no users while the database holds them.
def test_a_restart_reloads_what_the_backend_holds() raises:
    var fake = Fake()
    var first = AccountStore[Fake](fake.copy(), Accounts())
    assert_false(Bool(_change(first, _Add("alice"))))
    var restarted = AccountStore[Fake](fake.copy(), fake.accounts())
    assert_true(restarted.snapshot() == _with(List[String]("alice")))
    var empty = AccountStore[Fake](Fake(), Accounts())
    assert_true(empty.snapshot().is_empty())


# Proves: a change takes in the accounts the backend read afresh before it judges the change, so a store whose memory is older than the backend's refuses
# to make a user the backend already holds (`TAKEN`), and `refresh` takes in what the backend holds when it moved on without this store.
# Catches: two coordinators over one database that each make the same user, and a refresh that stays stale.
def test_a_change_reads_afresh_and_refresh_takes_in_what_the_backend_holds() raises:
    var fake = Fake()
    var fresh = Fresh()
    fresh.accounts = Optional[Accounts](_with(List[String]("alice")))
    fake.hold_edits(fresh^, Optional[UInt64]())
    var store = AccountStore[Fake](fake.copy(), Accounts())
    assert_equal(len(store.stale()), 0)
    assert_true(store.snapshot().is_empty())
    store.refresh()
    assert_true(store.snapshot() == _with(List[String]("alice")))
    var behind = AccountStore[Fake](fake.copy(), Accounts())
    var refused = _change(behind, _Add("alice"))
    assert_equal(refused.value().kind, AccountsError.TAKEN)
    assert_false(Bool(_change(behind, _Add("bob"))))
    assert_equal(len(behind.snapshot().users()), 2)


# Proves: a store whose backend cannot begin an edit refuses the change with `IO` and leaves memory as it was, and a refresh that cannot read leaves memory
# as it was too.
# Catches: a change made over a store that is lost, and a refresh that clears memory when the backend is unreachable.
def test_a_store_that_cannot_begin_or_read_keeps_what_it_held() raises:
    var fake = Fake()
    var store = AccountStore[Fake](fake.copy(), _with(List[String]("alice")))
    fake.refuse_begin(store_failure())
    assert_equal(_change(store, _Add("bob")).value().kind, AccountsError.IO)
    fake.heal()
    fake.refuse_reads(store_failure())
    store.refresh()
    assert_equal(len(store.snapshot().users()), 1)
    fake.heal()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
