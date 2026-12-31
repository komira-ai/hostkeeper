# =============================================================================
# test_version.mojo -- a version: the wire grammar, its refusals and their
# reasons, its JSON form, its release numbers, its commit and the host's order.
# =============================================================================
#
# The port of the tests of crates/hostkeeper-wire/src/version.rs. Every string
# the Rust corpus refuses is refused here with the reason `Version.parse` gives
# (empty, too long, first not a digit, character, in the order it checks them),
# and every string it accepts is taken as written.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

from hostkeeper_wire.version import (
    ACCEPTED,
    ERE,
    MAX_LEN,
    REJECTED,
    Version,
    VersionError,
    host_order,
)


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _refusal(text: String) raises -> VersionError:
    """The reason `text` is refused with; raises when it is taken."""
    var caught = Optional[VersionError]()
    try:
        _ = Version.parse(text)
    except e:
        caught = Optional[VersionError](e)
    if not caught:
        raise Error(String("taken as a version: ") + text)
    return caught.take()


def _v(text: String) raises -> Version:
    return Version.parse(text)


def _numbers(text: String) raises -> List[UInt64]:
    return _v(text).release_numbers()


def _is_numbers(got: List[UInt64], want: List[UInt64]) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(got)):
        if got[i] != want[i]:
            return False
    return True


def _list(a: Int = -1, b: Int = -1, c: Int = -1) -> List[UInt64]:
    """The numbers given, those that are not -1."""
    var out = List[UInt64]()
    if a >= 0:
        out.append(UInt64(a))
    if b >= 0:
        out.append(UInt64(b))
    if c >= 0:
        out.append(UInt64(c))
    return out^


def _commit(text: String) raises -> Optional[String]:
    return _v(text).commit()


def _json_refusal(document: String) raises -> String:
    """The text the JSON `document` is refused with as a version; raises when it is taken."""
    var value = parse_json_value(document)
    var message = Optional[String]()
    try:
        _ = Version.from_json(value)
    except e:
        message = Optional[String](String(e))
    if not message:
        raise Error(String("read as a version: ") + document)
    return message.take()


def test_every_hostile_string_is_refused() raises:
    # Every string of the rejected corpus (an option, an embedded newline or
    # NUL, an epoch, whitespace, a metacharacter, a non-ASCII digit) is refused,
    # and the corpus holds the 32 strings Rust lists. Catches a rule looser than
    # the corpus says: a hostile string reaching the wrapper.
    var rejected = REJECTED()
    assert_equal(len(rejected), 32)
    for i in range(len(rejected)):
        var refused = True
        try:
            _ = Version.parse(rejected[i])
            refused = False
        except:
            pass
        assert_true(refused, rejected[i])


