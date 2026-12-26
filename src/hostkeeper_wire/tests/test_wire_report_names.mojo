# =============================================================================
# test_wire_report_names.mojo -- the names, enums and bounds of wire_report.mojo:
# tokens, order ids, package digests, step names, the class, phase and commit
# state, the cut of a text to its bound, and the feature names.
# =============================================================================
#
# The port of the tests of crates/hostkeeper-wire/src/{wire_features_tests,
# wire_verdict_tests,wire_order_tests,wire_detail_tests,wire_tests}.rs that test
# these types. The tests of the heartbeat and of the verdict (`UpdateResult`)
# that use them are ported with the heartbeat (test_heartbeat_*.mojo).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

from hostkeeper_wire.wire_report import (
    CUT_MARK,
    MAX_DETAIL_BYTES,
    MAX_DRIFT_VERSION,
    MAX_FEATURE_NAME,
    MAX_FEATURES,
    MAX_FEATURES_BEFORE_SSH,
    MAX_ORDER_ID,
    MAX_SERVICE_NAME,
    MAX_SERVICES,
    MAX_STEP_NAME,
    MAX_TOKEN,
    ORDER_FEATURE,
    VERDICT_ACKS_FEATURE,
    Class,
    CommitState,
    OrderId,
    PackageDigest,
    Phase,
    StepName,
    Token,
    check_features,
    cut_marked,
    cut_text,
    is_drift_version,
    is_feature_name,
    is_service_name,
    put_element,
    put_member,
    read_detail,
    read_features,
    read_string_list,
)

comptime DIGEST: StaticString = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
comptime TOKEN_REFUSAL: StaticString = "not a token: [a-z0-9_], 1 to 64 bytes"
comptime ORDER_ID_REFUSAL: StaticString = "not an order id: [A-Za-z0-9._-], 1 to 64 bytes"
comptime DIGEST_REFUSAL: StaticString = "not a package digest: 64 lowercase hex characters"
comptime STEP_NAME_REFUSAL: StaticString = "not a step name: [a-z0-9_], 1 to 16 bytes"


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _json(text: String) raises -> JsonValue:
    return parse_json_value(text)


def _quoted(text: String) -> String:
    return String('"') + text + '"'


def _refusal_Token(document: String) raises -> String:
    var value = _json(document)
    try:
        _ = Token.from_json(value)
    except e:
        return e.text.copy()
    raise Error("read as a token: " + document)


def _refusal_OrderId(document: String) raises -> String:
    var value = _json(document)
    try:
        _ = OrderId.from_json(value)
    except e:
        return e.text.copy()
    raise Error("read as an order id: " + document)


def _refusal_PackageDigest(document: String) raises -> String:
    var value = _json(document)
    try:
        _ = PackageDigest.from_json(value)
    except e:
        return e.text.copy()
    raise Error("read as a package digest: " + document)


def _refusal_StepName(document: String) raises -> String:
    var value = _json(document)
    try:
        _ = StepName.from_json(value)
    except e:
        return e.text.copy()
    raise Error("read as a step name: " + document)


def _refusal_phase(document: String) raises -> String:
    var value = _json(document)
    try:
        _ = Phase.from_json(value)
    except e:
        return e.text.copy()
    raise Error("read as a phase: " + document)


def _refusal_Class(document: String) raises -> String:
    var value = _json(document)
    try:
        _ = Class.from_json(value)
    except e:
        return e.text.copy()
    raise Error("read as a class: " + document)


def _refusal_CommitState(document: String) raises -> String:
    var value = _json(document)
    try:
        _ = CommitState.from_json(value)
    except e:
        return e.text.copy()
    raise Error("read as a commit state: " + document)


def _refusal_features(document: String) raises -> String:
    var value = Optional[JsonValue](_json(document))
    try:
        _ = read_features(value, True)
    except e:
        return e.text.copy()
    raise Error("read as features: " + document)


