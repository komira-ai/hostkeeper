# =============================================================================
# test_rows_maintenance.mojo -- the maintenance runs of the operations state as rows, and back.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/maintenance_rows_tests.rs:
# `the_sample_runs_round_trip_through_their_rows`,
# `the_rows_of_a_run_and_of_a_host_hold_the_values_by_name_and_null_for_none`,
# `the_archive_a_run_checks_is_a_nullable_column_that_reads_back`,
# `runs_and_hosts_read_back_in_their_positions_not_in_key_order`,
# `a_time_above_the_largest_the_database_keeps_is_refused_when_written`,
# `a_run_row_this_build_cannot_read_is_refused_naming_the_run_and_the_reason` and
# `a_host_row_this_build_cannot_read_is_refused_naming_the_run_the_host_and_the_reason`.
#
# Differences from the Rust tests: a refusal is compared with the text `String(OpsError)` gives (the Rust `to_string`);
# the two descriptors and the stable sort have a test of their own (`Table` is a function here, not a constant).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.errors import StoreError
from hostkeeper_coordinator_store.maintenance_runs import Act, Kind, Run, RunHost, Skip, Step, sample_runs
from hostkeeper_coordinator_store.rows import KeyVal, Rows, Tables, Val, rows_in
from hostkeeper_coordinator_store.rows_maintenance import (
    hosts_table,
    insert_runs,
    runs_of,
    runs_table,
    sort_order,
)

comptime ARCHIVE = "abababababababababababababababababababababababababababababababab"
"""The SHA-256 of the Xcode archive the run `_full` checks."""


def _key(a: String) -> List[KeyVal]:
    return [KeyVal.text(a)]


def _key2(a: String, b: String) -> List[KeyVal]:
    return [KeyVal.text(a), KeyVal.text(b)]


def _s(text: String) -> Val:
    return Val.text(text)


def _names_of(names: List[String]) -> Val:
    return Val.texts(names.copy())


def _rows_of(runs: List[Run]) raises -> Tables:
    var tables = Tables()
    insert_runs(runs, tables)
    return tables^


def _row(tables: Tables, table: String, key: List[KeyVal]) -> List[Val]:
    return rows_in(tables, table).get(key).value().copy()


def _host(
    id: String,
    group: String,
    step: Step,
    since: UInt64,
    kinds: List[Kind],
    applied: List[Kind],
    skipped: Optional[Skip],
    reason: String,
    offered: UInt32,
    baked: UInt32,
    queued: Optional[Act],
    order_try: UInt64,
) -> RunHost:
    var host = RunHost(id, step, since)
    host.host_group = group
    host.kinds = kinds.copy()
    host.applied = applied.copy()
    host.skipped_because = skipped.copy()
    host.reason = reason
    host.offered_again = offered
    host.baked_beats = baked
    host.queued = queued.copy()
    host.order_try = order_try
    return host^


def _full(id: String) -> Run:
    """A run with every optional value set, and two hosts."""
    var run = Run(id, "patch run", "alice", 1_900_000_000)
    run.kinds = [Kind.MACOS, Kind.XCODE]
    run.host_ids = ["h1", "h2"]
    run.host_group = "web"
    run.window_start_unix = 1_900_000_005
    run.window_end_unix = 1_900_000_900
    run.batch = Optional[UInt32](3)
    run.drain_deadline_secs = Optional[UInt64](600)
    run.take_last_host = True
    run.cancelled_unix = Optional[UInt64](1_900_000_100)
    run.xcode_sha256 = String(ARCHIVE)
    run.hosts.append(
        _host(
            "h2", "web", Step.DONE, 1_900_000_050, [Kind.MACOS], [Kind.MACOS], Optional[Skip](), "", 0, 3,
            Optional[Act](), 0,
        )
    )
    run.hosts.append(
        _host(
            "h1", "", Step.SKIPPED, 0, [Kind.XCODE, Kind.MACOS], List[Kind](), Optional[Skip](Skip.EXCLUDED), "why", 4,
            0, Optional[Act](Act.PUT_BACK), 3,
        )
    )
    return run^