def test_the_rejected_corpus_is_refused_for_the_reasons_rust_gives() raises:
    # Each hostile string is refused for the reason Rust's Version::parse
    # gives: empty for "", first-not-digit when the first byte is no digit
    # (an option, a space, a letter, a dot, a symbol, the fullwidth digit whose
    # first byte is 0xEF), character when the first is a digit and a later byte
    # is outside the alphabet. Catches the checks reordered, or a reason
    # confused with another.
    var rejected = REJECTED()
    var expected = List[VersionError]()
    expected.append(VersionError.EMPTY)  # ""
    expected.append(VersionError.FIRST_NOT_DIGIT)  # -1.0
    expected.append(VersionError.FIRST_NOT_DIGIT)  # --version
    expected.append(VersionError.FIRST_NOT_DIGIT)  # -o Dpkg::Options::=--force-all
    expected.append(VersionError.CHARACTER)  # 1.0\n
    expected.append(VersionError.FIRST_NOT_DIGIT)  # \n1.0
    expected.append(VersionError.CHARACTER)  # 1.0\nfoo
    expected.append(VersionError.CHARACTER)  # 1.0\r
    expected.append(VersionError.CHARACTER)  # 1.0 NUL
    expected.append(VersionError.CHARACTER)  # 1.0 NUL foo
    expected.append(VersionError.CHARACTER)  # 1:2.0
    expected.append(VersionError.CHARACTER)  # 0:1.0
    expected.append(VersionError.FIRST_NOT_DIGIT)  # " 1.0"
    expected.append(VersionError.CHARACTER)  # "1.0 "
    expected.append(VersionError.CHARACTER)  # "1.0 2.0"
    expected.append(VersionError.CHARACTER)  # 1.0\t
    expected.append(VersionError.FIRST_NOT_DIGIT)  # a1.0
    expected.append(VersionError.FIRST_NOT_DIGIT)  # .1
    expected.append(VersionError.CHARACTER)  # 1.0;id
    expected.append(VersionError.CHARACTER)  # 1.0&&id
    expected.append(VersionError.CHARACTER)  # 1.0|id
    expected.append(VersionError.FIRST_NOT_DIGIT)  # $(id)
    expected.append(VersionError.CHARACTER)  # 1.0`id`
    expected.append(VersionError.CHARACTER)  # 1.0'
    expected.append(VersionError.CHARACTER)  # 1.0"
    expected.append(VersionError.CHARACTER)  # 1.0\
    expected.append(VersionError.CHARACTER)  # 1.0/2
    expected.append(VersionError.CHARACTER)  # 1.0_2
    expected.append(VersionError.CHARACTER)  # 1.0=2
    expected.append(VersionError.FIRST_NOT_DIGIT)  # fullwidth one, .0
    expected.append(VersionError.CHARACTER)  # 1.0 e-acute
    expected.append(VersionError.CHARACTER)  # 1.0 U+2028
    assert_equal(len(expected), len(rejected))
    for i in range(len(rejected)):
        assert_true(_refusal(rejected[i]) == expected[i], rejected[i])


def test_every_real_version_is_accepted() raises:
    # Every real package version of the accepted corpus is taken and reads back
    # as written. Catches a rule stricter than real package versions: the
    # nightly path refusing to roll a version the archive holds.
    var accepted = ACCEPTED()
    assert_equal(len(accepted), 6)
    for i in range(len(accepted)):
        assert_equal(Version.parse(accepted[i]).as_str(), accepted[i])
        assert_equal(String(Version.parse(accepted[i])), accepted[i])


def test_the_reasons_and_the_length_bound() raises:
    # The refusals are told apart, and the 128-byte bound is inclusive; a long
    # string that also starts badly is reported as long, because the bound is
    # checked before the content is walked. Catches a wrong reason, a `<` for
    # `<=` that drops a legal version, and no bound letting a megabyte through.
    assert_equal(MAX_LEN, 128)
    assert_true(_refusal("") == VersionError.EMPTY)
    assert_true(_refusal("-1") == VersionError.FIRST_NOT_DIGIT)
    assert_true(_refusal("1:2") == VersionError.CHARACTER)
    var longest = String("1") + _repeat("0", MAX_LEN - 1)
    assert_equal(Version.parse(longest).as_str(), longest)
    assert_true(_refusal(longest + "0") == VersionError.TOO_LONG)
    assert_true(_refusal(_repeat("-", MAX_LEN + 1)) == VersionError.TOO_LONG)


def test_every_version_error_says_what_is_wrong() raises:
    # The four refusals print Rust's text word for word and are four distinct
    # values. Catches a refusal that does not say what the rule is, or two
    # reasons that compare equal.
    assert_equal(String(VersionError.EMPTY), "the version is empty")
    assert_equal(String(VersionError.TOO_LONG), "the version is longer than 128 bytes")
    assert_equal(String(VersionError.FIRST_NOT_DIGIT), "the version must start with a digit")
    assert_equal(
        String(VersionError.CHARACTER),
        "the version has a character outside letters, digits and . + ~ -",
    )
    assert_true(VersionError.EMPTY == VersionError.EMPTY)
    assert_false(VersionError.EMPTY == VersionError.TOO_LONG)
    assert_true(VersionError.EMPTY != VersionError.CHARACTER)
    assert_false(VersionError.CHARACTER != VersionError.CHARACTER)


