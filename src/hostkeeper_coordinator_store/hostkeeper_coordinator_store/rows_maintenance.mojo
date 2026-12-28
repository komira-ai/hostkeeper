# =============================================================================
# rows_maintenance.mojo -- the maintenance runs of the operations state as the rows of `0029`'s tables, and back.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/postgres/maintenance_rows.rs: one row of `maintenance_runs` for
# each run, in the order the runs are held, and one row of `maintenance_hosts` for each host's turn of one, in the run's
# order. A kind, a step and a reason a host is left out are written by their names; a value a run leaves out (no group,
# no batch, no drain deadline, no cancel) is `NULL`. A host's offers after a deferral and its bake are the columns
# `0030` adds, the act an operator queued for a halted host with the last try of its order those `0031` adds, and the
# SHA-256 of the Xcode archive a run of `probe` checks the column `0032` adds to `maintenance_runs`.
#
# Differences from the Rust code: the two descriptors are the functions `runs_table` and `hosts_table` (Mojo has no
# constant list of structs), `Tables` holds a table by its name as `OrderedMap[Rows]`, and the position of a run or of
# a host sorts them with a stable sort of its own (`sort_order`), as `sort_by_key` is.
# =============================================================================

from hostkeeper_coordinator_store._debug import debug_str
from hostkeeper_coordinator_store.at import At, int_of
from hostkeeper_coordinator_store.errors import OpsError, StoreError
from hostkeeper_coordinator_store.maintenance_runs import Act, Kind, Run, RunHost, Skip, Step
from hostkeeper_coordinator_store.rows import KeyVal, Rows, Table, Tables, Val, rows_in
from hostkeeper_coordinator_store.table_of import table_of


def runs_table() -> Table:
    """The table of the runs."""
    return table_of(
        "maintenance_runs",
        "run_id",
        "kinds:x host_ids:x host_group:t window_start_unix:i window_end_unix:i batch:i drain_deadline_secs:i"
        " take_last_host:b reason:t by_name:t scheduled_unix:i cancelled_unix:i position:i xcode_sha256:t",
    )


def hosts_table() -> Table:
    """The table of each host's turn of a run."""
    return table_of(
        "maintenance_hosts",
        "run_id host_id",
        "host_group:t step:t since_unix:i kinds:x applied:x skipped_because:t reason:t position:i offered_again:i"
        " baked_beats:i queued:t order_try:i",
    )


def sort_order(positions: List[Int64]) -> List[Int]:
    """The indices of `positions` in the order of their values, equal values in their own order (a stable sort, as
    `sort_by_key` is)."""
    var order = List[Int]()
    for i in range(len(positions)):
        var low = 0
        var high = len(order)
        while low < high:
            var middle = (low + high) // 2
            if positions[order[middle]] <= positions[i]:
                low = middle + 1
            else:
                high = middle
        order.insert(low, i)
    return order^


def _names(kinds: List[Kind]) -> Val:
    """`kinds` by their names."""
    var out = List[String]()
    for kind in kinds:
        out.append(kind.as_str())
    return Val.texts(out^)


def _int_or_null(n: Optional[UInt64]) raises StoreError -> Val:
    """`n` as a `bigint`, or `NULL` for none."""
    if n:
        return Val.integer(int_of(n.value()))
    return Val.null()


def _non_empty(text: String) -> Optional[String]:
    """`text`, or none for an empty one."""
    if text.byte_length() == 0:
        return Optional[String]()
    return Optional[String](text.copy())


def insert_runs(runs: List[Run], mut tables: Tables) raises StoreError:
    """Puts the rows of `runs` into `tables`, under the tables' names.

    Raises `StoreError`'s `IO`: a time or a count is above the largest the database keeps."""
    var run_rows = Rows()
    var host_rows = Rows()
    for position in range(len(runs)):
        ref run = runs[position]
        var batch = Optional[UInt64]()
        if run.batch:
            batch = Optional[UInt64](UInt64(run.batch.value()))
        var values = List[Val]()
        values.append(_names(run.kinds))
        values.append(Val.texts(run.host_ids.copy()))
        values.append(Val.text_or_null(_non_empty(run.host_group)))
        values.append(Val.integer(int_of(run.window_start_unix)))
        values.append(Val.integer(int_of(run.window_end_unix)))
        values.append(_int_or_null(batch))
        values.append(_int_or_null(run.drain_deadline_secs))
        values.append(Val.boolean(run.take_last_host))
        values.append(Val.text(run.reason))
        values.append(Val.text(run.by))
        values.append(Val.integer(int_of(run.scheduled_unix)))
        values.append(_int_or_null(run.cancelled_unix))
        values.append(Val.integer(int_of(UInt64(position))))
        values.append(Val.text_or_null(_non_empty(run.xcode_sha256)))
        _ = run_rows.insert([KeyVal.text(run.id)], values^)
        for host_position in range(len(run.hosts)):
            ref host = run.hosts[host_position]
            var skipped = Optional[String]()
            if host.skipped_because:
                skipped = Optional[String](host.skipped_because.value().as_str())
            var queued = Optional[String]()
            if host.queued:
                queued = Optional[String](host.queued.value().as_str())
            var host_values = List[Val]()
            host_values.append(Val.text_or_null(_non_empty(host.host_group)))
            host_values.append(Val.text(host.step.as_str()))
            host_values.append(Val.integer(int_of(host.since_unix)))
            host_values.append(_names(host.kinds))
            host_values.append(_names(host.applied))
            host_values.append(Val.text_or_null(skipped^))
            host_values.append(Val.text(host.reason))
            host_values.append(Val.integer(int_of(UInt64(host_position))))
            host_values.append(Val.integer(Int64(host.offered_again)))
            host_values.append(Val.integer(Int64(host.baked_beats)))
            host_values.append(Val.text_or_null(queued^))
            host_values.append(Val.integer(int_of(host.order_try)))
            _ = host_rows.insert([KeyVal.text(run.id), KeyVal.text(host.host_id)], host_values^)
    _ = tables.insert(runs_table().name, run_rows^)
    _ = tables.insert(hosts_table().name, host_rows^)