def test_the_constants_are_the_bounds_of_the_wire() raises:
    # Pins every bound and feature name the wire's other modules code against.
    # Catches a bound changed by accident: a longer token or step name than a
    # reader of the previous release takes.
    assert_equal(MAX_TOKEN, 64)
    assert_equal(MAX_FEATURES, 32)
    assert_equal(MAX_FEATURES_BEFORE_SSH, 16)
    assert_equal(MAX_FEATURE_NAME, 32)
    assert_equal(MAX_STEP_NAME, 16)
    assert_equal(MAX_ORDER_ID, 64)
    assert_equal(MAX_DETAIL_BYTES, 256)
    assert_equal(MAX_SERVICE_NAME, 64)
    assert_equal(MAX_SERVICES, 16)
    assert_equal(MAX_DRIFT_VERSION, 128)
    assert_equal(String(ORDER_FEATURE), "order-v1")
    assert_equal(String(VERDICT_ACKS_FEATURE), "verdict-acks-v1")
    assert_equal(String(CUT_MARK), "…")
    assert_equal(CUT_MARK.byte_length(), 3)


def test_a_reason_is_a_token_of_one_to_sixty_four_bytes_of_lowercase_digits_and_underscore() raises:
    # Catches a reason token that is longer, shorter or wider than [a-z0-9_],
    # 1 to 64 bytes.
    var longest = _repeat("a", 64)
    var good = List[String]()
    good.append("drain_bound")
    good.append("a")
    good.append("x9_")
    good.append(longest)
    for i in range(len(good)):
        assert_true(Token.parse(good[i]).__bool__(), good[i])
    var bad = List[String]()
    bad.append("")
    bad.append("Drain")
    bad.append("drain-bound")
    bad.append("drain bound")
    bad.append("dräin")
    bad.append("a\n")
    bad.append(_repeat("a", 65))
    for i in range(len(bad)):
        assert_false(Token.parse(bad[i]).__bool__(), bad[i])


def test_a_token_is_a_checked_string_in_json() raises:
    # A token reads from a JSON string and writes as one; any other value, or a
    # string that is no token, is refused with the text of the Rust try_from.
    # Catches a token written in another spelling, or a refusal that loses its
    # words.
    var token = Token.from_json(_json('"drain_bound"'))
    assert_equal(token.as_str(), "drain_bound")
    assert_equal(token.to_json().serialize(), '"drain_bound"')
    assert_equal(String(token), "drain_bound")
    assert_true(token == Token.parse("drain_bound").value())
    var refusals = List[String]()
    refusals.append('"Not A Token"')
    refusals.append('""')
    for i in range(len(refusals)):
        assert_equal(_refusal_Token(refusals[i]), String(TOKEN_REFUSAL))
    assert_equal(_refusal_Token("7"), "invalid type: integer `7`, expected a string")


def test_tokens_order_by_their_text() raises:
    # Catches tokens ordered or compared by anything but their text.
    var a = Token.parse("alpha").value().copy()
    var b = Token.parse("beta").value().copy()
    assert_true(a < b)
    assert_false(b < a)
    assert_true(a <= a)
    assert_true(b > a)
    assert_true(b >= b)
    assert_true(a != b)
    assert_false(a == b)


def test_an_order_id_is_one_to_sixty_four_bytes_of_its_characters() raises:
    # Catches the order id's rule loosened or tightened at its bounds.
    var longest = _repeat("a", MAX_ORDER_ID)
    assert_equal(OrderId.parse(longest).value().as_str(), longest)
    assert_false(OrderId.parse(longest + "a").__bool__())
    assert_false(OrderId.parse("").__bool__())
    var bad = List[String]()
    bad.append("a/b")
    bad.append("a b")
    bad.append("a+b")
    bad.append("a\nb")
    bad.append("é")
    for i in range(len(bad)):
        assert_false(OrderId.parse(bad[i]).__bool__(), bad[i])
    assert_equal(_refusal_OrderId('"a:b"'), String(ORDER_ID_REFUSAL))
    assert_equal(OrderId.from_json(_json('"Z-9"')).as_str(), "Z-9")
    assert_equal(OrderId.from_json(_json('"o-17.a_b"')).to_json().serialize(), '"o-17.a_b"')
    assert_equal(_refusal_OrderId("[]"), "invalid type: sequence, expected a string")


def test_order_ids_order_by_their_text() raises:
    # Catches order ids ordered or compared by anything but their text (the
    # order of a verdict ack follows it).
    var a = OrderId.parse("a-1").value().copy()
    var b = OrderId.parse("b-1").value().copy()
    assert_true(a < b)
    assert_true(a <= b)
    assert_true(b > a)
    assert_true(b >= a)
    assert_true(a != b)
    assert_false(a == b)
    assert_equal(String(a), "a-1")