def test_deserializing_validates_and_serializing_round_trips() raises:
    # A version read from a JSON string is as valid as one parsed by hand, is
    # written back as the same string, and a bad one is refused with the
    # VersionError text. Catches a deserializer that skips the rule.
    var v = Version.from_json(parse_json_value('"1.2.3-1"'))
    assert_equal(v.to_json().serialize(), '"1.2.3-1"')
    assert_equal(String(v), "1.2.3-1")
    assert_equal(_json_refusal('"-1"'), "the version must start with a digit")
    assert_true("start with a digit" in _json_refusal('"-1"'))
    assert_equal(_json_refusal('""'), "the version is empty")
    assert_equal(
        _json_refusal('"1:2"'),
        "the version has a character outside letters, digits and . + ~ -",
    )


def test_json_that_is_no_string_is_refused_as_serde_refuses_it() raises:
    # A number, null, an object and an array are no version: serde's
    # `invalid type` refusal for a String. Catches a non-string read as text.
    assert_equal(_json_refusal("5"), "invalid type: integer `5`, expected a string")
    assert_equal(_json_refusal("null"), "invalid type: null, expected a string")
    assert_equal(_json_refusal("false"), "invalid type: boolean `false`, expected a string")
    assert_equal(_json_refusal("{}"), "invalid type: map, expected a string")
    assert_equal(_json_refusal("[]"), "invalid type: sequence, expected a string")


def test_the_ere_states_the_same_rule() raises:
    # The pattern stays anchored at both ends and carries the same bound and
    # alphabet as the function. Catches the ERE drifting from the function: a
    # change dropping `^` or `$` accepts a hostile prefix or suffix.
    var ere = String(ERE)
    assert_true(ere.startswith("^"))
    assert_true(ere.endswith("$"))
    assert_true("[0-9]" in ere)
    assert_true("[A-Za-z0-9.+~-]" in ere)
    assert_true(String("{0,") + String(MAX_LEN - 1) + "}" in ere)


def test_the_release_numbers_are_the_leading_dotted_numbers() raises:
    # The numbers are the leading digits and dots, split at the dots, without
    # trailing zeros. Catches an order that reads past the release numbers: a
    # build suffix (`+g<sha>-<run>`, a Debian `-N`) or a pre-release (`~rc`) is
    # no part of the numbers.
    assert_true(_is_numbers(_numbers("1"), _list(1)))
    assert_true(_is_numbers(_numbers("0.1.10+g0123456789ab-8"), _list(0, 1, 10)))
    assert_true(_is_numbers(_numbers("1.2.3~rc1-1"), _list(1, 2, 3)))
    assert_true(_is_numbers(_numbers("20261021.1+git9ba38c2-2"), _list(20261021, 1)))
    assert_true(_is_numbers(_numbers("7.0.0-1~deb12u1"), _list(7)))
    # Trailing zeros are no number.
    assert_true(_is_numbers(_numbers("1.0"), _list(1)))
    assert_true(_is_numbers(_numbers(String("1") + _repeat(".0", 3)), _list(1)))
    assert_true(_is_numbers(_numbers("0"), _list()))
    # Empty parts between dots are dropped, a zero in the middle stays.
    assert_true(_is_numbers(_numbers("1..2"), _list(1, 2)))
    assert_true(_is_numbers(_numbers("1.0.2"), _list(1, 0, 2)))
    assert_true(_is_numbers(_numbers("1.2."), _list(1, 2)))
    assert_true(_is_numbers(_numbers("007.01"), _list(7, 1)))


def test_a_number_over_u64_saturates() raises:
    # A number over the largest u64 saturates to it, so it is later than any
    # number that fits, and a number of exactly the largest u64 is itself.
    # Catches a number that wraps or panics.
    var largest = UInt64.max
    var huge = _v("99999999999999999999999.1")
    var numbers = huge.release_numbers()
    assert_equal(len(numbers), 2)
    assert_true(numbers[0] == largest)
    assert_true(numbers[1] == 1)
    assert_true(huge.at_least(_v("18446744073709551615.1")))
    assert_false(_v("18446744073709551614").at_least(huge))
    var exact = _v("18446744073709551615").release_numbers()
    assert_equal(len(exact), 1)
    assert_true(exact[0] == largest)
    var one_over = _v("18446744073709551616").release_numbers()
    assert_true(one_over[0] == largest)
    var wide = _v("184467440737095516150").release_numbers()
    assert_true(wide[0] == largest)


