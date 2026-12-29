# =============================================================================
# test_migrate_lint.mojo -- the migration lint: a migration only adds.
# =============================================================================
#
# The port of the tests of crates/hostkeeper-coordinator/src/store/postgres/migrate_tests.rs other than
# `the_shipped_migrations_are_unchanged` (that one is tests/test_migrate_pinned.mojo): the refusals of `lint`, the
# `-- deletes-rows:` line, the header rule, the numbering, and the hot-table rule with its 23 fixtures. Every refusal
# text is compared whole. Rust's `Box::leak` of a `format!` is a plain String here.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.migrate import (
    MigrationError,
    OlderReleases,
    Shipped,
    checked,
    migration,
    shipped,
)
from hostkeeper_coordinator_store.migrate_lint import hot, hot_tables, lint, statements

comptime REFUSE = "-- older-releases: refuse\n"
comptime OK = "-- older-releases: refuse\nSELECT 1;"
comptime COLUMN = "a column with more than a type, NOT NULL and a constant default added to"
comptime OTHER = "a change other than ADD COLUMN of"


def _refused(sql: String) -> String:
    """The text `migration(1, "test", sql)` is refused with, or `accepted`."""
    try:
        _ = migration(1, "test", sql)
    except e:
        return String(e)
    return String("accepted")


def _what(statement: String) -> String:
    return "migration 1 (test): " + statement + " is refused; a migration only adds"


def _lint_is(sql: String, want: String) raises:
    var found = lint(sql)
    assert_true(Bool(found), msg=sql)
    assert_equal(found.value(), want, msg=sql)


def _lint_accepts(sql: String) raises:
    assert_false(Bool(lint(sql)), msg=sql)


@fieldwise_init
struct LintCase(Copyable, Movable):
    var sql: String
    var what: String


# Proves the lint refuses each statement that takes something away or ends the transaction, by the exact text that says
# which, and accepts the statements that only add; words in comments and quoted text are not taken for keywords, and a
# statement inside a dollar-quoted body is read. Catches a migration that drops, renames, retypes, truncates or deletes,
# adds a NOT NULL column an older release cannot fill, or commits the runner's transaction early.
def test_the_migration_lint_refuses_a_drop_and_a_rename() raises:
    var cases = List[LintCase]()
    cases.append(LintCase("DROP TABLE t;", "a DROP"))
    cases.append(LintCase("drop index i;", "a DROP"))
    cases.append(LintCase("ALTER TABLE t RENAME TO u;", "a RENAME"))
    cases.append(LintCase("ALTER TABLE t RENAME COLUMN a TO b;", "a RENAME"))
    cases.append(LintCase("ALTER TABLE t DROP COLUMN c;", "a DROP"))
    cases.append(LintCase("ALTER TABLE t ALTER COLUMN c TYPE bigint;", "a column type change"))
    cases.append(LintCase("TRUNCATE t;", "a TRUNCATE"))
    cases.append(LintCase("DELETE FROM t;", "a DELETE"))
    cases.append(LintCase("ALTER TABLE t ADD COLUMN c int NOT NULL;", "a NOT NULL column added without a default"))
    cases.append(LintCase("COMMIT;", "a statement that ends the transaction"))
    cases.append(LintCase("ROLLBACK;", "a statement that ends the transaction"))
    cases.append(LintCase("SAVEPOINT s;", "a statement that ends the transaction"))
    cases.append(LintCase("ABORT;", "a statement that ends the transaction"))
    cases.append(LintCase("RELEASE s;", "a statement that ends the transaction"))
    cases.append(LintCase("CREATE FUNCTION f() RETURNS void LANGUAGE sql AS $$ DROP TABLE t; $$;", "a DROP"))
    assert_equal(len(cases), 15)
    for c in cases:
        _lint_is(c.sql, c.what)
    for c in cases:
        assert_equal(_refused(REFUSE + c.sql), _what(c.what), msg=c.sql)

    var accepted = List[String]()
    accepted.append("CREATE TABLE t (a int NOT NULL, b text);")
    accepted.append("ALTER TABLE t ADD COLUMN c int NOT NULL DEFAULT 0;")
    accepted.append("ALTER TABLE t ADD COLUMN c int;")
    accepted.append("ALTER TABLE t ADD COLUMN c int CHECK (NOT (c IS NULL OR c = 1));")
    accepted.append("ALTER TABLE t ALTER COLUMN c SET DEFAULT 1;")
    accepted.append("CREATE INDEX i ON t (a, lower(b)) WHERE a > 1 - 1;")
    accepted.append("-- DROP TABLE t\nSELECT 1;")
    accepted.append("SELECT 'DROP TABLE t; DELETE FROM t';")
    accepted.append("SELECT 'it''s a DROP', \"TRUNCATE\", \"say \"\"DELETE\"\"\";")
    accepted.append("SELECT 1 -- COMMIT;\n;")
    accepted.append("SELECT 'unterminated")
    accepted.append("")
    for sql in accepted:
        _lint_accepts(sql)