def _bare(id: String) -> Run:
    """A run with nothing optional set and one bare host."""
    var run = Run(id, "r", "bob", 1_900_000_001)
    run.hosts.append(
        _host("h3", "", Step.WAITING, 0, List[Kind](), List[Kind](), Optional[Skip](), "", 0, 0, Optional[Act](), 0)
    )
    return run^


def _set(mut tables: Tables, table: String, key: List[KeyVal], column: Int, value: Val):
    """Edits one column of one row of `table`."""
    var rows = rows_in(tables, table)
    var values = rows.get(key).value().copy()
    values[column] = value.copy()
    _ = rows.insert(key.copy(), values^)
    _ = tables.insert(table, rows^)


def _set_run(mut tables: Tables, column: Int, value: Val):
    _set(tables, "maintenance_runs", _key("run-a"), column, value)


def _set_host(mut tables: Tables, column: Int, value: Val):
    _set(tables, "maintenance_hosts", _key2("run-a", "h2"), column, value)


def _refused(tables: Tables) -> String:
    """What reading the runs of `tables` says: the refusal's text, or `accepted`."""
    try:
        _ = runs_of(tables)
    except e:
        return String(e)
    return String("accepted")


def _two() raises -> Tables:
    """The rows of `_full("run-a")` and `_bare("run-b")`."""
    return _rows_of([_full("run-a"), _bare("run-b")])


def test_the_sample_runs_round_trip_through_their_rows() raises:
    """Proves: the runs the core's sample holds are written as rows and read back equal, and a state with no run has two
    empty tables and reads back as no run, as does a database without them.

    Catches: a field of a run or of a host's turn that a row drops or garbles."""
    var runs = sample_runs()
    assert_true(runs_of(_rows_of(runs)) == runs)
    var none = _rows_of(List[Run]())
    assert_equal(len(rows_in(none, "maintenance_runs")), 0)
    assert_equal(len(rows_in(none, "maintenance_hosts")), 0)
    assert_true(none.get("maintenance_runs"))
    assert_true(none.get("maintenance_hosts"))
    assert_equal(len(runs_of(none)), 0)
    assert_equal(len(runs_of(Tables())), 0)


def test_the_rows_of_a_run_and_of_a_host_hold_the_values_by_name_and_null_for_none() raises:
    """Proves: a run with every value set is one row of `maintenance_runs` (kinds and hosts by name, the window, batch,
    drain deadline, cancel and position as numbers) and each of its hosts one row of `maintenance_hosts` (step and skip by
    name, an empty group `NULL`, its offers after a deferral and its bake as numbers, a queued act by its name and `NULL`
    for none, and the last order try as a number), a run that checks an Xcode archive has its SHA-256 as text, and a run
    with nothing set has `NULL` for its group, batch, drain deadline, cancel and archive, and an empty list for its kinds
    and hosts.

    Catches: a value stored as a zero or an empty text where the run left it out, and a name written other than the one
    the file writes."""
    var tables = _two()
    var run_a = _row(tables, "maintenance_runs", _key("run-a"))
    var want_a = List[Val]()
    want_a.append(_names_of(["macos", "xcode"]))
    want_a.append(_names_of(["h1", "h2"]))
    want_a.append(_s("web"))
    want_a.append(Val.integer(1_900_000_005))
    want_a.append(Val.integer(1_900_000_900))
    want_a.append(Val.integer(3))
    want_a.append(Val.integer(600))
    want_a.append(Val.boolean(True))
    want_a.append(_s("patch run"))
    want_a.append(_s("alice"))
    want_a.append(Val.integer(1_900_000_000))
    want_a.append(Val.integer(1_900_000_100))
    want_a.append(Val.integer(0))
    want_a.append(_s(ARCHIVE))
    assert_true(run_a == want_a)
    var want_b = List[Val]()
    want_b.append(_names_of(List[String]()))
    want_b.append(_names_of(List[String]()))
    want_b.append(Val.null())
    want_b.append(Val.integer(0))
    want_b.append(Val.integer(0))
    want_b.append(Val.null())
    want_b.append(Val.null())
    want_b.append(Val.boolean(False))
    want_b.append(_s("r"))
    want_b.append(_s("bob"))
    want_b.append(Val.integer(1_900_000_001))
    want_b.append(Val.null())
    want_b.append(Val.integer(1))
    want_b.append(Val.null())
    assert_true(_row(tables, "maintenance_runs", _key("run-b")) == want_b)
    var want_h2 = List[Val]()
    want_h2.append(_s("web"))
    want_h2.append(_s("done"))
    want_h2.append(Val.integer(1_900_000_050))
    want_h2.append(_names_of(["macos"]))
    want_h2.append(_names_of(["macos"]))
    want_h2.append(Val.null())
    want_h2.append(_s(""))
    want_h2.append(Val.integer(0))
    want_h2.append(Val.integer(0))
    want_h2.append(Val.integer(3))
    want_h2.append(Val.null())
    want_h2.append(Val.integer(0))
    assert_true(_row(tables, "maintenance_hosts", _key2("run-a", "h2")) == want_h2)
    var want_h1 = List[Val]()
    want_h1.append(Val.null())
    want_h1.append(_s("skipped"))
    want_h1.append(Val.integer(0))
    want_h1.append(_names_of(["xcode", "macos"]))
    want_h1.append(_names_of(List[String]()))
    want_h1.append(_s("excluded"))
    want_h1.append(_s("why"))
    want_h1.append(Val.integer(1))
    want_h1.append(Val.integer(4))
    want_h1.append(Val.integer(0))
    want_h1.append(_s("put_back"))
    want_h1.append(Val.integer(3))
    assert_true(_row(tables, "maintenance_hosts", _key2("run-a", "h1")) == want_h1)
    var h3 = _row(tables, "maintenance_hosts", _key2("run-b", "h3"))
    assert_true(h3[5] == Val.null())
    assert_true(h3[10] == Val.null())
    assert_true(h3[11] == Val.integer(0))
    assert_equal(len(rows_in(tables, "maintenance_hosts")), 3)