def test_a_package_digest_is_64_lowercase_hex_characters() raises:
    # Catches a digest grammar that lets uppercase, a wrong length or a
    # non-hex character through, or refuses a good one.
    var digest = String(DIGEST)
    assert_equal(PackageDigest.parse(digest).value().as_str(), digest)
    assert_false(PackageDigest.parse(String(digest[byte=1:digest.byte_length()])).__bool__())
    assert_false(PackageDigest.parse(digest + "0").__bool__())
    assert_false(PackageDigest.parse(digest.upper()).__bool__())
    assert_false(PackageDigest.parse(_repeat("g", 64)).__bool__())
    assert_equal(PackageDigest.from_json(_json(_quoted(digest))).to_json().serialize(), _quoted(digest))
    assert_equal(_refusal_PackageDigest('"abc"'), String(DIGEST_REFUSAL))
    assert_equal(_refusal_PackageDigest("true"), "invalid type: boolean `true`, expected a string")


def test_package_digests_order_by_their_text() raises:
    # Catches digests compared by anything but their text.
    var low = PackageDigest.parse(_repeat("a", 64)).value().copy()
    var high = PackageDigest.parse(_repeat("b", 64)).value().copy()
    assert_true(low < high)
    assert_true(low <= high)
    assert_true(high > low)
    assert_true(high >= low)
    assert_true(low != high)
    assert_false(low == high)
    assert_equal(String(low), _repeat("a", 64))


def test_a_step_name_is_a_token_of_at_most_sixteen_bytes() raises:
    # Catches a step name longer than a beat that reports every step can hold,
    # or one wider than a token.
    var longest = _repeat("n", MAX_STEP_NAME)
    assert_equal(StepName.parse(longest).value().as_str(), longest)
    assert_false(StepName.parse(longest + "n").__bool__())
    assert_false(StepName.parse("").__bool__())
    assert_false(StepName.parse("Verify").__bool__())
    assert_equal(StepName.from_json(_json('"verify"')).to_json().serialize(), '"verify"')
    assert_equal(_refusal_StepName('"Verify"'), String(STEP_NAME_REFUSAL))
    assert_equal(_refusal_StepName("null"), "invalid type: null, expected a string")


def test_step_names_order_by_their_text() raises:
    # Catches step names ordered by anything but their text (the durations of a
    # beat are written in this order).
    var a = StepName.parse("cutover").value().copy()
    var b = StepName.parse("prepare").value().copy()
    assert_true(a < b)
    assert_true(a <= b)
    assert_true(b > a)
    assert_true(b >= a)
    assert_true(a != b)
    assert_false(a == b)
    assert_equal(String(a), "cutover")


