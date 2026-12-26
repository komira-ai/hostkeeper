# =============================================================================
# test_prerequisites.mojo -- the host prerequisites: the known ones, the
# grammar of a name, a set of names and its digest.
# =============================================================================
#
# The port of crates/hostkeeper-wire/src/prerequisites_tests.rs, with the
# orderings and the equality of the types Rust derives.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_wire.prerequisites import (
    KNOWN,
    MAX_NAME_BYTES,
    MAX_PREREQUISITES,
    Prerequisite,
    PrerequisiteSetError,
    check_set,
    digest,
    is_name,
)

comptime EMPTY_DIGEST = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _names(a: String, b: String = "", c: String = "") -> List[String]:
    """The names given, as a list: `b` and `c` only when not empty."""
    var out = List[String]()
    out.append(a)
    if b != "":
        out.append(b)
    if c != "":
        out.append(c)
    return out^


def _error(names: List[String]) raises -> PrerequisiteSetError:
    """The refusal `names` is read with as a set; raises when it is a set."""
    var caught = Optional[PrerequisiteSetError]()
    try:
        check_set(names)
    except e:
        caught = Optional[PrerequisiteSetError](e)
    if not caught:
        raise Error("read as a set of prerequisites")
    return caught.take()


def test_every_known_prerequisite_is_read_from_its_name() raises:
    # Every known prerequisite is read back from its own name, and the Command Line Tools apply to macOS and not to
    # Linux. Catches a name that does not round-trip, and a platform flag the wrong way round.
    var known = KNOWN()
    for i in range(len(known)):
        var parsed = Prerequisite.parse(known[i].name())
        assert_true(Bool(parsed))
        assert_true(parsed.value() == known[i])
        assert_true(is_name(known[i].name()))
    var clt = Prerequisite.XCODE_COMMAND_LINE_TOOLS
    assert_equal(clt.name(), "xcode-command-line-tools")
    assert_true(clt.on_macos())
    assert_false(clt.on_linux())
    assert_false(Bool(Prerequisite.parse("xcode-command-line-tool")))
    assert_false(Bool(Prerequisite.parse("")))


def test_each_linux_prerequisite_is_its_package_name_and_applies_to_linux_only() raises:
    # Each Linux prerequisite is read from its package's name and named by it again, keeps the grammar of a name,
    # applies to Linux and not to macOS, and is known; a name one letter off is not one. Catches a new name left out
    # of KNOWN (the coordinator would refuse it), or one that a Mac would try to install.
    var names = List[String]()
    var members = List[Prerequisite]()
    names.append("crun")
    members.append(Prerequisite.CRUN)
    names.append("fuse3")
    members.append(Prerequisite.FUSE3)
    names.append("ipmitool")
    members.append(Prerequisite.IPMITOOL)
    names.append("nftables")
    members.append(Prerequisite.NFTABLES)
    names.append("uidmap")
    members.append(Prerequisite.UIDMAP)
    names.append("xfsprogs")
    members.append(Prerequisite.XFSPROGS)
    var known = KNOWN()
    for i in range(len(names)):
        var parsed = Prerequisite.parse(names[i])
        assert_true(Bool(parsed))
        assert_true(parsed.value() == members[i])
        assert_equal(members[i].name(), names[i])
        assert_true(is_name(names[i]))
        assert_true(members[i].on_linux())
        assert_false(members[i].on_macos())
        var listed = False
        for k in range(len(known)):
            if known[k] == members[i]:
                listed = True
        assert_true(listed)
    assert_false(Bool(Prerequisite.parse("crun3")))
    assert_false(Bool(Prerequisite.parse("fuse")))


def test_known_is_in_the_order_of_the_names_and_fits_a_set() raises:
    # KNOWN lists every prerequisite once, in the order of their names, and fits in one set. The prerequisites order
    # as their names do. Catches a name added out of order or twice, or a vocabulary larger than a set may hold.
    var known = KNOWN()
    var expected = List[String]()
    expected.append("crun")
    expected.append("fuse3")
    expected.append("ipmitool")
    expected.append("nftables")
    expected.append("uidmap")
    expected.append("xcode-command-line-tools")
    expected.append("xfsprogs")
    assert_equal(len(known), len(expected))
    var names = List[String]()
    for i in range(len(known)):
        assert_equal(known[i].name(), expected[i])
        assert_equal(String(known[i]), expected[i])
        names.append(known[i].name())
        for j in range(len(known)):
            assert_equal(known[i] < known[j], i < j)
            assert_equal(known[i] <= known[j], i <= j)
            assert_equal(known[i] > known[j], i > j)
            assert_equal(known[i] >= known[j], i >= j)
            assert_equal(known[i] == known[j], i == j)
            assert_equal(known[i] != known[j], i != j)
    check_set(names)


