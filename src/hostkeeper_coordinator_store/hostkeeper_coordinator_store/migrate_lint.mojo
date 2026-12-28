# =============================================================================
# migrate_lint.mojo -- the migration lint: the statement splitter and its rules.
# =============================================================================
#
# The port of the pure half of crates/hostkeeper-coordinator/src/store/postgres/migrate.rs: `statements` (the
# tokenizer), `lint` (a migration only adds), `hot` (what a migration may do to a table every heartbeat of a running
# coordinator uses) and the `hot_tables()`. The lint reads text; it is a review guard for what ships, not a security
# boundary. The refusal texts are the Rust ones word for word.
#
# Two differences from the Rust: words are upper-cased for ASCII letters only (Rust upper-cases every letter, so a
# quoted name with a non-ASCII letter is compared in its own case here; no keyword or hot table has one), and an
# `ADD COLUMN` that names no column (`ADD COLUMN IF NOT EXISTS` at the end of a statement) is accepted where the Rust
# indexes past the end of the statement and panics.
# =============================================================================

def hot_tables() -> List[String]:
    """The tables a running coordinator touches in every heartbeat or decision: on one of them that the migration did
    not create, `hot` takes nothing but a column added with no default or a constant one."""
    var out = List[String]()
    out.append("fleet_orders")
    out.append("fleet_hosts")
    out.append("state_versions")
    out.append("rollout_gate")
    return out^


comptime DELETES_ROWS = "-- deletes-rows:"
"""The start of the line by which a migration says it removes rows (`lint`)."""

comptime WHAT_ENDS_TRANSACTION = "a statement that ends the transaction"
comptime WHAT_DROP = "a DROP"
comptime WHAT_TRUNCATE = "a TRUNCATE"
comptime WHAT_DELETE = "a DELETE"
comptime WHAT_RENAME = "a RENAME"
comptime WHAT_TYPE = "a column type change"
comptime WHAT_NOT_NULL = "a NOT NULL column added without a default"
comptime WHAT_OTHER = "a change other than ADD COLUMN of"
comptime WHAT_COLUMN = "a column with more than a type, NOT NULL and a constant default added to"
comptime WHAT_INDEX = "an index build on"
comptime WHAT_REWRITE = "a rewrite of"

def _not_constant(word: String) -> Bool:
    """Whether `word` is one of SQL's value functions, which are not constants though they take no parentheses."""
    return (
        word == "CURRENT_DATE"
        or word == "CURRENT_TIME"
        or word == "CURRENT_TIMESTAMP"
        or word == "LOCALTIME"
        or word == "LOCALTIMESTAMP"
        or word == "CURRENT_USER"
        or word == "CURRENT_ROLE"
        or word == "SESSION_USER"
        or word == "SYSTEM_USER"
        or word == "USER"
        or word == "CURRENT_SCHEMA"
        or word == "CURRENT_CATALOG"
    )


def _added_column_word(word: String) -> Bool:
    """The words that may follow a column's type when it is added to a hot table."""
    return word == "DEFAULT" or word == "NOT" or word == "NULL" or word == "COLLATE"


comptime _NEWLINE = 10
comptime _SINGLE = 39
comptime _DOUBLE = 34
comptime _DASH = 45
comptime _SLASH = 47
comptime _STAR = 42
comptime _SEMICOLON = 59
comptime _DOLLAR = 36
comptime _DOT = 46
comptime _UNDERSCORE = 95
comptime _OPEN = 40
comptime _CLOSE = 41
comptime _COMMA = 44


def _word_char(c: Int) -> Bool:
    return (
        (c >= 48 and c <= 57)
        or (c >= 65 and c <= 90)
        or (c >= 97 and c <= 122)
        or c == _UNDERSCORE
        or c == _DOT
    )


def _upper(word: String) -> String:
    """`word` with its ASCII letters upper-cased."""
    var out = String()
    for c in word.codepoints():
        var v = Int(c.to_u32())
        if v >= 97 and v <= 122:
            out += chr(v - 32)
        else:
            out += chr(v)
    return out^


def _flush(mut word: String, mut current: List[String]):
    if word.byte_length() > 0:
        current.append(_upper(word))
        word = String()