def test_the_phase_class_and_commit_state_are_spelled_as_the_contract_spells_them() raises:
    # Catches a phase, class or commit state spelled other than the design's
    # and the hook contract's, or one that does not read back as written.
    var phases = List[String]()
    phases.append("before_commit")
    phases.append("gate_release")
    phases.append("gate_environment")
    phases.append("after_commit")
    phases.append("halt")
    var all_phases = List[Phase]()
    all_phases.append(Phase.BEFORE_COMMIT)
    all_phases.append(Phase.GATE_RELEASE)
    all_phases.append(Phase.GATE_ENVIRONMENT)
    all_phases.append(Phase.AFTER_COMMIT)
    all_phases.append(Phase.HALT)
    for i in range(len(phases)):
        assert_equal(String(all_phases[i].as_str()), phases[i])
        assert_equal(all_phases[i].to_json().serialize(), _quoted(phases[i]))
        assert_true(Phase.from_json(_json(_quoted(phases[i]))) == all_phases[i])
        assert_true(Phase.parse(phases[i]).value() == all_phases[i])
        assert_equal(String(all_phases[i]), phases[i])
        for j in range(len(phases)):
            assert_equal(all_phases[i] == all_phases[j], i == j)
            assert_equal(all_phases[i] != all_phases[j], i != j)
    assert_equal(String(Class.RELEASE.as_str()), "release")
    assert_equal(String(Class.ENVIRONMENT.as_str()), "environment")
    assert_equal(Class.RELEASE.to_json().serialize(), '"release"')
    assert_equal(Class.ENVIRONMENT.to_json().serialize(), '"environment"')
    assert_true(Class.from_json(_json('"release"')) == Class.RELEASE)
    assert_true(Class.from_json(_json('"environment"')) == Class.ENVIRONMENT)
    assert_true(Class.parse("environment").value() == Class.ENVIRONMENT)
    assert_true(Class.RELEASE != Class.ENVIRONMENT)
    assert_false(Class.RELEASE == Class.ENVIRONMENT)
    assert_equal(String(Class.ENVIRONMENT), "environment")
    assert_equal(String(CommitState.UNCOMMITTED.as_str()), "uncommitted")
    assert_equal(String(CommitState.COMMITTED.as_str()), "committed")
    assert_equal(CommitState.UNCOMMITTED.to_json().serialize(), '"uncommitted"')
    assert_equal(CommitState.COMMITTED.to_json().serialize(), '"committed"')
    assert_true(CommitState.from_json(_json('"committed"')) == CommitState.COMMITTED)
    assert_true(CommitState.from_json(_json('"uncommitted"')) == CommitState.UNCOMMITTED)
    assert_true(CommitState.parse("committed").value() == CommitState.COMMITTED)
    assert_true(CommitState.UNCOMMITTED != CommitState.COMMITTED)
    assert_false(CommitState.UNCOMMITTED == CommitState.COMMITTED)
    assert_equal(String(CommitState.COMMITTED), "committed")


def test_an_unknown_phase_class_or_commit_state_is_refused_with_serdes_words() raises:
    # Catches an unknown spelling taken for a variant, or a refusal that does
    # not name the variants the reader knows (serde's text: two variants as
    # `a` or `b`, more as one of `a`, `b`, `c`).
    assert_false(Phase.parse("later_phase").__bool__())
    assert_false(Phase.parse("").__bool__())
    assert_false(Class.parse("cosmic").__bool__())
    assert_false(CommitState.parse("maybe").__bool__())
    assert_equal(
        _refusal_phase('"later_phase"'),
        "unknown variant `later_phase`, expected one of `before_commit`, `gate_release`, `gate_environment`,"
        + " `after_commit`, `halt`",
    )
    assert_equal(_refusal_Class('"cosmic"'), "unknown variant `cosmic`, expected `release` or `environment`")
    assert_equal(_refusal_CommitState('"maybe"'), "unknown variant `maybe`, expected `uncommitted` or `committed`")
    assert_equal(_refusal_CommitState("7"), "invalid type: integer `7`, expected a string")


def test_a_text_is_cut_at_a_character_boundary_with_a_mark() raises:
    # Catches a cut inside a character, a text at the bound being cut, a cut a
    # reader cannot tell from a whole text, and a bound smaller than the mark
    # keeping part of a text.
    assert_equal(cut_text("é", 1), "")
    assert_equal(cut_text("ab", 5), "ab")
    assert_equal(cut_text("abc", 2), "ab")
    assert_equal(cut_text("aé", 2), "a")
    assert_equal(cut_text("aé", 3), "aé")
    assert_equal(cut_marked("abcdef", 6), "abcdef")
    assert_equal(cut_marked("abcdefg", 6), "abc…")
    assert_equal(cut_marked("abcd", 3), "…")
    assert_equal(cut_marked("abcd", 2), "")
    assert_equal(cut_marked("abc", 3), "abc")
    assert_equal(cut_marked("", 0), "")


def test_a_long_detail_is_cut_to_the_bound_at_a_character_boundary_with_a_mark() raises:
    # Catches a detail kept whole however long it is, one cut inside a
    # character, one of exactly the bound being cut, and a cut a reader cannot
    # tell from a whole text: a detail of MAX_DETAIL_BYTES is kept, one a byte
    # over is cut to the bound ending in the mark, and one whose last character
    # kept would cross the room left for the mark is cut before that character.
    var room = MAX_DETAIL_BYTES - CUT_MARK.byte_length()
    var exact = _repeat("x", MAX_DETAIL_BYTES)
    assert_equal(read_detail(Optional[JsonValue](JsonValue.from_string(exact.copy()))).value(), exact)
    var over = read_detail(Optional[JsonValue](JsonValue.from_string(exact + "y"))).value()
    assert_equal(over, _repeat("x", room) + "…")
    assert_equal(over.byte_length(), MAX_DETAIL_BYTES)
    var straddling = _repeat("x", room - 1) + "é" + _repeat("y", 10)
    assert_equal(
        read_detail(Optional[JsonValue](JsonValue.from_string(straddling))).value(),
        _repeat("x", room - 1) + "…",
    )
    assert_equal(read_detail(Optional[JsonValue](JsonValue.from_string(String()))).value(), "")


