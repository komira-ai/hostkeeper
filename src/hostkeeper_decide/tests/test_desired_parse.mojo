# =============================================================================
# test_desired_parse.mojo -- the desired state read from JSON: the limits it names, the defaults it fills in and the
# states it refuses.
# =============================================================================
#
# The port of `a_desired_state_reads_every_limit_and_defaults_the_rest` and `a_desired_state_that_is_not_one_is_refused`
# of crates/hostkeeper-coordinator/src/desired_tests.rs (the tests that read a state with `Desired::parse`; the others
# of that file run the store of the state or a request, which are not in this package), with the refusals `checked`
# makes that no Rust test of the decision's closure reaches: a limit key that is no role name and a package digest
# beside a release index. The text of a refusal is the one serde gives without the line and the column it appends.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_decide.consts import FORMAT_ROLES, MAX_COUNT
from hostkeeper_decide.desired import Desired, DesiredError
from hostkeeper_decide.testing import digest

comptime FULL: StaticString = """{"version":"0.1.9+gabcdefabcdef-2",
    "max_updating":{"frontend":1,"storage":2,"daemon":3,"mac-daemon":4},
    "min_up":{"storage":3,"frontend":2}}"""


def _limits(want: Desired) -> List[Int]:
    """The `max_updating` of the format's four roles, in their order."""
    var roles = FORMAT_ROLES()
    var out = List[Int]()
    for i in range(len(roles)):
        out.append(want.max_updating.max_updating_of(roles[i]))
    return out^


def _refusal(text: String) raises -> DesiredError:
    """Why `Desired.parse` refuses `text`."""
    try:
        _ = Desired.parse(text)
    except e:
        return e.copy()
    raise Error("read as a desired state: " + text)


def test_a_desired_state_reads_every_limit_and_defaults_the_rest() raises:
    """Proves: each limit of a state is read by its role (`mac-daemon` with the hyphen), and the limits it leaves out
    take the defaults, 1, 1, 2 and 2. Catches a state read with other values than it was written with."""
    var full = Desired.parse(String(FULL))
    var expected: List[Int] = [1, 2, 3, 4]
    var roles = FORMAT_ROLES()
    var got = _limits(full)
    for i in range(len(roles)):
        assert_equal(got[i], expected[i], roles[i])
    assert_equal(full.min_up.min_up_of("storage"), 3)
    assert_equal(full.min_up.min_up_of("frontend"), 2)
    assert_equal(full.version.as_str(), "0.1.9+gabcdefabcdef-2")
    var short = Desired.parse("""{"version":"1.0","min_up":{"storage":1,"frontend":1}}""")
    var defaults: List[Int] = [1, 1, 2, 2]
    got = _limits(short)
    for i in range(len(roles)):
        assert_equal(got[i], defaults[i], roles[i])
    var partial = Desired.parse(
        """{"version":"1.0","max_updating":{"daemon":7},"min_up":{"storage":1,"frontend":1}}"""
    )
    var some: List[Int] = [1, 1, 7, 2]
    got = _limits(partial)
    for i in range(len(roles)):
        assert_equal(got[i], some[i], roles[i])


def test_a_count_over_the_cap_is_refused_and_the_cap_is_not() raises:
    """Proves: a count of `MAX_COUNT` is accepted and one past it is refused as a count, in `min_up` and in
    `max_updating`, and the refusal says the cap. Catches a cap that is off by one or read for one of the two limits
    alone."""
    var at_cap = Desired.parse(
        String("""{"version":"1.0","min_up":{"storage":""") + String(MAX_COUNT) + ""","frontend":1}}"""
    )
    assert_equal(at_cap.min_up.min_up_of("storage"), MAX_COUNT)
    var over = _refusal(String("""{"version":"1.0","min_up":{"storage":""") + String(MAX_COUNT + 1) + ""","frontend":1}}""")
    assert_true(over == DesiredError.count())
    var max_over = _refusal(
        String("""{"version":"1.0","max_updating":{"mac-daemon":""")
        + String(MAX_COUNT + 1)
        + ""","frontend":1},"min_up":{"storage":1,"frontend":1}}"""
    )
    assert_true(max_over == DesiredError.count())
    assert_equal(String(over), "a count is over " + String(MAX_COUNT))


def test_a_desired_state_that_is_not_one_is_refused() raises:
    """Proves: a state with a version that is no version (a shell word, an option), a missing version or minimum, an
    unknown or a repeated field, a negative count and a text that is no JSON is refused as malformed, and the texts
    serde gives for a missing and a repeated field are kept. Catches a state accepted that the schema refuses."""
    var bad: List[String] = [
        """{"version":"-1","min_up":{"storage":1,"frontend":1}}""",
        """{"version":"1.0;id","min_up":{"storage":1,"frontend":1}}""",
        """{"version":"1.0"}""",
        """{"min_up":{"storage":1,"frontend":1}}""",
        """{"version":"1.0","min_up":{"storage":1,"frontend":1},"url":"https://x.example"}""",
        """{"version":"1.0","version":"2.0","min_up":{"storage":1,"frontend":1}}""",
        """{"version":"1.0","min_up":{"storage":-1,"frontend":1}}""",
        "not json",
        "",
    ]
    for i in range(len(bad)):
        var refused = _refusal(bad[i])
        assert_true(refused.kind == DesiredError.MALFORMED, bad[i])
    assert_equal(_refusal("""{"min_up":{"storage":1,"frontend":1}}""").text, "missing field `version`")
    assert_equal(_refusal("""{"version":"1.0"}""").text, "missing field `min_up`")
    assert_equal(
        _refusal("""{"version":"1.0","version":"2.0","min_up":{}}""").text, "duplicate field `version`"
    )