def test_the_archive_a_run_checks_is_a_nullable_column_that_reads_back() raises:
    """Proves: the SHA-256 of the archive a run checks is column `xcode_sha256` of its row, `NULL` for a run that checks
    none, and a row whose column is `NULL` (as one written before `0032` has it) reads as a run with an empty
    `xcode_sha256`, while a row with the text reads it back.

    Catches: an archive dropped by the rows (a probe run that checks nothing after a restart), or an empty text read where
    a run named none."""
    var run = _bare("run-a")
    assert_true(_row(_rows_of([run.copy()]), "maintenance_runs", _key("run-a"))[13] == Val.null())
    run.xcode_sha256 = String(ARCHIVE)
    var tables = _rows_of([run.copy()])
    assert_true(_row(tables, "maintenance_runs", _key("run-a"))[13] == _s(ARCHIVE))
    assert_equal(runs_of(tables)[0].xcode_sha256, String(ARCHIVE))
    var before = tables.copy()
    _set_run(before, 13, Val.null())
    assert_equal(runs_of(before)[0].xcode_sha256, "")


def test_runs_and_hosts_read_back_in_their_positions_not_in_key_order() raises:
    """Proves: the runs read back in the order they are held and each run's hosts in theirs, not in the order of the keys
    the rows sort by.

    Catches: runs or hosts read back in id order, which would list a farm's runs and order its hosts differently after a
    restart."""
    var runs: List[Run] = [_full("run-b"), _bare("run-a")]
    var tables = _rows_of(runs)
    var rows = rows_in(tables, "maintenance_runs")
    assert_true(rows.key_at(0) == _key("run-a"))
    assert_true(rows.key_at(1) == _key("run-b"))
    var back = runs_of(tables)
    assert_true(back == runs)
    assert_equal(back[0].hosts[0].host_id, "h2")
    assert_equal(back[0].hosts[1].host_id, "h1")