def test_a_detail_that_is_not_text_reads_as_absent() raises:
    # Catches a detail that is not text refusing the whole verdict, or being
    # kept: each reads as absent.
    assert_false(read_detail(Optional[JsonValue]()).__bool__())
    var bad = List[String]()
    bad.append("7")
    bad.append("null")
    bad.append('["a"]')
    bad.append("true")
    bad.append('{"a":1}')
    for i in range(len(bad)):
        assert_false(read_detail(Optional[JsonValue](_json(bad[i]))).__bool__(), bad[i])


def test_a_service_name_is_lowercase_letters_digits_and_dashes() raises:
    # Catches a service name rule that lets through uppercase, an empty name,
    # one past 64 bytes, or any other character, or refuses a good one.
    assert_true(is_service_name("kbf"))
    assert_true(is_service_name("web-2"))
    assert_true(is_service_name(_repeat("a", MAX_SERVICE_NAME)))
    assert_false(is_service_name(""))
    assert_false(is_service_name(_repeat("a", MAX_SERVICE_NAME + 1)))
    assert_false(is_service_name("Web"))
    assert_false(is_service_name("a b"))
    assert_false(is_service_name("a_b"))
    assert_false(is_service_name("café"))


def test_a_drift_version_is_a_package_version() raises:
    # A drift version is 1 to 128 bytes of letters, digits and .+~:_- (an epoch,
    # a revision and a tilde included); an empty text, one of 129 bytes, and one
    # with a space, a slash or a non-ASCII letter are refused.
    # Catches a limit off by one, or a character outside the package version's
    # set let through.
    var good = List[String]()
    good.append("1.2.3-4")
    good.append("2:1.0~rc1+b2_x")
    good.append("a")
    good.append("Z9")
    good.append(_repeat("9", MAX_DRIFT_VERSION))
    for i in range(len(good)):
        assert_true(is_drift_version(good[i]), good[i])
    var bad = List[String]()
    bad.append("")
    bad.append("1 2")
    bad.append("1/2")
    bad.append("1.0é")
    bad.append(_repeat("9", MAX_DRIFT_VERSION + 1))
    for i in range(len(bad)):
        assert_false(is_drift_version(bad[i]), bad[i])


def test_a_feature_name_is_lowercase_letters_digits_and_dashes() raises:
    # Catches a feature name rule that lets through uppercase, an empty name,
    # one past 32 bytes, or an underscore, or refuses a good one.
    assert_true(is_feature_name("order-v1"))
    assert_true(is_feature_name("a"))
    assert_true(is_feature_name(_repeat("a", MAX_FEATURE_NAME)))
    assert_false(is_feature_name(""))
    assert_false(is_feature_name(_repeat("a", MAX_FEATURE_NAME + 1)))
    assert_false(is_feature_name("Upper"))
    assert_false(is_feature_name("a_b"))


def _names(count: Int) -> List[String]:
    var names = List[String]()
    for i in range(count):
        names.append(String("f") + String(i))
    return names^


def _feature_refusal(names: List[String]) raises -> String:
    try:
        check_features(names)
    except e:
        return e.text.copy()
    raise Error("accepted")


def test_a_feature_list_up_to_the_bound_is_read_whole_and_one_over_it_is_not() raises:
    # Catches a feature list cut at an old bound (8, then 16), which would drop
    # the whole list of an agent that announces more: ten, seventeen and
    # MAX_FEATURES names are accepted, and one more is refused.
    check_features(_names(10))
    check_features(_names(17))
    check_features(_names(MAX_FEATURES))
    assert_equal(_feature_refusal(_names(MAX_FEATURES + 1)), "too many features")


