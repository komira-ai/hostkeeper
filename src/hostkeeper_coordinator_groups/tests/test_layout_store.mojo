# =============================================================================
# test_layout_store.mojo -- the layout store commits a change before memory holds it.
# =============================================================================
#
# Ports `a_store_commits_a_change_before_memory_holds_it` of crates/hostkeeper-coordinator/src/layout_tests.rs over a store on the
# fake backend, with an edit of each kind the store sees (a row added, a name put, a row removed). The closure of the Rust
# `change` is a `LayoutEdit` struct here (see layout_store.mojo).
#
# Not ported: `a_store_over_a_file_survives_a_restart_and_refuses_a_bad_file` (the files backend, Decision D5). Two cases have
# no Rust counterpart: a store that hears of a commit of unknown outcome that landed (`take_landed`, in
# `test_a_landed_commit_is_taken_into_memory_over_what_memory_changed`), and `refresh`, which the Rust `LayoutStore` has as
# `pub(crate)` and tests through the coordinator.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.commit import Commit, Landing, Owned, Pair
from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.edit import Fresh
from hostkeeper_coordinator_store.fake import Fake, store_failure
from hostkeeper_coordinator_store.layout import Layout
from hostkeeper_coordinator_store.layout_types import Row

from hostkeeper_coordinator_groups.layout_edit import with_name, with_next_row, without_row
from hostkeeper_coordinator_groups.layout_store import LayoutEdit, LayoutStore, volatile_layout
from hostkeeper_coordinator_groups.testing_layout import kind_of


struct NextRow(LayoutEdit):
    var row: Optional[Row]

    def __init__(out self):
        self.row = Optional[Row]()

    def apply(mut self, held: Layout) raises LayoutError -> Layout:
        var made = with_next_row(held)
        self.row = Optional[Row](made.kept.copy())
        return made.layout.copy()


struct PutName(LayoutEdit):
    var name: String

    def __init__(out self, name: String):
        self.name = name.copy()

    def apply(mut self, held: Layout) raises LayoutError -> Layout:
        return with_name(held, self.name)


struct DropRow(LayoutEdit):
    var id: String

    def __init__(out self, id: String):
        self.id = id.copy()

    def apply(mut self, held: Layout) raises LayoutError -> Layout:
        return without_row(held, self.id)


def _max(a: UInt64, b: UInt64) -> UInt64:
    if a > b:
        return a
    return b


# Proves: a store changes the layout by committing it first: a change the backend refuses leaves memory as it was, a change that
# leaves the layout as it was writes nothing, and an edit that refuses is its own refusal and writes nothing either.
# Catches: memory that holds a layout the disk does not, so a restart loses a placement.
def test_a_store_commits_a_change_before_memory_holds_it() raises:
    var fake = Fake()
    var store = LayoutStore[Fake].over(fake.copy(), Layout())
    var add = NextRow()
    store.change(add)
    assert_equal(add.row.value().id, "row-1")
    assert_true(fake.layout() == store.snapshot())
    var commits = fake.commits()

    var name = PutName(String("Lab"))
    store.change(name)
    commits = _max(fake.commits(), commits)
    var again = PutName(String("Lab"))
    store.change(again)
    assert_equal(fake.commits(), commits)

    var refused = Optional[LayoutError]()
    try:
        var drop = DropRow(String("row-9"))
        store.change(drop)
    except e:
        refused = Optional[LayoutError](e^)
    assert_equal(kind_of(refused), Int(LayoutError.UNKNOWN_ROW))
    assert_equal(fake.commits(), commits)

    fake.fail()
    var failed = Optional[LayoutError]()
    try:
        var more = NextRow()
        store.change(more)
    except e:
        failed = Optional[LayoutError](e^)
    assert_equal(kind_of(failed), Int(LayoutError.IO))
    assert_equal(len(store.snapshot().row_list()), 1)
    fake.heal()
    var last = NextRow()
    store.change(last)
    assert_equal(len(store.snapshot().row_list()), 2)
    assert_true(volatile_layout().snapshot().is_empty())


# Proves: a change takes in the layout the backend read afresh before it judges the change, so a store whose memory is older than
# the backend's adds the row after the backend's; `refresh` takes in what the backend holds when it moved on without this store.
# Catches: a change made on a layout memory read before another instance changed it, and a refresh that stays stale.
def test_a_change_reads_afresh_and_refresh_takes_in_what_the_backend_holds() raises:
    var fake = Fake()
    var held = with_next_row(Layout()).layout.copy()
    var fresh = Fresh()
    fresh.layout = Optional[Layout](held.copy())
    fake.hold_edits(fresh^, Optional[UInt64]())
    var store = LayoutStore[Fake].over(fake.copy(), Layout())
    assert_true(store.snapshot().is_empty())
    store.refresh()
    assert_true(store.snapshot() == held)
    var stale = LayoutStore[Fake].over(fake.copy(), Layout())
    var add = NextRow()
    stale.change(add)
    assert_equal(add.row.value().id, "row-2")
    assert_equal(len(stale.snapshot().row_list()), 2)


# Proves: a store whose backend cannot begin an edit refuses the change with the backend's error and leaves memory as it was, and
# a refresh that cannot read leaves memory as it was too.
# Catches: a change made over a store that is lost, and a refresh that clears memory when the backend is unreachable.
def test_a_store_that_cannot_begin_or_read_keeps_what_it_held() raises:
    var fake = Fake()
    var store = LayoutStore[Fake].over(fake.copy(), with_next_row(Layout()).layout.copy())
    fake.refuse_begin(store_failure())
    var refused = Optional[LayoutError]()
    try:
        var more = NextRow()
        store.change(more)
    except e:
        refused = Optional[LayoutError](e^)
    assert_equal(kind_of(refused), Int(LayoutError.IO))
    fake.heal()
    fake.refuse_reads(store_failure())
    store.refresh()
    assert_equal(len(store.snapshot().row_list()), 1)
    fake.heal()


def _landing(landed: Bool, before: Layout, after: Layout) -> Landing:
    """The commit of unknown outcome that changed the layout `before` to `after`."""
    var change = Commit()
    change.layout = Optional[Pair[Layout]](Pair[Layout](before.copy(), after.copy()))
    return Landing(String("tx-1"), landed, Optional[Owned](Owned(change^)))


# Proves: a store that hears a commit of unknown outcome landed takes its layout into memory, with what memory changed since laid
# over it (a row added after the commit stays beside the name the commit put); a commit that did not land, and one that landed
# without a layout, leave memory as it was.
# Catches: a store that keeps a layout older than the one the database holds, one that loses a change memory made after the
# commit, and one that takes in a change that never landed.
def test_a_landed_commit_is_taken_into_memory_over_what_memory_changed() raises:
    var one_row = with_next_row(Layout()).layout.copy()
    var named = with_name(one_row, String("Lab"))
    var two_rows = with_next_row(one_row).layout.copy()
    var store = LayoutStore[Fake].over(Fake(), two_rows.copy())

    store.take_landed(_landing(False, one_row, named))
    assert_true(store.snapshot() == two_rows)
    store.take_landed(Landing(String("tx-2"), True, Optional[Owned](Owned(Commit()))))
    assert_true(store.snapshot() == two_rows)

    store.take_landed(_landing(True, one_row, named))
    assert_true(store.snapshot() == with_name(two_rows, String("Lab")))
    assert_equal(len(store.snapshot().row_list()), 2)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
