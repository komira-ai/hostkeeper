# =============================================================================
# table_of.mojo -- a table descriptor written as two short specs.
# =============================================================================
#
# The Rust code writes each `Table` as a constant with `keys: &[("service", KeyTy::Text), ...]` and `values: &[(..)]`
# (store/postgres/state.rs, groups.rs, maintenance_rows.rs). Mojo has no constant lists of structs, so a descriptor is
# made by `table_of` from the same names: the key columns as `service version` (text) or `position:i` (int), and the
# other columns as `name:t` (text), `name:i` (bigint), `name:b` (boolean), `name:j` (jsonb) or `name:x` (text list).
# =============================================================================

from hostkeeper_coordinator_store.rows import Col, KeyCol, KeyTy, Table, Ty


def _words(spec: String) -> List[String]:
    var out = List[String]()
    for word in spec.split(" "):
        if word.byte_length() > 0:
            out.append(String(word))
    return out^


def _split(word: String) -> List[String]:
    """`name:letter` as the name and the letter; a word without a letter has the letter `t`."""
    var parts = List[String]()
    for part in word.split(":"):
        parts.append(String(part))
    if len(parts) < 2:
        parts.append(String("t"))
    return parts^


def column_type(letter: String) -> Ty:
    """The type a spec letter names: `i` bigint, `b` boolean, `j` jsonb, `x` text list, any other letter text."""
    if letter == "i":
        return Ty.INT
    if letter == "b":
        return Ty.BOOL
    if letter == "j":
        return Ty.JSON
    if letter == "x":
        return Ty.TEXTS
    return Ty.TEXT


def table_of(name: String, keys: String, values: String) -> Table:
    """The table `name` whose key columns `keys` spells and whose other columns `values` spells."""
    var key_columns = List[KeyCol]()
    for word in _words(keys):
        var parts = _split(word)
        key_columns.append(KeyCol(parts[0].copy(), KeyTy.INT if parts[1] == "i" else KeyTy.TEXT))
    var columns = List[Col]()
    for word in _words(values):
        var parts = _split(word)
        columns.append(Col(parts[0].copy(), column_type(parts[1])))
    return Table(name, key_columns^, columns^)
