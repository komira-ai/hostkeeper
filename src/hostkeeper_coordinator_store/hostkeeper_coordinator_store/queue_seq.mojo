# =============================================================================
# queue_seq.mojo -- the number a desired version is set under.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/postgres/queue_seq.rs (docs/design/coordinator-multi-instance.md,
# sections 5.1, 5.2 and 16): the queue of the services that wait for their turn to roll is ordered by `desired.set_seq`
# or `group_desired.set_seq`, taken from `desired_seq`, with the version it was taken for in `set_for`. The columns are
# in none of the part's table descriptors, so a row's write never lists them and a change of any other column keeps
# them; they are written by exactly two things:
#
# - `stamps`, in the transaction of a commit of the desired state, for each desired version the commit sets or changes (a
#   rollback is a change). Memory does not know the numbers just taken, so a coordinator that made the commit forgets
#   its copy's version and reads the part again before it next answers.
# - `restamp`, at start, for the rows a release before wrote or changed, which knows neither column.
#
# A load reads the numbers with the rows of the desired part (`read`) into `Held.seqs`; the files hold none of them.
#
# Differences from the Rust code: a failed statement raises `Fail` (the text of the client's error and whether the
# session is closed); `Held.seqs` is a `SeqMap`; the `Moved` tuple is a struct.
# =============================================================================

from db_postgres.wire.pg_types import PgValue

from hostkeeper_coordinator_store.desired import Held, SeqMap
from hostkeeper_coordinator_store.pg_error import Fail
from hostkeeper_coordinator_store.rows import Stmt, null_at
from hostkeeper_coordinator_store.session import Session, bool_at, int8_at, text_at
from hostkeeper_wire.version import Version


struct Moved(Copyable, Equatable, Movable, Writable):
    """The row a desired version was set for: its group (none for an ungrouped service), its service, and the
    version."""

    var group: Optional[String]
    var service: String
    var version: String

    def __init__(out self, var group: Optional[String], var service: String, var version: String):
        self.group = group^
        self.service = service^
        self.version = version^

    def __eq__(self, other: Self) -> Bool:
        if self.service != other.service or self.version != other.version:
            return False
        if self.group:
            return Bool(other.group) and self.group.value() == other.group.value()
        return not other.group

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.group:
            writer.write(self.group.value(), "/")
        writer.write(self.service, " ", self.version)


def moved(before: Held, after: Held) -> List[Moved]:
    """The desired versions `after` sets or changes from `before`: new, or not the version `before` held (a rollback to
    the last good version is a change). The ungrouped services first, then each group's packages, in key order."""
    var out = List[Moved]()
    for i in range(len(after.desired)):
        var service = after.desired.key_at(i)
        var now = after.desired.value_at(i)
        var was = before.desired.get(service)
        if not was or not (was.value().version == now.version):
            out.append(Moved(Optional[String](), service^, now.version.as_str()))
    for i in range(len(after.host_groups.groups)):
        var name = after.host_groups.groups.key_at(i)
        var group = after.host_groups.groups.value_at(i)
        var held = before.host_groups.groups.get(name)
        for j in range(len(group.desired)):
            var package = group.desired.key_at(j)
            var now = group.desired.value_at(j)
            var was = Optional[Version]()
            if held:
                var found = held.value().desired.get(package)
                if found:
                    was = Optional[Version](found.value().version.copy())
            if not was or not (was.value() == now.version):
                out.append(Moved(Optional[String](name), package^, now.version.as_str()))
    return out^


def stamped(before: Held, after: Held) -> Bool:
    """Whether a commit from `before` to `after` takes a number (`stamps` is not empty)."""
    return len(moved(before, after)) > 0


def stamps(before: Held, after: Held) -> List[Stmt]:
    """The statements that number each desired version the commit from `before` to `after` sets or changes, to run after
    the rows are written: one number each, taken only when the row's `set_for` is not already the version."""
    var out = List[Stmt]()
    for one in moved(before, after):
        var params = List[PgValue]()
        if one.group:
            params.append(PgValue.text(one.group.value().copy()))
            params.append(PgValue.text(one.service.copy()))
            params.append(PgValue.text(one.version.copy()))
            out.append(
                Stmt(
                    String(
                        "UPDATE group_desired SET set_seq = nextval('desired_seq'), set_for = $3 "
                        "WHERE host_group = $1 AND service = $2 AND set_for IS DISTINCT FROM $3"
                    ),
                    params^,
                )
            )
        else:
            params.append(PgValue.text(one.service.copy()))
            params.append(PgValue.text(one.version.copy()))
            out.append(
                Stmt(
                    String(
                        "UPDATE desired SET set_seq = nextval('desired_seq'), set_for = $2 "
                        "WHERE service = $1 AND set_for IS DISTINCT FROM $2"
                    ),
                    params^,
                )
            )
    return out^