def test_versions_are_ordered_by_their_numbers_and_never_by_a_suffix() raises:
    # The order is by numbers, not text (0.1.9 is before 0.1.10), the missing
    # component is zero, a suffix does not order. Catches the order the agent
    # and the coordinator could disagree on.
    assert_false(_v("0.1.9").at_least(_v("0.1.10")))
    assert_true(_v("0.1.10").at_least(_v("0.1.9")))
    assert_true(_v("0.1.10+gabc-8").at_least(_v("0.1.10")))
    assert_true(_v("0.1.10").at_least(_v("0.1.10+gabc-8")))
    assert_true(_v("0.1.10+gabc-8").same_release(_v("0.1.10-3")))
    assert_true(_v("1.2.3~rc1-1").same_release(_v("1.2.3")))
    assert_true(_v("2").same_release(_v("2.0.0")))
    assert_false(_v("2").same_release(_v("2.0.1")))
    assert_false(_v("0.1.9").same_release(_v("0.1.10")))
    assert_true(_v("2").at_least(_v("1.9.9")))
    assert_false(_v("1.9.9").at_least(_v("2")))
    # A prefix of numbers is below a longer list.
    assert_false(_v("1").at_least(_v("1.0.1")))
    assert_true(_v("1.0.1").at_least(_v("1")))


def test_every_accepted_version_is_ordered_against_itself() raises:
    # Every accepted version has numbers, is at least itself and is the same
    # release as itself. Catches an accepted version that has no order or that
    # is not its own release.
    var accepted = ACCEPTED()
    for i in range(len(accepted)):
        var version = _v(accepted[i])
        assert_true(len(version.release_numbers()) > 0, accepted[i])
        assert_true(version.at_least(version), accepted[i])
        assert_true(version.same_release(version), accepted[i])


def test_the_commit_is_the_hex_digits_after_the_last_plus() raises:
    # The commit is the 12 to 40 hex digits after the last `+` (the `g` of a
    # build of `main` dropped), followed by the end or a `-`. Catches a version
    # taken to name a commit it does not name, or one it names missed.
    var twelve = String("0123456789ab")
    var forty = String("0123456789abcdef0123456789abcdef01234567")
    assert_equal(_commit(String("0.1.7+g") + twelve + "-3").value(), twelve)
    assert_equal(_commit(String("0.1.0+") + twelve).value(), twelve)
    assert_equal(_commit(String("1.0+g") + forty).value(), forty)
    # No `+`.
    assert_false(Bool(_commit("2.0")))
    assert_false(Bool(_commit("1.2.3-1")))
    # 11 digits, 41 digits, not the end nor a `-`.
    assert_false(Bool(_commit("0.1.7+g0123456789a")))
    assert_false(Bool(_commit(String("1.0+g") + forty + "8")))
    assert_false(Bool(_commit(String("0.1.7+g") + twelve + "x")))


def test_the_commit_is_read_after_the_last_plus_only() raises:
    # Only the text after the last `+` counts; a `+` at the end names nothing;
    # a bare run of upper-case hex digits counts; one `g` is dropped, not two.
    # Catches the first `+` used for the last, and a second `g` skipped.
    var twelve = String("0123456789ab")
    assert_equal(_commit(String("1.0+") + twelve + "+g" + twelve).value(), twelve)
    assert_false(Bool(_commit(String("1.0+g") + twelve + "+")))
    assert_false(Bool(_commit("1.0+")))
    assert_false(Bool(_commit("1.0+g")))
    assert_equal(_commit("1.0+0123456789AB").value(), "0123456789AB")
    assert_false(Bool(_commit(String("1.0+gg") + twelve)))
    assert_equal(_commit(String("1.0+") + twelve + "-rc1").value(), twelve)


