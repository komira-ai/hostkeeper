# =============================================================================
# words.mojo -- an argument list from its words.
# =============================================================================
#
# `List[String]("a", "b")` is not a Mojo constructor; `words("a", "b")` is the list of the Rust's `["a", "b"]` for the arguments of a
# program.
#
# Deviations from the Rust: none. Not ported: nothing of the file.
# =============================================================================


def words(*items: String) -> List[String]:
    """The list of `items`, in order."""
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i])
    return out^