# Proves a `DELETE` is accepted only in a migration with a line that starts `-- deletes-rows:` (a reason follows); with
# that line every other statement that takes something away is still refused, and a line that only mentions the words, or
# is not at the line's start, does not count. Catches a migration that deletes rows without saying so, and a
# deletes-rows line that lets a DROP or a TRUNCATE through.
def test_a_delete_needs_the_deletes_rows_line_and_it_lets_nothing_else_through() raises:
    var said = "-- deletes-rows: the group all\n"
    _lint_accepts(said + "DELETE FROM t WHERE a = 1;")
    _lint_is(said + "DROP TABLE t;", "a DROP")
    _lint_is(said + "TRUNCATE t;", "a TRUNCATE")
    _lint_is("DELETE FROM t;", "a DELETE")
    _lint_is("-- no deletes-rows: here\nDELETE FROM t;", "a DELETE")
    _lint_is(" -- deletes-rows: indented\nDELETE FROM t;", "a DELETE")
    # The line need not be the first, nor the only one.
    _lint_accepts("SELECT 1;\n-- deletes-rows: later\nDELETE FROM t;")
    _lint_accepts("-- deletes-rows: no newline after it")


# Proves the tokenizer's words: upper-cased, a dotted name one word, a quoted name a word with its quotes doubled to
# one, parentheses and commas words of their own, `;` and `$` ending a statement, nested block comments dropped, empty
# statements dropped. Catches a lexer that splits `a.b`, keeps comment text or reads quoted text as words.
def test_the_statement_splitter_reads_words_as_the_server_does() raises:
    var found = statements("select a.b, \"C\"\"d\" from t; -- x\n /* y /* z */ w */ drop ($$ e $$);;")
    var lines = List[String]()
    for words in found:
        var text = String()
        for w in words:
            text += "[" + w + "]"
        lines.append(text)
    assert_equal(len(lines), 4)
    assert_equal(lines[0], "[SELECT][A.B][,][C\"D][FROM][T]")
    assert_equal(lines[1], "[DROP][(]")
    assert_equal(lines[2], "[E]")
    assert_equal(lines[3], "[)]")
    assert_equal(len(statements("")), 0)
    assert_equal(len(statements(" ; -- c\n ;")), 0)


# Proves a first line that is not `-- older-releases: refuse` or `-- older-releases: may-run` (missing, other,
# misspelt, not first) is refused with the one text that names the migration; both spellings are read, with surrounding
# whitespace dropped, into the rule they name. Catches a migration that ships without saying what an older release must
# do on a database that holds it.
def test_a_migration_without_its_header_rule_is_refused() raises:
    var no_rule = "migration 1 (test): its first line is not `-- older-releases: refuse` or `-- older-releases: may-run`"
    var cases = List[String]()
    cases.append("")
    cases.append("CREATE TABLE t (a int);")
    cases.append("-- older-releases: always\nSELECT 1;")
    cases.append("-- older releases: refuse\nSELECT 1;")
    cases.append("\n-- older-releases: refuse\nSELECT 1;")
    for sql in cases:
        assert_equal(_refused(sql), no_rule, msg=sql)
    var refuse = migration(1, "test", "  -- older-releases: refuse  \nSELECT 1;")
    assert_true(refuse.older == OlderReleases(OlderReleases.REFUSE))
    var may_run = migration(2, "later", "-- older-releases: may-run\nSELECT 1;")
    assert_equal(may_run.version, 2)
    assert_equal(may_run.name, "later")
    assert_true(may_run.older == OlderReleases(OlderReleases.MAY_RUN))
    assert_equal(String(OlderReleases(OlderReleases.REFUSE)), "refuse")
    assert_equal(String(OlderReleases(OlderReleases.MAY_RUN)), "may-run")