def statements(sql: String) -> List[List[String]]:
    """The statements of `sql`, each a list of its upper-cased words: comments (`--` and nested `/* */`) and quoted
    text dropped, a quoted name kept as a word and a name with its schema (`a.b`) as one word, the bodies of
    dollar-quoted text kept as words of their own statements, so a function body is read too.
    """
    var cps = List[Int]()
    for c in sql.codepoints():
        cps.append(Int(c.to_u32()))
    var n = len(cps)
    var out = List[List[String]]()
    var current = List[String]()
    var word = String()
    var i = 0
    while i < n:
        var c = cps[i]
        i += 1
        if c == _DASH and i < n and cps[i] == _DASH:
            _flush(word, current)
            while i < n:
                var d = cps[i]
                i += 1
                if d == _NEWLINE:
                    break
        elif c == _SLASH and i < n and cps[i] == _STAR:
            # A block comment, nested as the server nests them, separates words and is not read.
            _flush(word, current)
            i += 1
            var depth = 1
            while depth > 0 and i < n:
                var d = cps[i]
                i += 1
                if d == _STAR and i < n and cps[i] == _SLASH:
                    i += 1
                    depth -= 1
                elif d == _SLASH and i < n and cps[i] == _STAR:
                    i += 1
                    depth += 1
        elif c == _SINGLE:
            _flush(word, current)
            while i < n:
                var q = cps[i]
                i += 1
                if q == _SINGLE:
                    if i < n and cps[i] == _SINGLE:
                        i += 1
                    else:
                        break
        elif c == _DOUBLE:
            # A quoted name is a word, or the part of one (`"hostkeeper"."fleet_orders"`).
            while i < n:
                var q = cps[i]
                i += 1
                if q == _DOUBLE:
                    if i < n and cps[i] == _DOUBLE:
                        i += 1
                    else:
                        break
                word += chr(q)
        elif c == _SEMICOLON or c == _DOLLAR:
            # A `;`, and a dollar quote's tag, end the statement they follow.
            _flush(word, current)
            out.append(current^)
            current = List[String]()
        elif _word_char(c):
            word += chr(c)
        elif c == _OPEN or c == _CLOSE or c == _COMMA:
            _flush(word, current)
            current.append(chr(c))
        else:
            _flush(word, current)
    _flush(word, current)
    out.append(current^)
    var kept = List[List[String]]()
    for statement in out:
        if len(statement) > 0:
            kept.append(statement.copy())
    return kept^


def _has(words: List[String], w: String) -> Bool:
    for x in words:
        if x == w:
            return True
    return False


def _may_delete(sql: String) -> Bool:
    """Whether a line of `sql` starts `-- deletes-rows:` (no trimming)."""
    var bytes = sql.as_bytes()
    var want = DELETES_ROWS.as_bytes()
    var n = len(bytes)
    var m = len(want)
    var start = 0
    while start <= n:
        if start + m <= n:
            var same = True
            for k in range(m):
                if bytes[start + k] != want[k]:
                    same = False
                    break
            if same:
                return True
        var next = start
        while next < n and bytes[next] != UInt8(_NEWLINE):
            next += 1
        start = next + 1
    return False


def lint(sql: String) -> Optional[String]:
    """The first statement of `sql` that takes something away or ends the transaction, as what it is; `None` when
    every statement only adds.
    """
    var may_delete = _may_delete(sql)
    for words in statements(sql):
        var first = words[0]
        if (
            first == "COMMIT"
            or first == "ROLLBACK"
            or first == "SAVEPOINT"
            or first == "ABORT"
            or first == "RELEASE"
        ):
            return Optional[String](String(WHAT_ENDS_TRANSACTION))
        if first == "DROP":
            return Optional[String](String(WHAT_DROP))
        if first == "TRUNCATE":
            return Optional[String](String(WHAT_TRUNCATE))
        if first == "DELETE" and not may_delete:
            return Optional[String](String(WHAT_DELETE))
        if first == "ALTER":
            if _has(words, "RENAME"):
                return Optional[String](String(WHAT_RENAME))
            if _has(words, "DROP"):
                return Optional[String](String(WHAT_DROP))
            if _has(words, "TYPE"):
                return Optional[String](String(WHAT_TYPE))
            var not_null = False
            for k in range(len(words) - 1):
                if words[k] == "NOT" and words[k + 1] == "NULL":
                    not_null = True
            if _has(words, "ADD") and not_null and not _has(words, "DEFAULT"):
                return Optional[String](String(WHAT_NOT_NULL))
    return Optional[String]()


struct HotRefusal(Copyable, Movable):
    """What `hot` refuses and the table of `hot_tables()` it is refused on."""

    var what: String
    var table: String

    def __init__(out self, what: String, table: String):
        self.what = what.copy()
        self.table = table.copy()


def _hot_table(word: String) -> Optional[String]:
    """The table of `word` when it is one of `hot_tables()`, its schema's name dropped."""
    var bare = word
    var dot = -1
    var bytes = word.as_bytes()
    for k in range(len(bytes)):
        if bytes[k] == UInt8(_DOT):
            dot = k
    if dot >= 0:
        bare = String(word[byte = dot + 1 :])
    var lowered = String()
    for c in bare.codepoints():
        var v = Int(c.to_u32())
        if v >= 65 and v <= 90:
            lowered += chr(v + 32)
        else:
            lowered += chr(v)
    for table in hot_tables():
        if table == lowered:
            return Optional[String](table)
    return Optional[String]()


def _named_at(words: List[String], at: Int) -> Int:
    """The index of the word that names the table from `at` on: `IF EXISTS`, `IF NOT EXISTS` and `ONLY` skipped."""
    var k = at
    while k < len(words):
        var w = words[k]
        if w == "IF" or w == "NOT" or w == "EXISTS" or w == "ONLY":
            k += 1
        else:
            break
    return k