def test_a_bad_feature_list_is_refused_with_the_reason() raises:
    # Catches a bad feature name or a repeated one accepted: an uppercase name,
    # an empty one and one past 32 bytes are not names, a name twice is refused.
    var twice = List[String]()
    twice.append("a")
    twice.append("b")
    twice.append("a")
    assert_equal(_feature_refusal(twice), "a feature is listed twice")
    var upper = List[String]()
    upper.append("Upper")
    assert_equal(_feature_refusal(upper), "not a feature name")
    var empty = List[String]()
    empty.append("")
    assert_equal(_feature_refusal(empty), "not a feature name")
    var long = List[String]()
    long.append(_repeat("a", 33))
    assert_equal(_feature_refusal(long), "not a feature name")
    check_features(List[String]())


def test_features_are_read_as_a_heartbeat_reads_them() raises:
    # Absent and null are the empty list (an agent that announces nothing); a
    # list is checked as check_features checks it; what is not a list of strings
    # is refused with serde's words. Catches a null refused as a list, or a
    # list read without its checks.
    assert_equal(len(read_features(Optional[JsonValue](), True)), 0)
    assert_equal(len(read_features(Optional[JsonValue](_json("null")), True)), 0)
    var names = read_features(Optional[JsonValue](_json('["deferred-v1","halt-v1"]')), True)
    assert_equal(len(names), 2)
    assert_equal(names[0], "deferred-v1")
    assert_equal(names[1], "halt-v1")
    assert_equal(_refusal_features('["Upper"]'), "not a feature name")
    assert_equal(_refusal_features('"x"'), 'invalid type: string "x", expected a sequence')
    assert_equal(_refusal_features("[1]"), "invalid type: integer `1`, expected a string")
    assert_equal(len(read_string_list(_json('["a","b","c"]'))), 3)


def test_the_writing_helpers_leave_a_value_of_the_wrong_kind_alone() raises:
    # put_member and put_element are for an object and an array the caller made;
    # on any other value komira refuses and they change nothing. Catches a helper
    # that raises or changes a value it was not made for.
    var array = JsonValue.empty_array()
    put_member(array, "a", JsonValue.from_bool(True))
    assert_equal(array.serialize(), "[]")
    var obj = JsonValue.empty_object()
    put_element(obj, JsonValue.from_bool(True))
    assert_equal(obj.serialize(), "{}")
    put_member(obj, "k", JsonValue.from_bool(True))
    put_element(array, JsonValue.from_bool(False))
    assert_equal(obj.serialize(), '{"k":true}')
    assert_equal(array.serialize(), "[false]")


def main() raises:
    test_the_constants_are_the_bounds_of_the_wire()
    test_a_reason_is_a_token_of_one_to_sixty_four_bytes_of_lowercase_digits_and_underscore()
    test_a_token_is_a_checked_string_in_json()
    test_tokens_order_by_their_text()
    test_an_order_id_is_one_to_sixty_four_bytes_of_its_characters()
    test_order_ids_order_by_their_text()
    test_a_package_digest_is_64_lowercase_hex_characters()
    test_package_digests_order_by_their_text()
    test_a_step_name_is_a_token_of_at_most_sixteen_bytes()
    test_step_names_order_by_their_text()
    test_the_phase_class_and_commit_state_are_spelled_as_the_contract_spells_them()
    test_an_unknown_phase_class_or_commit_state_is_refused_with_serdes_words()
    test_a_text_is_cut_at_a_character_boundary_with_a_mark()
    test_a_long_detail_is_cut_to_the_bound_at_a_character_boundary_with_a_mark()
    test_a_detail_that_is_not_text_reads_as_absent()
    test_a_service_name_is_lowercase_letters_digits_and_dashes()
    test_a_drift_version_is_a_package_version()
    test_a_feature_name_is_lowercase_letters_digits_and_dashes()
    test_a_feature_list_up_to_the_bound_is_read_whole_and_one_over_it_is_not()
    test_a_bad_feature_list_is_refused_with_the_reason()
    test_features_are_read_as_a_heartbeat_reads_them()
    test_the_writing_helpers_leave_a_value_of_the_wrong_kind_alone()
    print("test_wire_report_names: PASS")
