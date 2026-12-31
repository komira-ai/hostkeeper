# =============================================================================
# versions.mojo -- two versions compared as a person reads them.
# =============================================================================
#
# Ports `compare_versions`, `runs` and `compare_runs` of crates/hostkeeper-daemon/src/maintenance_collect.rs (lines 382 to 430):
# versions compared by runs of ASCII digits (as numbers, leading zeros ignored, `6.10` after `6.9`) and runs of anything else (as
# bytes, run by run); a version that is a prefix of the other comes first.
#
# Deviations from the Rust:
#   * `Ordering` is an `Int`: -1, 0 or 1.
# =============================================================================


def _is_digit(b: UInt8) -> Bool:
    return b >= UInt8(ord("0")) and b <= UInt8(ord("9"))


def _runs(text: String) -> List[String]:
    """The runs of `text`: each a longest stretch of ASCII digits or of anything else."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var n = len(bytes)
    var start = 0
    while start < n:
        var digits = _is_digit(bytes[start])
        var end = start
        while end < n and _is_digit(bytes[end]) == digits:
            end += 1
        out.append(String(text[byte=start:end]))
        start = end
    return out^


def _compare_bytes(a: String, b: String) -> Int:
    var x = a.as_bytes()
    var y = b.as_bytes()
    var n = min(len(x), len(y))
    for i in range(n):
        if x[i] != y[i]:
            if x[i] < y[i]:
                return -1
            return 1
    if len(x) < len(y):
        return -1
    if len(x) > len(y):
        return 1
    return 0


def _without_zeros(text: String) -> String:
    var bytes = text.as_bytes()
    var at = 0
    while at < len(bytes) and bytes[at] == UInt8(ord("0")):
        at += 1
    return String(text[byte=at:])


def _compare_runs(a: String, b: String) -> Int:
    """Two runs: as numbers when both are digits, else as bytes (digits before anything else)."""
    var a_digits = _is_digit(a.as_bytes()[0])
    var b_digits = _is_digit(b.as_bytes()[0])
    if a_digits and b_digits:
        var x = _without_zeros(a)
        var y = _without_zeros(b)
        if x.byte_length() != y.byte_length():
            if x.byte_length() < y.byte_length():
                return -1
            return 1
        return _compare_bytes(x, y)
    if a_digits:
        return -1
    if b_digits:
        return 1
    return _compare_bytes(a, b)


def compare_versions(left: String, right: String) -> Int:
    """`left` against `right` as versions: -1 when `left` is older, 0 when they are the same, 1 when it is newer."""
    var a = _runs(left)
    var b = _runs(right)
    var i = 0
    while True:
        if i >= len(a) and i >= len(b):
            return 0
        if i >= len(a):
            return -1
        if i >= len(b):
            return 1
        var order = _compare_runs(a[i], b[i])
        if order != 0:
            return order
        i += 1
    return 0