def test_a_limit_key_that_is_no_role_name_is_refused() raises:
    """Proves: a key of `max_updating` or of `min_up` that is no role name is refused, naming the key as Rust's `{:?}`
    writes it. Catches a typo of a role that is kept as a limit nothing reads."""
    var in_max = _refusal("""{"version":"1.0","max_updating":{"Bad Role":1},"min_up":{"storage":1,"frontend":1}}""")
    assert_equal(in_max.text, "\"Bad Role\" is not a role name")
    var in_min = _refusal("""{"version":"1.0","min_up":{"storage":1,"Bad Role":1}}""")
    assert_equal(in_min.text, "\"Bad Role\" is not a role name")


def _quoted(text: String) -> String:
    return String("\"") + text + "\""


def test_a_package_digest_and_a_release_index_are_exclusive() raises:
    """Proves: a state that names a package digest and a release index is refused, and one that names either alone is
    read. Catches a state that carries two records of the release."""
    var record = String("{\"digest\":") + _quoted(digest(1)) + ",\"packages\":{}}"
    var head = String("{\"version\":\"1.0\",\"min_up\":{},")
    var digest_field = String("\"release_digest\":") + _quoted(digest(2))
    var index_field = String("\"release_index\":") + record
    var digest_only = Desired.parse(head + digest_field + "}")
    assert_true(Bool(digest_only.release_digest))
    assert_false(Bool(digest_only.release_index))
    var index_only = Desired.parse(head + index_field + "}")
    assert_true(Bool(index_only.release_index))
    assert_false(Bool(index_only.release_digest))
    var both = _refusal(head + index_field + "," + digest_field + "}")
    assert_equal(both.text, "release_digest and release_index are exclusive")


def _with_index(packages: String) -> String:
    """A state whose release index has the digest `digest(1)` and the package digests of `packages` (the text of the
    members of the map)."""
    return (
        String("{\"version\":\"1.0\",\"min_up\":{},\"release_index\":{\"digest\":")
        + _quoted(digest(1))
        + ",\"packages\":{"
        + packages
        + "}}}"
    )


def test_a_release_index_keeps_its_digest_and_checks_the_package_of_each_platform() raises:
    """Proves: a release index that lists a package digest for each of the three platforms is read, and only its own
    digest is kept (`release_index`); a platform that is none of `linux-x86_64`, `linux-arm64` and `macos-arm64`, and a
    package digest that is not 64 lowercase hex characters, refuse the state, with the text of the Rust coordinator
    (hostkeeper-config's platform error, `DigestError`) less the line and column serde adds. Catches an index whose
    packages are not read, so that a record with an unknown platform or a bad digest is kept."""
    var packages = (
        String("\"linux-x86_64\":")
        + _quoted(digest(2))
        + ",\"linux-arm64\":"
        + _quoted(digest(3))
        + ",\"macos-arm64\":"
        + _quoted(digest(4))
    )
    var parsed = Desired.parse(_with_index(packages))
    assert_equal(parsed.release_index.value(), digest(1))
    assert_false(Bool(parsed.release_digest))
    var unknown = _refusal(_with_index(String("\"windows-x86_64\":") + _quoted(digest(2))))
    assert_equal(unknown.text, "\"windows-x86_64\" is not a platform: one of linux-x86_64, linux-arm64, macos-arm64")
    var bad = _refusal(_with_index(String("\"linux-x86_64\":\"not-a-digest\"")))
    assert_equal(bad.text, "a digest is 64 lowercase hex characters")
    var first = _refusal(
        _with_index(
            String("\"linux-arm64\":") + _quoted(digest(3)) + ",\"linux-riscv64\":" + _quoted(digest(2))
        )
    )
    assert_equal(first.text, "\"linux-riscv64\" is not a platform: one of linux-x86_64, linux-arm64, macos-arm64")


def test_a_package_digest_that_is_not_one_refuses_the_state() raises:
    """Proves: a `release_digest` that is not 64 lowercase hex characters (an upper-case digit, a short text) is refused
    as malformed with the text of the Rust `DigestError`, less the line and column serde adds. Catches a state kept with
    a digest no package has."""
    var upper = String()
    for _ in range(64):
        upper += "A"
    var head = String("{\"version\":\"1.0\",\"min_up\":{},\"release_digest\":")
    assert_equal(_refusal(head + _quoted(upper) + "}").text, "a digest is 64 lowercase hex characters")
    assert_equal(_refusal(head + "\"abc\"}").text, "a digest is 64 lowercase hex characters")


def test_a_refused_state_is_written_as_the_coordinator_writes_it() raises:
    """Proves: the text of a refusal is the Rust `DesiredError`'s: a malformed state is `the desired state is malformed:
    ` and what is wrong, a count over the cap is `a count is over 10000`. It differs from Rust only by the line and the
    column serde appends to what is wrong. Catches a refusal shown to an operator without saying that the state is the
    malformed one."""
    var missing = _refusal("""{"min_up":{"storage":1,"frontend":1}}""")
    assert_equal(String(missing), "the desired state is malformed: missing field `version`")
    var unknown_role = _refusal("""{"version":"1.0","min_up":{"storage":1,"Bad Role":1}}""")
    assert_equal(String(unknown_role), "the desired state is malformed: \"Bad Role\" is not a role name")
    assert_equal(String(DesiredError.count()), "a count is over 10000")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