def test_equality_and_the_json_form_of_a_version() raises:
    # Two versions of one text are equal, two of different texts are not, and a
    # version writes as its text. Catches an equality that ignores the text.
    assert_true(_v("1.0") == _v("1.0"))
    assert_false(_v("1.0") == _v("1.0.0"))
    assert_true(_v("1.0") != _v("1.0.0"))
    assert_false(_v("1.0") != _v("1.0"))
    assert_equal(_v("0.1.0").to_json().serialize(), '"0.1.0"')


def test_a_host_orders_versions_part_by_part_with_whole_numbers() raises:
    # Each pair is in the order given, each version equals itself, and leading
    # zeros of a number do not count. Catches versions compared as text, parts
    # of digits compared as text, two builds of one release taken for the same
    # version, and a shorter version taken for the higher.
    var low = List[String]()
    var high = List[String]()
    low.append("1.9.0")
    high.append("1.10.0")
    low.append("1.0")
    high.append("1.0.0")
    low.append("0.9")
    high.append("1")
    low.append("1.0.0")
    high.append("1.0.0-rc1")
    low.append("1.2.03")
    high.append("1.2.4")
    low.append("2")
    high.append("10")
    low.append("1.a")
    high.append("1.b")
    low.append("9")
    high.append("a")
    low.append("4.54+b1")
    high.append("4.55+b1")
    low.append("4.55+b1")
    high.append("4.55+b2")
    low.append("99999999999999999999998")
    high.append("99999999999999999999999")
    for i in range(len(low)):
        assert_equal(host_order(low[i], high[i]), -1, low[i] + " < " + high[i])
        assert_equal(host_order(high[i], low[i]), 1, high[i] + " > " + low[i])
        assert_equal(host_order(low[i], low[i]), 0, low[i])
    assert_equal(host_order("1.02", "1.2"), 0)


def test_host_order_edges() raises:
    # Empty parts, an empty version, a part of digits against one that is not,
    # and a part of zeros. Catches an empty part taken for a number, a part of
    # zeros taken for more than zero, and the empty version ordered above
    # another.
    assert_equal(host_order("", ""), 0)
    assert_equal(host_order("", "1"), -1)
    assert_equal(host_order("1", ""), 1)
    assert_equal(host_order("1..2", "1..2"), 0)
    assert_equal(host_order("1..2", "1.0.2"), -1)
    assert_equal(host_order("1.0.2", "1..2"), 1)
    assert_equal(host_order("1.00", "1.0"), 0)
    assert_equal(host_order("1.0", "1.1"), -1)
    assert_equal(host_order("1.1", "1.0"), 1)
    # A part of digits against a part with a letter is by bytes.
    assert_equal(host_order("1.5", "1.5a"), -1)
    assert_equal(host_order("1.5a", "1.5"), 1)
    assert_equal(host_order("1.a", "1.1"), 1)
    # A longer number is the greater, whatever its digits.
    assert_equal(host_order("1.99", "1.100"), -1)
    assert_equal(host_order("1.100", "1.99"), 1)
    # Bytes above 0x7F order after ASCII.
    assert_equal(host_order(String("1.") + chr(0xE9), "1.z"), 1)


def main() raises:
    test_every_hostile_string_is_refused()
    test_the_rejected_corpus_is_refused_for_the_reasons_rust_gives()
    test_every_real_version_is_accepted()
    test_the_reasons_and_the_length_bound()
    test_every_version_error_says_what_is_wrong()
    test_deserializing_validates_and_serializing_round_trips()
    test_json_that_is_no_string_is_refused_as_serde_refuses_it()
    test_the_ere_states_the_same_rule()
    test_the_release_numbers_are_the_leading_dotted_numbers()
    test_a_number_over_u64_saturates()
    test_versions_are_ordered_by_their_numbers_and_never_by_a_suffix()
    test_every_accepted_version_is_ordered_against_itself()
    test_the_commit_is_the_hex_digits_after_the_last_plus()
    test_the_commit_is_read_after_the_last_plus_only()
    test_equality_and_the_json_form_of_a_version()
    test_a_host_orders_versions_part_by_part_with_whole_numbers()
    test_host_order_edges()
    print("test_version: PASS")