def read(mut session: Session) raises Fail -> SeqMap:
    """Every number the rows hold, by (group, service), in the transaction `session` is in.

    Raises `Fail`: the client's error."""
    var rows = session.query(
        "SELECT NULL::text, service, set_seq FROM desired WHERE set_seq IS NOT NULL "
        "UNION ALL "
        "SELECT host_group, service, set_seq FROM group_desired WHERE set_seq IS NOT NULL",
        List[PgValue](),
    )
    var out = SeqMap()
    for r in range(rows.__len__()):
        var group = Optional[String]()
        if not null_at(rows, r, 0):
            group = Optional[String](text_at(rows, r, 0))
        _ = out.insert(group, text_at(rows, r, 1), int8_at(rows, r, 2))
    return out^


def UNNUMBERED() -> List[String]:
    """The rows to number at start, in the order the release before queued them: the ungrouped services by name, which
    that release never queued, so they take the lowest numbers; then each package of each group by the group's last
    change, the group's name, the package's place in the group's list and its name. A package the group no longer lists,
    which no queue holds, comes last in its group."""
    var out = List[String]()
    out.append(
        String(
            "SELECT NULL::text, service FROM desired "
            "WHERE set_seq IS NULL OR set_for IS DISTINCT FROM version ORDER BY service"
        )
    )
    out.append(
        String(
            'SELECT g.host_group, g.service FROM group_desired g JOIN host_groups h ON h."name" = g.host_group '
            "LEFT JOIN host_group_packages p ON p.host_group = g.host_group AND p.service = g.service "
            "WHERE g.set_seq IS NULL OR g.set_for IS DISTINCT FROM g.version "
            "ORDER BY h.at_unix, g.host_group, coalesce(p.position, 9223372036854775807), g.service"
        )
    )
    return out^


def restamp(mut session: Session) raises Fail -> Bool:
    """Numbers, at start, every desired version a release before set without a number: raises `desired_seq` to at least
    the highest number held, then gives each row with no number, or whose `set_for` is not its `version` (a release
    before changed it), a new one in the order of the release before's queue (`UNNUMBERED`), and moves the desired
    part's version on when it numbered any. In one transaction that holds the gate, so no commit of a desired version
    numbers meanwhile; run after the shared lock is held and before the part is loaded. A second start finds nothing to
    number and changes nothing. True when it numbered a row.

    Raises `Fail`: the client's error; nothing is changed."""
    session.batch("BEGIN")
    var numbered: Bool
    try:
        numbered = _restamp_held(session)
    except fail:
        _rollback(session)
        raise fail.copy()
    session.batch("COMMIT")
    return numbered


def _rollback(mut session: Session):
    """Ends the failed transaction. A session that cannot roll back is broken, and its caller drops it."""
    try:
        session.batch("ROLLBACK")
    except:
        pass


def _restamp_held(mut session: Session) raises Fail -> Bool:
    """`restamp` in the transaction `session` is in."""
    _ = session.query_one("SELECT 1 FROM rollout_gate WHERE id = 1 FOR UPDATE", List[PgValue]())
    var held = session.query_one(
        "SELECT greatest((SELECT max(set_seq) FROM desired), (SELECT max(set_seq) FROM group_desired))",
        List[PgValue](),
    )
    var taken = session.query_one("SELECT last_value, is_called FROM desired_seq", List[PgValue]())
    var last = Int64(0)
    if bool_at(taken, 0, 1):
        last = int8_at(taken, 0, 0)
    if not null_at(held, 0, 0):
        var highest = int8_at(held, 0, 0)
        if highest > last:
            var args = List[PgValue]()
            args.append(PgValue.int8(highest))
            _ = session.query_one("SELECT setval('desired_seq', $1)", args^)
    var numbered = False
    var tables = List[String]()
    tables.append("desired")
    tables.append("group_desired")
    var queries = UNNUMBERED()
    var set = "SET set_seq = nextval('desired_seq'), set_for = version"
    for t in range(len(queries)):
        var rows = session.query(queries[t], List[PgValue]())
        for r in range(rows.__len__()):
            var service = text_at(rows, r, 1)
            var args = List[PgValue]()
            if null_at(rows, r, 0):
                args.append(PgValue.text(service^))
                _ = session.execute(
                    String("UPDATE ") + tables[t] + " " + set + " WHERE service = $1", args^
                )
            else:
                args.append(PgValue.text(text_at(rows, r, 0)))
                args.append(PgValue.text(service^))
                _ = session.execute(
                    String("UPDATE ") + tables[t] + " " + set + " WHERE host_group = $1 AND service = $2", args^
                )
            numbered = True
    if numbered:
        _ = session.execute(
            "UPDATE state_versions SET version = version + 1 WHERE part = 'desired'", List[PgValue]()
        )
    return numbered