@fieldwise_init
struct _Span(Copyable, Movable):
    var start: Int
    var end: Int


def _split_actions(words: List[String], lo: Int) -> List[_Span]:
    """The parts of `words` from `lo` on between the commas that are not inside parentheses."""
    var out = List[_Span]()
    var depth = 0
    var start = lo
    for k in range(lo, len(words)):
        var w = words[k]
        if w == "(":
            depth += 1
        elif w == ")":
            if depth > 0:
                depth -= 1
        elif w == "," and depth == 0:
            out.append(_Span(start, k))
            start = k + 1
    out.append(_Span(start, len(words)))
    return out^


def _is_constraint(word: String) -> Bool:
    """Whether `word` starts what a column added to a hot table may not have."""
    return (
        word == "CHECK"
        or word == "UNIQUE"
        or word == "PRIMARY"
        or word == "REFERENCES"
        or word == "CONSTRAINT"
        or word == "GENERATED"
    )


def _added_column(words: List[String], span: _Span) -> Optional[String]:
    """What is refused of the action `span` of an `ALTER TABLE` of a hot table: `None` for a column added with no
    default or a constant one, and nothing else after its type but `NOT NULL`, `NULL` or a collation.
    """
    var other = Optional[String](String(WHAT_OTHER))
    if span.start >= span.end or words[span.start] != "ADD":
        return other^
    var at = span.start + 1
    if at < span.end:
        var w = words[at]
        if w == "COLUMN":
            at += 1
        elif (
            w == "CONSTRAINT"
            or w == "PRIMARY"
            or w == "UNIQUE"
            or w == "CHECK"
            or w == "FOREIGN"
            or w == "EXCLUDE"
        ):
            return other^
    else:
        return other^
    # `IF NOT EXISTS`, the column's name, then its type: the words up to the first that says more about the column.
    var first = _named_at(words, at) + 1
    if first > span.end:
        first = span.end
    var after_type = span.end
    for k in range(first, span.end):
        var w = words[k]
        if _added_column_word(w) or _is_constraint(w):
            after_type = k
            break
    var serial = False
    for k in range(first, after_type):
        if "SERIAL" in words[k]:
            serial = True
    var not_constant = False
    for k in range(after_type, span.end):
        var w = words[k]
        if _is_constraint(w) or w == "(" or _not_constant(w):
            not_constant = True
    if serial or not_constant:
        return Optional[String](String(WHAT_COLUMN))
    return Optional[String]()


def _position(words: List[String], at: Int, w: String) -> Int:
    """The index in `words` of the first `w` from `at` on, or -1."""
    for k in range(at, len(words)):
        if words[k] == w:
            return k
    return -1


def _created_here(created: List[String], table: Optional[String]) -> Optional[String]:
    if table:
        for c in created:
            if c == table.value():
                return Optional[String]()
    return table.copy()


def _at(words: List[String], k: Int) -> Optional[String]:
    if k < len(words):
        return _hot_table(words[k])
    return Optional[String]()


def hot(sql: String) -> Optional[HotRefusal]:
    """The first statement of `sql` that rewrites one of `hot_tables()`, or builds an index on it, when `sql` did not
    create it: what it is, and the table. `None` when there is none.

    Every statement is read from each of its words on: the DDL of a dollar-quoted body (`DO $$ BEGIN ALTER TABLE ...`)
    is read where it starts, not only as a statement's first words.
    """
    var all = statements(sql)
    var created = List[String]()
    for words in all:
        for at in range(len(words)):
            if words[at] != "CREATE":
                continue
            var table = _position(words, at, "TABLE")
            if table < 0:
                continue
            var found = _at(words, _named_at(words, table + 1))
            if found:
                created.append(found.value())
    for words in all:
        for at in range(len(words)):
            var first = words[at]
            if first == "ALTER" and at + 1 < len(words) and words[at + 1] == "TABLE":
                var named = _named_at(words, at + 2)
                var table = _created_here(created, _at(words, named))
                if table:
                    for span in _split_actions(words, named + 1):
                        var what = _added_column(words, span)
                        if what:
                            return Optional[HotRefusal](HotRefusal(what.value(), table.value()))
            elif first == "CREATE" and _position(words, at, "INDEX") >= 0:
                var on = _position(words, at, "ON")
                if on >= 0:
                    var table = _created_here(created, _at(words, _named_at(words, on + 1)))
                    if table:
                        return Optional[HotRefusal](HotRefusal(String(WHAT_INDEX), table.value()))
            elif first == "CLUSTER" or first == "REINDEX" or first == "VACUUM":
                for k in range(at, len(words)):
                    var table = _created_here(created, _at(words, k))
                    if table:
                        return Optional[HotRefusal](HotRefusal(String(WHAT_REWRITE), table.value()))
    return Optional[HotRefusal]()