def test_a_time_above_the_largest_the_database_keeps_is_refused_when_written() raises:
    """Proves: a time above the largest `bigint` is refused when the rows are made, naming the counter.

    Catches: a time wrapped to a negative number in the database."""
    var want = "database:counter: 18446744073709551615 is above the largest counter the database keeps"
    var run = _bare("run-a")
    run.scheduled_unix = UInt64.max
    var host_run = _bare("run-a")
    host_run.hosts[0].since_unix = UInt64.max
    var tried = _bare("run-a")
    tried.hosts[0].order_try = UInt64.max
    var window = _bare("run-a")
    window.window_end_unix = UInt64.max
    var cancelled = _bare("run-a")
    cancelled.cancelled_unix = Optional[UInt64](UInt64.max)
    var cases = [run^, host_run^, tried^, window^, cancelled^]
    for i in range(len(cases)):
        var refused = False
        var scratch = Tables()
        try:
            insert_runs([cases[i].copy()], scratch)
        except e:
            refused = True
            assert_equal(String(e), want)
        assert_true(refused)


def test_a_run_row_this_build_cannot_read_is_refused_naming_the_run_and_the_reason() raises:
    """Proves: a run row this build cannot read is refused at load naming `database:maintenance_runs`, the run and the
    reason: a kind it does not know, kinds that are not a list, a hosts column that is not a list, a group that is not
    text, a negative counter, a counter that is not a number, a batch above `u32::MAX`, a `take_last_host` that is not a
    boolean, a reason or author that is missing, and a position that is not a number; and the largest try and the largest
    batch are read.

    Catches: a load less strict than a start on the files, which would run a schedule this build cannot read."""
    var at = "database:maintenance_runs: the row run-a: "
    var at_host = "database:maintenance_hosts: the row run-a/h2: "
    var t = _two()
    _set_run(t, 0, _names_of(["macos", "weekly"]))
    assert_equal(_refused(t), at + '"weekly" is not a maintenance kind')
    t = _two()
    _set_run(t, 0, _s("macos"))
    assert_equal(_refused(t), at + "a column is not a list of texts")
    t = _two()
    _set_run(t, 1, Val.null())
    assert_equal(_refused(t), at + "a column is not a list of texts")
    t = _two()
    _set_run(t, 2, Val.integer(1))
    assert_equal(_refused(t), at + "a column is not text")
    t = _two()
    _set_run(t, 3, Val.integer(-1))
    assert_equal(_refused(t), at + "a counter is negative")
    t = _two()
    _set_run(t, 4, _s("later"))
    assert_equal(_refused(t), at + "a counter is not a number")
    t = _two()
    _set_run(t, 5, Val.integer(Int64(UInt32.max) + 1))
    assert_equal(_refused(t), at + "the batch is too large")
    t = _two()
    _set_run(t, 6, Val.integer(-5))
    assert_equal(_refused(t), at + "a counter is negative")
    t = _two()
    _set_run(t, 7, _s("yes"))
    assert_equal(_refused(t), at + "a column is not a boolean")
    t = _two()
    _set_run(t, 8, Val.null())
    assert_equal(_refused(t), at + "a column that is required is empty")
    t = _two()
    _set_run(t, 9, Val.null())
    assert_equal(_refused(t), at + "a column that is required is empty")
    t = _two()
    _set_run(t, 12, _s("first"))
    assert_equal(_refused(t), at + "a position is not a number")
    t = _two()
    _set_run(t, 13, Val.integer(1))
    assert_equal(_refused(t), at + "a column is not text")
    t = _two()
    _set_host(t, 10, _s("nap"))
    assert_equal(_refused(t), at_host + '"nap" is not an act queued for a host')
    t = _two()
    _set_host(t, 10, Val.integer(1))
    assert_equal(_refused(t), at_host + "a column is not text")
    t = _two()
    _set_host(t, 11, Val.integer(-1))
    assert_equal(_refused(t), at_host + "a counter is negative")
    t = _two()
    _set_host(t, 11, Val.null())
    assert_equal(_refused(t), at_host + "a counter is not a number")
    var ok = _rows_of([_full("run-a")])
    _set_host(ok, 10, _s("retry"))
    _set_host(ok, 11, Val.integer(Int64.max))
    var queued = runs_of(ok)[0].hosts[0].copy()
    assert_true(queued.queued.value() == Act.RETRY)
    assert_equal(queued.order_try, UInt64(Int64.max))
    _set_run(ok, 5, Val.integer(Int64(UInt32.max)))
    assert_equal(runs_of(ok)[0].batch.value(), UInt32.max)