def _entry(version: Int, name: String, sql: String) -> Shipped:
    return Shipped(version, name, sql)


def _numbering_error(set: List[Shipped]) raises -> MigrationError:
    try:
        _ = checked(set)
    except e:
        return e^
    raise Error("accepted")


# Proves numbers that do not run 1, 2, 3 and on (a gap, a repeat, a start above 1) are refused naming the pair, a
# refused migration inside a set is refused in the set, and a set that runs in order is taken in that order. Catches a
# migration numbered out of order that the runner would skip or apply twice.
def test_migrations_numbered_out_of_order_are_refused() raises:
    var gap = List[Shipped]()
    gap.append(_entry(1, "a", OK))
    gap.append(_entry(3, "c", OK))
    var gap_error = _numbering_error(gap)
    assert_true(gap_error == MigrationError(MigrationError.NUMBERING, before=1, found=3))
    assert_equal(String(gap_error), "migration 3 follows 1: the numbers run 1, 2, 3 and on")

    var repeat = List[Shipped]()
    repeat.append(_entry(1, "a", OK))
    repeat.append(_entry(1, "b", OK))
    assert_true(_numbering_error(repeat) == MigrationError(MigrationError.NUMBERING, before=1, found=1))

    var start = List[Shipped]()
    start.append(_entry(2, "b", OK))
    assert_equal(String(_numbering_error(start)), "migration 2 follows 0: the numbers run 1, 2, 3 and on")

    var bad = List[Shipped]()
    bad.append(_entry(1, "a", OK))
    bad.append(_entry(2, "b", "-- older-releases: may-run\nDROP TABLE t;"))
    assert_equal(String(_numbering_error(bad)), "migration 2 (b): a DROP is refused; a migration only adds")

    var good = List[Shipped]()
    good.append(_entry(1, "a", OK))
    good.append(_entry(2, "b", "-- older-releases: may-run\nSELECT 2;"))
    var set = checked(good)
    assert_equal(len(set), 2)
    assert_equal(set[0].version, 1)
    assert_equal(set[0].name, "a")
    assert_equal(set[0].older.as_str(), "refuse")
    assert_equal(set[1].version, 2)
    assert_equal(set[1].name, "b")
    assert_equal(set[1].older.as_str(), "may-run")


def _hot_refused(sql: String) -> Optional[Tuple[String, String]]:
    """What `hot` refuses of a migration that ends with `sql`, under a `may-run` header: what and the table."""
    var found = hot("-- older-releases: may-run\n" + sql)
    if found:
        return Optional[Tuple[String, String]]((found.value().what, found.value().table))
    return Optional[Tuple[String, String]]()


@fieldwise_init
struct HotCase(Copyable, Movable):
    var sql: String
    var what: String
    var table: String


