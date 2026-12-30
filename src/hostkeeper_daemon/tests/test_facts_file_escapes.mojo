# =============================================================================
# test_facts_file_escapes.mojo -- the facts file's JSON strings: every control character is escaped as `serde_json` escapes it.
# =============================================================================
#
# The Rust writer is `serde_json`, which writes `"` and `\` with a backslash, the control characters below 0x20 as `\b`, `\f`,
# `\n`, `\r` and `\t` where it has a short form and as `\u00xx` (lower-case hex) otherwise, and everything else as it is. The
# Rust tests of crates/hostkeeper-daemon/src/facts_file_tests.rs run `serde_json`, which this port replaces with the hand-written
# `render`; these tests hold `render` to the same bytes for the control characters (the first test of test_facts_file.mojo holds the
# quote, the backslash and the line feed).
#
# Not ported: none (written for the Mojo port: the rendering by hand is its own).
#
# Deviations from the Rust: none. The control characters are made with `chr`, so that the test file holds no raw control byte.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_daemon.facts_file import render
from hostkeeper_daemon.link_seam import Label, LinkPlatform, PushedFacts


def _text(bytes: List[UInt8]) -> String:
    return String(unsafe_from_utf8=Span(bytes))


# Proves a host id holding backspace, form feed, carriage return and tab is written with their short escapes `\b`, `\f`, `\r` and
# `\t`, and the control characters 0x01 and 0x1f with `\u0001` and `\u001f` (four hex digits, lower case). Catches a control
# character written raw, which a JSON reader refuses, or an escape of another spelling.
def test_control_characters_are_escaped_as_serde_json_escapes_them() raises:
    var host = "a" + chr(8) + "b" + chr(12) + "c" + chr(13) + "d" + chr(9) + "e" + chr(1) + "f" + chr(31) + "g"
    var facts = PushedFacts(UInt64(1), host, "web", List[Label]())
    assert_equal(
        _text(render(facts, LinkPlatform(LinkPlatform.LINUX_X86_64))),
        '{"schema":1,"host_id":"a\\bb\\fc\\rd\\te\\u0001f\\u001fg","host_group":"web","platform":"linux-x86_64","labels":{}}\n',
    )


# Proves the characters JSON does not need escaped are written as they are: the slash, DEL (0x7f), and a non-ASCII letter; and a
# label key and value are escaped the same way as the other strings. Catches an escape of the slash, DEL or a multi-byte letter, and
# labels written raw.
def test_other_characters_are_written_as_they_are_and_labels_are_escaped() raises:
    var labels = List[Label]()
    labels.append(Label("k" + chr(10) + "1", "v" + chr(2) + "/" + chr(127) + chr(233)))
    var facts = PushedFacts(UInt64(2), "a/b", "g", labels^)
    assert_equal(
        _text(render(facts, LinkPlatform(LinkPlatform.DARWIN_ARM64))),
        '{"schema":1,"host_id":"a/b","host_group":"g","platform":"darwin-arm64","labels":{"k\\n1":"v\\u0002/'
        + chr(127)
        + chr(233)
        + '"}}\n',
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