def _small(at: At, i: Int) raises OpsError -> UInt32:
    """The count of column `i` of `at`, which a run host keeps as a `u32`."""
    var n = at.count(i)
    if n > UInt64(UInt32.MAX):
        raise at.no("a count is above what a host's turn keeps")
    return UInt32(n)


def _texts(at: At, i: Int) raises OpsError -> List[String]:
    """The list of texts of column `i` of `at`."""
    if i < len(at.values) and at.values[i].kind == Val.TEXTS:
        return at.values[i].texts_value.copy()
    raise at.no("a column is not a list of texts")


def _kinds(at: At, i: Int) raises OpsError -> List[Kind]:
    """The kinds column `i` of `at` names."""
    var out = List[Kind]()
    for name in _texts(at, i):
        var kind = Kind.parse(name)
        if not kind:
            raise at.no(debug_str(name) + " is not a maintenance kind")
        out.append(kind.value())
    return out^


def _count_or_null(at: At, i: Int) raises OpsError -> Optional[UInt64]:
    """The counter of column `i` of `at`, or none for `NULL`."""
    if i < len(at.values) and at.values[i].kind == Val.NULL:
        return Optional[UInt64]()
    return Optional[UInt64](at.count(i))


def _boolean(at: At, i: Int) raises OpsError -> Bool:
    """The boolean of column `i` of `at`."""
    if i < len(at.values) and at.values[i].kind == Val.BOOL:
        return at.values[i].bool_value
    raise at.no("a column is not a boolean")


def runs_of(tables: Tables) raises OpsError -> List[Run]:
    """The runs `tables` hold, in their order: every value parsed again, a row that does not parse refused, naming its
    table and its key, and a host's row of a run no row holds refused; a table they lack reads as empty.

    Raises `OpsError.INVALID`: a row holds what this build cannot read."""
    var runs = List[Run]()
    var positions = List[Int64]()
    var host_positions = List[List[Int64]]()
    var hosts = List[List[RunHost]]()
    var run_rows = rows_in(tables, runs_table().name)
    for r in range(len(run_rows)):
        var at = At(runs_table().name, run_rows.key_at(r), run_rows.value_at(r))
        var batch_count = _count_or_null(at, 5)
        var batch = Optional[UInt32]()
        if batch_count:
            if batch_count.value() > UInt64(UInt32.MAX):
                raise at.no("the batch is too large")
            batch = Optional[UInt32](UInt32(batch_count.value()))
        var run = Run(at.key(0), String(), String(), 0)
        run.kinds = _kinds(at, 0)
        run.host_ids = _texts(at, 1)
        run.host_group = at.text(2).or_else(String())
        run.window_start_unix = at.count(3)
        run.window_end_unix = at.count(4)
        run.batch = batch^
        run.drain_deadline_secs = _count_or_null(at, 6)
        run.take_last_host = _boolean(at, 7)
        run.reason = at.required(8)
        run.by = at.required(9)
        run.scheduled_unix = at.count(10)
        run.cancelled_unix = _count_or_null(at, 11)
        run.xcode_sha256 = at.text(13).or_else(String())
        runs.append(run^)
        positions.append(at.position(12))
        host_positions.append(List[Int64]())
        hosts.append(List[RunHost]())
    var host_rows = rows_in(tables, hosts_table().name)
    for r in range(len(host_rows)):
        var at = At(hosts_table().name, host_rows.key_at(r), host_rows.value_at(r))
        var run_id = at.key(0)
        var step = at.required(1)
        var skipped_because = Optional[Skip]()
        var skipped = at.text(5)
        if skipped:
            skipped_because = Skip.parse(skipped.value())
            if not skipped_because:
                raise at.no(debug_str(skipped.value()) + " is not why a host is left out")
        var queued = Optional[Act]()
        var queued_name = at.text(10)
        if queued_name:
            queued = Act.parse(queued_name.value())
            if not queued:
                raise at.no(debug_str(queued_name.value()) + " is not an act queued for a host")
        var parsed_step = Step.parse(step)
        if not parsed_step:
            raise at.no(debug_str(step) + " is not a step of a host's turn")
        var host = RunHost(at.key(1), parsed_step.value(), 0)
        host.host_group = at.text(0).or_else(String())
        host.since_unix = at.count(2)
        host.kinds = _kinds(at, 3)
        host.applied = _kinds(at, 4)
        host.skipped_because = skipped_because^
        host.reason = at.text(6).or_else(String())
        host.offered_again = _small(at, 8)
        host.baked_beats = _small(at, 9)
        host.queued = queued^
        host.order_try = at.count(11)
        var position = at.position(7)
        var found = -1
        for k in range(len(runs)):
            if runs[k].id == run_id:
                found = k
                break
        if found < 0:
            raise at.no("no run holds the host's turn")
        host_positions[found].append(position)
        hosts[found].append(host^)
    var out = List[Run]()
    for k in sort_order(positions):
        var run = runs[k].copy()
        for h in sort_order(host_positions[k]):
            run.hosts.append(hosts[k][h].copy())
        out.append(run^)
    return out^
