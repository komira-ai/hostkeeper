# =============================================================================
# _sort.mojo -- the key order of the Rust crate's maps, for this package alone.
# =============================================================================
#
# The Rust crate walks `BTreeMap` keys (the platforms of a target set, a
# manifest's params) in byte order; `sorted_strings` gives the same order.
# =============================================================================


def sorted_strings(items: List[String]) -> List[String]:
    """`items` in byte order, which is the order of Rust's `BTreeSet<String>` and `BTreeMap<String, _>` keys."""
    var out = items.copy()
    for i in range(1, len(out)):
        var current = out[i].copy()
        var j = i - 1
        while j >= 0 and current < out[j]:
            out[j + 1] = out[j].copy()
            j -= 1
        out[j + 1] = current^
    return out^