def test_a_name_keeps_the_grammar() raises:
    # The grammar of a name at each of its edges. Catches a bound one off, a digit or a hyphen first, a trailing or
    # doubled hyphen taken, and a byte outside a-z, 0-9 and - taken.
    assert_true(is_name("a"))
    assert_true(is_name("a-1"))
    assert_true(is_name("z9"))
    assert_true(is_name(_repeat("a", MAX_NAME_BYTES)))
    var bad = List[String]()
    bad.append("")
    bad.append("1a")
    bad.append("-a")
    bad.append("a-")
    bad.append("a--b")
    bad.append("A")
    bad.append("a_b")
    bad.append("a b")
    bad.append("é")
    bad.append("a{")
    bad.append("a`")
    bad.append("a/")
    bad.append("a:")
    bad.append(_repeat("a", MAX_NAME_BYTES + 1))
    for i in range(len(bad)):
        assert_false(is_name(bad[i]))


def test_a_set_keeps_the_rules_of_a_set() raises:
    # A set is refused for too many names, a name out of the grammar or one twice, each naming the place, and the
    # empty set, a full set and an unknown well-formed name pass. Catches a rule checked in the wrong order, and a
    # place counted from 0.
    check_set(List[String]())
    check_set(_names("xcode-command-line-tools", "later-thing"))
    var full = List[String]()
    for n in range(MAX_PREREQUISITES):
        full.append("p" + String(n))
    check_set(full)
    var over = full.copy()
    over.append("p-over")
    assert_equal(_error(over), PrerequisiteSetError(PrerequisiteSetError.TOO_MANY, count=MAX_PREREQUISITES + 1))
    assert_equal(_error(_names("a", "B")), PrerequisiteSetError(PrerequisiteSetError.NAME, place=2))
    assert_equal(_error(_names("a", "b", "a")), PrerequisiteSetError(PrerequisiteSetError.TWICE, place=3, first=1))
    assert_true(
        PrerequisiteSetError(PrerequisiteSetError.NAME, place=1) != PrerequisiteSetError(PrerequisiteSetError.NAME, place=2)
    )


def test_a_refusal_has_the_rust_text() raises:
    # The refusal of each rule has the Rust crate's text word for word. Catches a reworded text.
    assert_equal(
        String(PrerequisiteSetError(PrerequisiteSetError.TWICE, place=3, first=1)), "prerequisite 3 is prerequisite 1 again"
    )
    assert_equal(
        String(PrerequisiteSetError(PrerequisiteSetError.TOO_MANY, count=17)),
        "17 prerequisites, more than the 16 a set may hold",
    )
    assert_equal(
        String(PrerequisiteSetError(PrerequisiteSetError.NAME, place=2)),
        (
            "prerequisite 2 is not a prerequisite name (1 to 64 bytes of a-z, 0-9 and -, starting with a letter, not"
            " ending with - or holding --)"
        ),
    )


def test_the_digest_is_of_the_names_in_order() raises:
    # The digest is the SHA-256 of the names each followed by a newline, so the order counts and the empty set has the
    # digest of no bytes. Catches a digest without the newlines, or one that sorts the names.
    assert_equal(digest(List[String]()), String(EMPTY_DIGEST))
    # printf 'xcode-command-line-tools\n' | sha256sum
    assert_equal(
        digest(_names("xcode-command-line-tools")), "b8bd30efc075831d9224f57d243e12171dd8df33329d22baed4034dab09a4ca3"
    )
    assert_true(digest(_names("a", "b")) != digest(_names("b", "a")))
    assert_equal(digest(_names("a")).byte_length(), 64)


def main() raises:
    test_every_known_prerequisite_is_read_from_its_name()
    test_each_linux_prerequisite_is_its_package_name_and_applies_to_linux_only()
    test_known_is_in_the_order_of_the_names_and_fits_a_set()
    test_a_name_keeps_the_grammar()
    test_a_set_keeps_the_rules_of_a_set()
    test_a_refusal_has_the_rust_text()
    test_the_digest_is_of_the_names_in_order()
    print("test_prerequisites: PASS")