def test_a_host_row_this_build_cannot_read_is_refused_naming_the_run_the_host_and_the_reason() raises:
    """Proves: a host row this build cannot read is refused at load naming `database:maintenance_hosts`, the run and the
    host and the reason: a step it does not know, a missing step, a reason for leaving it out it does not know, kinds or
    applied kinds it does not know, a counter that is negative, a position that is not a number, an offer count or a bake
    above `u32::MAX` or below 0 (`u32::MAX` itself is read), and a host of a run no row holds.

    Catches: a host's turn read as another step than the one stored, and a host row kept for a run that is gone."""
    var at = "database:maintenance_hosts: the row run-a/h2: "
    var t = _two()
    _set_host(t, 1, _s("sleeping"))
    assert_equal(_refused(t), at + '"sleeping" is not a step of a host\'s turn')
    t = _two()
    _set_host(t, 1, Val.null())
    assert_equal(_refused(t), at + "a column that is required is empty")
    t = _two()
    _set_host(t, 5, _s("lazy"))
    assert_equal(_refused(t), at + '"lazy" is not why a host is left out')
    t = _two()
    _set_host(t, 3, _names_of(["tea"]))
    assert_equal(_refused(t), at + '"tea" is not a maintenance kind')
    t = _two()
    _set_host(t, 4, _names_of(["macos", "tea"]))
    assert_equal(_refused(t), at + '"tea" is not a maintenance kind')
    t = _two()
    _set_host(t, 2, Val.integer(-1))
    assert_equal(_refused(t), at + "a counter is negative")
    t = _two()
    _set_host(t, 7, Val.null())
    assert_equal(_refused(t), at + "a position is not a number")
    for column in range(8, 10):
        t = _two()
        _set_host(t, column, Val.integer(Int64(UInt32.max) + 1))
        assert_equal(_refused(t), at + "a count is above what a host's turn keeps")
        t = _two()
        _set_host(t, column, Val.integer(-1))
        assert_equal(_refused(t), at + "a counter is negative")
    var ok = _rows_of([_full("run-a")])
    _set_host(ok, 8, Val.integer(Int64(UInt32.max)))
    _set_host(ok, 9, Val.integer(Int64(UInt32.max)))
    var largest = runs_of(ok)[0].hosts[0].copy()
    assert_equal(largest.offered_again, UInt32.max)
    assert_equal(largest.baked_beats, UInt32.max)
    t = _two()
    var runs = rows_in(t, "maintenance_runs")
    _ = runs.remove(_key("run-a"))
    _ = t.insert("maintenance_runs", runs^)
    assert_equal(
        _refused(t), "database:maintenance_hosts: the row run-a/h1: no run holds the host's turn"
    )


def test_the_descriptors_name_the_tables_and_their_columns_in_order() raises:
    """Proves: the two descriptors name `0029`'s tables with the columns the rows are written in, so a row's values line
    up with the columns of its table, and `sort_order` is a stable sort by position.

    Catches: a column moved or renamed in a descriptor, which the rows of the other tests would carry into the wrong
    column, and a sort that reorders equal positions."""
    assert_equal(
        runs_table().select(),
        "SELECT run_id, kinds, host_ids, host_group, window_start_unix, window_end_unix, batch, drain_deadline_secs,"
        " take_last_host, reason, by_name, scheduled_unix, cancelled_unix, position, xcode_sha256 FROM maintenance_runs"
        " ORDER BY run_id",
    )
    assert_equal(
        hosts_table().select(),
        "SELECT run_id, host_id, host_group, step, since_unix, kinds, applied, skipped_because, reason, position,"
        " offered_again, baked_beats, queued, order_try FROM maintenance_hosts ORDER BY run_id, host_id",
    )
    var order = sort_order([Int64(3), Int64(1), Int64(3), Int64(-2), Int64(1)])
    assert_true(order == [3, 1, 4, 0, 2])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
