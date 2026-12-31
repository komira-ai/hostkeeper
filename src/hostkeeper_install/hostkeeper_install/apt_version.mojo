# =============================================================================
# apt_version.mojo -- dpkg's grammars of a package's name and version, and its order of versions (`deb-version(7)`):
# what `apt` adds to the union grammars of `hostkeeper_release` (packages-repositories.md section 2.2, "A7 owns apt's
# grammars").
# =============================================================================
#
# The port of crates/hostkeeper-install/src/repository/apt/version.rs.
#
# Deviations from the Rust: `compare` answers an `Optional[Int]`, -1, 0 or 1, where Rust's is an `Option<Ordering>`; the
# bytes of a version are read as bytes (a byte above ASCII is in no grammar), and an epoch that does not fit 64 bits is no
# epoch.
# =============================================================================


def _is_lower(b: Int) -> Bool:
    return b >= ord("a") and b <= ord("z")


def _is_upper(b: Int) -> Bool:
    return b >= ord("A") and b <= ord("Z")


def _is_digit(b: Int) -> Bool:
    return b >= ord("0") and b <= ord("9")


def _is_alnum(b: Int) -> Bool:
    return _is_lower(b) or _is_upper(b) or _is_digit(b)


def is_package(name: String) -> Bool:
    """Whether `name` is a dpkg package name: at least two bytes of `[a-z0-9+.-]`, a letter or digit first."""
    var bytes = name.as_bytes()
    if len(bytes) < 2 or len(bytes) > 128:
        return False
    var first = Int(bytes[0])
    if not (_is_lower(first) or _is_digit(first)):
        return False
    for b in bytes:
        var c = Int(b)
        if not (_is_lower(c) or _is_digit(c) or c == ord("+") or c == ord(".") or c == ord("-")):
            return False
    return True


struct _Parts(Copyable, Movable):
    """A version's three parts."""

    var epoch: UInt64
    var upstream: String
    var revision: String

    def __init__(out self, epoch: UInt64, upstream: String, revision: String):
        self.epoch = epoch
        self.upstream = upstream.copy()
        self.revision = revision.copy()


def _parts(version: String) -> Optional[_Parts]:
    """The parts of `version`, `None` when it is not a dpkg version: `[epoch:]upstream[-revision]`, the epoch digits, the
    upstream a digit first and of `[A-Za-z0-9.+~-]`, the revision of `[A-Za-z0-9.+~]`."""
    var epoch = UInt64(0)
    var rest = version.copy()
    var colon = version.find(":").or_else(-1)
    if colon >= 0:
        var digits = String(version[byte=:colon])
        rest = String(version[byte = colon + 1 :])
        var db = digits.as_bytes()
        if len(db) == 0:
            return None
        for b in db:
            if not _is_digit(Int(b)):
                return None
            var digit = UInt64(Int(b) - ord("0"))
            if epoch > (UInt64(0xFFFFFFFFFFFFFFFF) - digit) // 10:
                return None
            epoch = epoch * 10 + digit
    var upstream = rest.copy()
    var revision = String()
    var dash = rest.rfind("-").or_else(-1)
    if dash >= 0:
        upstream = String(rest[byte=:dash])
        revision = String(rest[byte = dash + 1 :])
        if revision.byte_length() == 0:
            return None
    var ub = upstream.as_bytes()
    if len(ub) == 0 or not _is_digit(Int(ub[0])):
        return None
    for b in ub:
        var c = Int(b)
        if not (_is_alnum(c) or c == ord(".") or c == ord("+") or c == ord("~") or c == ord("-")):
            return None
    for b in revision.as_bytes():
        var c = Int(b)
        if not (_is_alnum(c) or c == ord(".") or c == ord("+") or c == ord("~")):
            return None
    return Optional[_Parts](_Parts(epoch, upstream, revision))


def is_version(version: String) -> Bool:
    """Whether `version` is a dpkg version of at most 128 bytes."""
    return version.byte_length() <= 128 and Bool(_parts(version))


def _weight(byte: Int) -> Int:
    """The weight of one byte of a non-digit run (-1 for none, the end of the text): `~` before everything, the end next,
    then letters, then every other byte."""
    if byte < 0:
        return 0
    if byte == ord("~"):
        return -1
    if _is_digit(byte):
        return 0
    if _is_lower(byte) or _is_upper(byte):
        return byte
    return byte + 256


def _at(bytes: Span[UInt8, _], i: Int) -> Int:
    """The byte at `i`, or -1 past the end."""
    if i < len(bytes):
        return Int(bytes[i])
    return -1


def _compare_part(a: String, b: String) -> Int:
    """dpkg's comparison of two upstream versions or two revisions: -1, 0 or 1."""
    var x = a.as_bytes()
    var y = b.as_bytes()
    var i = 0
    var j = 0
    while i < len(x) or j < len(y):
        while (_at(x, i) >= 0 and not _is_digit(_at(x, i))) or (_at(y, j) >= 0 and not _is_digit(_at(y, j))):
            var wx = _weight(_at(x, i))
            var wy = _weight(_at(y, j))
            if wx != wy:
                if wx < wy:
                    return -1
                return 1
            i += 1
            j += 1
        while _at(x, i) == ord("0"):
            i += 1
        while _at(y, j) == ord("0"):
            j += 1
        var first = 0
        while _is_digit(_at(x, i)) and _is_digit(_at(y, j)):
            if first == 0:
                if _at(x, i) < _at(y, j):
                    first = -1
                elif _at(x, i) > _at(y, j):
                    first = 1
            i += 1
            j += 1
        if _is_digit(_at(x, i)):
            return 1
        if _is_digit(_at(y, j)):
            return -1
        if first != 0:
            return first
    return 0


def compare(a: String, b: String) -> Optional[Int]:
    """The order of two dpkg versions, -1, 0 or 1; `None` when either is not one."""
    var left = _parts(a)
    var right = _parts(b)
    if not left or not right:
        return None
    if left.value().epoch != right.value().epoch:
        if left.value().epoch < right.value().epoch:
            return Optional[Int](-1)
        return Optional[Int](1)
    var upstream = _compare_part(left.value().upstream, right.value().upstream)
    if upstream != 0:
        return Optional[Int](upstream)
    return Optional[Int](_compare_part(left.value().revision, right.value().revision))
