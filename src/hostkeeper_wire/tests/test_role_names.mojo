# =============================================================================
# test_role_names.mojo -- a role name: the grammar, its refusal, its JSON form
# and its order.
# =============================================================================
#
# The port of the role-name tests of crates/hostkeeper-wire/src/names.rs. A role
# name is 1 to 32 bytes of a-z, 0-9 and -, starting with a letter, with no
# trailing or doubled -. Any such name is a role. In JSON a role name is a
# string, validated on read, as serde reads the Rust `RoleName`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

from hostkeeper_wire import ROLE_MAX_LEN, RoleName, RoleNameError

comptime ROLE_REFUSAL: StaticString = "not a role name: 1 to 32 bytes of a-z, 0-9 and -, starting with a letter"


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _refused(text: String) -> Bool:
    """Whether `text` is refused as a role name."""
    try:
        _ = RoleName.parse(text)
    except:
        return True
    return False


def _refusal_from_json(document: String) raises -> String:
    """The message the JSON `document` is refused with as a role name; raises when it is read."""
    var value = parse_json_value(document)
    var message = Optional[String]()
    try:
        _ = RoleName.from_json(value)
    except e:
        message = Optional[String](String(e))
    if not message:
        raise Error(String("read as a role name: ") + document)
    return message.take()


def test_a_role_name_is_open() raises:
    # Names no fixed list holds are roles, and the name reads back as written
    # through every accessor. Catches a role closed to a list, and an accessor
    # that changes the text.
    var names = List[String]()
    names.append("cache")
    names.append("gpu-builder")
    names.append("frontend")
    names.append("mac-daemon")
    names.append("a")
    names.append("build-farm-2")
    names.append("x1")
    names.append(_repeat("a", 32))
    for i in range(len(names)):
        var role = RoleName.parse(names[i])
        assert_equal(role.as_str(), names[i])
        assert_equal(role.name(), names[i])
        assert_equal(String(role), names[i])


def test_the_longest_role_name_is_32_bytes() raises:
    # The bound, on both sides. Catches the bound moved by one either way.
    assert_equal(ROLE_MAX_LEN, 32)
    assert_equal(RoleName.parse(_repeat("a", 32)).as_str(), _repeat("a", 32))
    assert_true(_refused(_repeat("a", 33)), "33 bytes")


def test_malformed_role_names_are_refused() raises:
    # Case, spaces, lookalike letters, separators, the hyphen rules and the
    # length bound. Catches a malformed role name reaching a certificate, a row
    # or an order.
    var bad = List[String]()
    bad.append("")
    bad.append("Frontend")
    bad.append("CACHE")
    bad.append("ca che")
    bad.append(" cache")
    bad.append("cache ")
    bad.append("\tcache")
    bad.append("cache\n")
    # A Cyrillic a, a full-width c and an accented e: letters, not a-z.
    bad.append(String("c") + String(chr(0x430)) + "che")
    bad.append(String(chr(0xFF43)) + "ache")
    bad.append(String("cach") + String(chr(0xE9)))
    bad.append("1abc")
    bad.append("-cache")
    bad.append("a-")
    bad.append("a--b")
    bad.append("ca_che")
    bad.append("ca.che")
    bad.append("ca/che")
    bad.append(String("ca") + String(chr(0)) + "che")
    bad.append(String(chr(0)))
    bad.append(_repeat("a", 33))
    for i in range(len(bad)):
        assert_true(_refused(bad[i]), String("accepted: ") + bad[i])


def test_the_refusal_says_what_a_role_name_is() raises:
    # The message, word for word, as the Rust error displays it. Catches a
    # refusal that reads as nothing.
    var message = String()
    try:
        _ = RoleName.parse("Frontend")
    except e:
        message = String(e)
    assert_equal(message, String(ROLE_REFUSAL))
    assert_equal(String(RoleNameError()), String(ROLE_REFUSAL))
    # One refusal: any two compare equal, as the Rust unit error does.
    assert_true(RoleNameError() == RoleNameError())
    assert_false(RoleNameError() != RoleNameError())


def test_a_role_name_is_a_validated_string_in_json() raises:
    # A JSON string that keeps the grammar reads; it writes back as a plain
    # JSON string. Catches a role name read without the grammar, or written as
    # anything but a plain string.
    var role = RoleName.from_json(parse_json_value('"gpu-builder"'))
    assert_equal(role.as_str(), "gpu-builder")
    assert_equal(role.to_json().serialize(), '"gpu-builder"')
    # The JSON escape is decoded before the grammar is applied, as serde does.
    assert_equal(RoleName.from_json(parse_json_value('"gpu\\u002dbuilder"')).as_str(), "gpu-builder")
    # What the JSON form writes reads back as the same role.
    assert_true(RoleName.from_json(parse_json_value(role.to_json().serialize())) == role)


def test_json_that_is_no_role_name_is_refused() raises:
    # A string that breaks the grammar, and a value that is no string at all.
    # Catches a role name that JSON reads without the grammar, and a number or
    # null taken as a role.
    var bad = List[String]()
    bad.append('"Frontend"')
    bad.append('"a--b"')
    bad.append('""')
    bad.append('"cache\\n"')
    bad.append("7")
    bad.append("null")
    bad.append("true")
    bad.append('["cache"]')
    bad.append('{"role":"cache"}')
    for i in range(len(bad)):
        assert_equal(_refusal_from_json(bad[i]), String(ROLE_REFUSAL), bad[i])


def test_role_names_order_by_their_text() raises:
    # Catches roles ordered or compared by anything but their text.
    var alpha = RoleName.parse("alpha")
    var beta = RoleName.parse("beta")
    assert_true(alpha < beta)
    assert_false(beta < alpha)
    assert_false(alpha < alpha)
    assert_true(alpha <= alpha)
    assert_true(beta > alpha)
    assert_true(beta >= beta)
    assert_true(alpha.copy() == alpha)
    assert_true(alpha != beta)
    assert_false(alpha == beta)


def main() raises:
    test_a_role_name_is_open()
    test_the_longest_role_name_is_32_bytes()
    test_malformed_role_names_are_refused()
    test_the_refusal_says_what_a_role_name_is()
    test_a_role_name_is_a_validated_string_in_json()
    test_json_that_is_no_role_name_is_refused()
    test_role_names_order_by_their_text()
    print("test_role_names: PASS")
