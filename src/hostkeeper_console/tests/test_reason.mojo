# =============================================================================
# test_reason.mojo -- the reason of a console audit line (reason.mojo).
# =============================================================================
#
# Ports (crates/hostkeeper-console/src/reason_tests.rs): the_reason_is_the_operators_then_the_details,
# a_reason_over_the_cap_is_cut.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_console.reason import MAX_REASON_BYTES, audit_reason


def _repeat(c: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += c
    return out^


def _detail(key: String, value: String) -> Tuple[String, String]:
    return (key, value)


# Proves: the operator's reason comes first and each detail follows as `; key=value`, in order, by exact equality, and with no
# reason the details stand alone.
# Catches: details put before the operator's reason (which a cut would then lose), a detail dropped, and a leading separator.
def test_the_reason_is_the_operators_then_the_details() raises:
    var details = List[Tuple[String, String]]()
    details.append(_detail("session", "ab12"))
    details.append(_detail("kind", "serial"))
    assert_equal(audit_reason("boot order", details), "boot order; session=ab12; kind=serial")
    assert_equal(audit_reason("boot order", List[Tuple[String, String]]()), "boot order")
    var cause = List[Tuple[String, String]]()
    cause.append(_detail("cause", "busy"))
    assert_equal(audit_reason("", cause), "cause=busy")


# Proves: a reason over the cap is cut to exactly 256 bytes, keeping the operator's reason whole and the details as far as they
# fit; a cut that would split a character stops before it, and a reason of exactly 256 bytes is kept whole.
# Catches: an audit line refused or overrun for a long reason, and a cut in the middle of a multi-byte character, which would not
# be a string.
def test_a_reason_over_the_cap_is_cut() raises:
    var reason = _repeat("r", 250)
    var session = _repeat("0123456789abcdef", 4)
    var details = List[Tuple[String, String]]()
    details.append(_detail("session", session))
    var cut = audit_reason(reason, details)
    assert_equal(len(cut.as_bytes()), MAX_REASON_BYTES)
    assert_equal(cut, String(reason, "; sess"))

    var none = List[Tuple[String, String]]()
    var exact = _repeat("x", MAX_REASON_BYTES)
    assert_equal(audit_reason(exact, none), exact)
    assert_equal(audit_reason(String(exact, "y"), none), exact)

    var wide = String(_repeat("x", MAX_REASON_BYTES - 1), chr(0xE9))
    assert_equal(len(wide.as_bytes()), MAX_REASON_BYTES + 1)
    assert_equal(audit_reason(wide, none), _repeat("x", MAX_REASON_BYTES - 1))


# Proves: a multi-byte character wholly inside the cap is kept, and a three-byte character cut after its first byte, or its second,
# is dropped whole.
# Catches: a cut that backs up by a fixed one byte, which splits a three-byte character.
def test_a_cut_backs_up_over_every_byte_of_a_long_character() raises:
    var none = List[Tuple[String, String]]()
    var kept = String(_repeat("x", MAX_REASON_BYTES - 2), chr(0xE9))
    assert_equal(audit_reason(kept, none), kept)
    var one = String(_repeat("x", MAX_REASON_BYTES - 1), chr(0x20AC))
    assert_equal(audit_reason(one, none), _repeat("x", MAX_REASON_BYTES - 1))
    var two = String(_repeat("x", MAX_REASON_BYTES - 2), chr(0x20AC))
    assert_equal(audit_reason(two, none), _repeat("x", MAX_REASON_BYTES - 2))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