def _fixtures() -> List[HotCase]:
    """The negative fixtures of the hot-table rule: each statement, on a table of `HOT_TABLES` that the migration did
    not create, with what it is and the table, as the lint names them."""
    var out = List[HotCase]()
    out.append(HotCase("ALTER TABLE fleet_orders ADD COLUMN c uuid DEFAULT gen_random_uuid();", COLUMN, "fleet_orders"))
    out.append(HotCase("ALTER TABLE hostkeeper.fleet_hosts ADD COLUMN c bigint DEFAULT now();", COLUMN, "fleet_hosts"))
    out.append(HotCase("ALTER TABLE \"hostkeeper\".\"state_versions\" ADD COLUMN c bigserial;", COLUMN, "state_versions"))
    out.append(HotCase("alter table only Rollout_Gate add column c int generated always as identity;", COLUMN, "rollout_gate"))
    out.append(HotCase("ALTER TABLE fleet_orders ADD COLUMN c timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP;", COLUMN, "fleet_orders"))
    out.append(HotCase("ALTER TABLE fleet_orders ADD COLUMN c int UNIQUE;", COLUMN, "fleet_orders"))
    out.append(HotCase("ALTER TABLE fleet_orders ADD COLUMN c int CHECK (c > 0);", COLUMN, "fleet_orders"))
    out.append(HotCase("ALTER TABLE fleet_orders ADD COLUMN c text REFERENCES fleet_hosts (host_id);", COLUMN, "fleet_orders"))
    out.append(HotCase("ALTER TABLE fleet_orders ADD COLUMN c int GENERATED ALWAYS AS (1) STORED;", COLUMN, "fleet_orders"))
    out.append(HotCase("ALTER TABLE fleet_orders ALTER COLUMN c SET NOT NULL;", OTHER, "fleet_orders"))
    out.append(HotCase("ALTER TABLE fleet_hosts SET LOGGED;", OTHER, "fleet_hosts"))
    out.append(HotCase("ALTER TABLE IF EXISTS fleet_hosts SET (fillfactor = 50);", OTHER, "fleet_hosts"))
    out.append(HotCase("ALTER TABLE fleet_hosts ADD CONSTRAINT k UNIQUE (host_id);", OTHER, "fleet_hosts"))
    out.append(HotCase("ALTER TABLE fleet_hosts ADD PRIMARY KEY (host_id);", OTHER, "fleet_hosts"))
    out.append(HotCase("ALTER TABLE fleet_hosts ADD COLUMN a int, ALTER COLUMN b SET DEFAULT 1;", OTHER, "fleet_hosts"))
    out.append(HotCase("CREATE INDEX ON fleet_hosts (seen_unix);", "an index build on", "fleet_hosts"))
    out.append(HotCase("create unique index if not exists i on only Fleet_Orders using btree (host_id);", "an index build on", "fleet_orders"))
    out.append(HotCase("CLUSTER fleet_orders USING fleet_orders_host;", "a rewrite of", "fleet_orders"))
    out.append(HotCase("REINDEX TABLE state_versions;", "a rewrite of", "state_versions"))
    out.append(HotCase("VACUUM FULL rollout_gate;", "a rewrite of", "rollout_gate"))
    out.append(HotCase("ALTER /* a note */ TABLE fleet_orders ADD COLUMN c uuid DEFAULT gen_random_uuid();", COLUMN, "fleet_orders"))
    out.append(HotCase("CREATE /* outer /* nested; */ still a comment */ INDEX ON fleet_hosts (seen_unix);", "an index build on", "fleet_hosts"))
    out.append(HotCase("DO $$ BEGIN ALTER TABLE fleet_orders ALTER COLUMN c TYPE bigint; END $$;", OTHER, "fleet_orders"))
    return out^


# Proves (the negative fixtures of the hot-table rule): on a table of hot_tables() that the migration did not create, the
# lint refuses a column added with a default that is not a constant, a serial or generated column, a column with a
# constraint, any other ALTER TABLE action, an index build and a rewrite, whatever the spelling of the table's name (its
# schema before it, quoted, ONLY, IF EXISTS, any case), with a block comment (nested) between its words, or inside a
# dollar-quoted DO body; each by what it is and the table, and a shipped set with one of them after it is refused at
# start with the text that names the migration and the table. Catches a migration that rewrites or indexes a table every
# heartbeat uses while a running coordinator holds it, and a lint a quoted or schema-qualified name slips past.
def test_migration_lint_refuses_a_rewrite_of_a_hot_table() raises:
    var fixtures = _fixtures()
    assert_equal(len(fixtures), 23)
    for f in fixtures:
        var found = _hot_refused(f.sql)
        assert_true(Bool(found), msg=f.sql)
        assert_equal(found.value()[0], f.what, msg=f.sql)
        assert_equal(found.value()[1], f.table, msg=f.sql)
    var set = shipped()
    var next = len(set) + 1
    set.append(_entry(next, "hot_fixture", "-- older-releases: may-run\n" + fixtures[0].sql))
    var refused = _numbering_error(set)
    assert_equal(
        String(refused),
        String("migration ")
        + String(next)
        + " (hot_fixture): a column with more than a type, NOT NULL and a constant default added to the table"
        " fleet_orders is refused; a migration on a table a running coordinator uses only adds a column with no default"
        " or a constant one",
    )
    assert_equal(len(hot_tables()), 4)


# Proves the hot-table rule takes a column added to a hot table with no default or a constant one, anything on a hot table
# the same migration creates, a new table that references a hot one, every statement on a table that is not hot, the
# words of comments and quoted text, a lone `/`, and text the lexer runs off the end of; and every migration this build
# ships passes it. Catches a rule so wide that the additive migrations it is meant to let through are refused.
def test_the_hot_table_rule_takes_a_constant_column_and_what_the_migration_creates() raises:
    var accepted = List[String]()
    accepted.append("ALTER TABLE fleet_orders ADD COLUMN c int;")
    accepted.append("ALTER TABLE fleet_orders ADD COLUMN IF NOT EXISTS c bigint NOT NULL DEFAULT 0;")
    accepted.append(
        "ALTER TABLE fleet_hosts ADD c text DEFAULT 'x' COLLATE \"C\", ADD COLUMN d boolean DEFAULT false;"
    )
    accepted.append("ALTER TABLE fleet_hosts ADD COLUMN e numeric(10, 2) DEFAULT -1.5;")
    accepted.append("ALTER TABLE hostkeeper.state_versions ADD COLUMN f text[] NOT NULL DEFAULT '{}';")
    accepted.append(
        "CREATE TABLE fleet_orders (host_id text); "
        "CREATE UNIQUE INDEX fleet_orders_host ON fleet_orders (host_id); "
        "ALTER TABLE fleet_orders ADD CONSTRAINT k CHECK (host_id <> '');"
    )
    accepted.append(
        "CREATE UNLOGGED TABLE IF NOT EXISTS hostkeeper.rollout_gate (id int); CREATE INDEX ON rollout_gate (id);"
    )
    accepted.append("CREATE TABLE fleet_tries (host_id text REFERENCES fleet_hosts (host_id));")
    accepted.append("CREATE INDEX audit_at ON audit (at_unix); ALTER TABLE audit ALTER COLUMN by_name SET NOT NULL;")
    accepted.append("ALTER TABLE fleet_orders_old SET LOGGED; CREATE INDEX ON fleet_hosts_archive (a);")
    accepted.append("-- ALTER TABLE fleet_orders SET LOGGED\nSELECT 'CREATE INDEX ON fleet_orders';")
    accepted.append("/* ALTER TABLE fleet_orders SET LOGGED; /* CLUSTER fleet_hosts; */ */ SELECT 1;")
    accepted.append("SELECT 4 / 2;")
    accepted.append("VACUUM audit; REINDEX TABLE audit;")
    accepted.append("ALTER TABLE IF EXISTS")
    accepted.append("SELECT 1; /* a comment left open")
    accepted.append("SELECT \"a name left open")
    accepted.append("DO $$ BEGIN CREATE TABLE fleet_orders (a int); CREATE INDEX ON fleet_orders (a); END $$;")
    accepted.append("")
    for sql in accepted:
        assert_false(Bool(_hot_refused(sql)), msg=sql)
    for entry in shipped():
        assert_false(Bool(hot(entry.sql)), msg=entry.name)


# Proves an `ADD COLUMN` that names no column, at the end of a statement on a hot table, is read as a column added with
# nothing more (accepted) and `ADD COLUMN` alone is accepted too, while `ADD` alone is a change other than ADD COLUMN. Catches a lint that
# runs off the end of the statement; the Rust indexes past the end there and panics.
def test_an_add_column_with_no_name_does_not_run_off_the_statement() raises:
    assert_false(Bool(_hot_refused("ALTER TABLE fleet_orders ADD COLUMN IF NOT EXISTS")))
    assert_false(Bool(_hot_refused("ALTER TABLE fleet_orders ADD COLUMN")))
    var found = _hot_refused("ALTER TABLE fleet_orders ADD")
    assert_true(Bool(found))
    assert_equal(found.value()[0], OTHER)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
