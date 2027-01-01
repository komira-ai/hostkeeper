# =============================================================================
# test_launchd_plist.mojo -- the program a launchd plist starts, as launchd chooses it.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/launchd_plist_tests.rs (plist_program_is_the_program_key_else_the_first_argument),
# and tests of the references its decoder reads.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_mac.launchd_plist import plist_program

comptime GOOD = "/usr/local/lib/web/current/bin/web"
comptime BAD = "/usr/local/lib/web/1.0.0/bin/web"


def _plist(first: String) -> String:
    return "<key>ProgramArguments</key>\n<array>\n<string>" + first + "</string>\n</array>\n"


def _program(value: String) -> String:
    return "<key>Program</key>\n<string>" + value + "</string>\n"


def _some(text: String) -> Optional[String]:
    return Optional[String](text)


def _equal(found: Optional[String], expected: Optional[String]) raises:
    assert_equal(Bool(found), Bool(expected))
    if found:
        assert_equal(found.value(), expected.value())


# Proves plist_program gives the `Program` string when the plist has that key, over a `ProgramArguments` that follows or precedes
# it, else the first `ProgramArguments` string; a `Program` key not followed by a string, or a string never closed, gives nothing
# rather than the arguments; a commented-out `Program` is skipped. Catches the daemon hashing a file launchd does not start.
def test_plist_program_is_the_program_key_else_the_first_argument() raises:
    var arguments = _plist(BAD)
    _equal(plist_program(arguments), _some(BAD))
    _equal(plist_program(_program(GOOD)), _some(GOOD))
    _equal(plist_program(_program(GOOD) + arguments), _some(GOOD))
    _equal(plist_program(arguments + _program(GOOD)), _some(GOOD))
    _equal(plist_program("<key>Program</key><true/>" + arguments), Optional[String]())
    _equal(plist_program("<key>Program</key><string>" + String(GOOD)), Optional[String]())
    _equal(plist_program("<!-- " + _program(GOOD) + " -->" + arguments), _some(BAD))
    _equal(plist_program("<plist><dict></dict></plist>"), Optional[String]())
    _equal(plist_program(""), Optional[String]())


# Proves a decimal, a hexadecimal and the five named references of the string are decoded, an unknown or malformed reference is
# kept as written, and a reference to a surrogate or past U+10FFFF is not a character. Catches a path read with its references
# undecoded, or a malformed reference swallowed.
def test_references_are_decoded_and_the_others_kept() raises:
    _equal(plist_program(_program("&#47;bin&#x2F;a&amp;b")), _some("/bin/a&b"))
    _equal(plist_program(_program("&lt;&gt;&quot;&apos;")), _some("<>\"'"))
    _equal(plist_program(_program("&#X41;&#+66;")), _some("AB"))
    _equal(plist_program(_program("a&nosuch;b")), _some("a&nosuch;b"))
    _equal(plist_program(_program("a&b")), _some("a&b"))
    _equal(plist_program(_program("&#;&#x;&#xZZ;&#12a;")), _some("&#;&#x;&#xZZ;&#12a;"))
    _equal(plist_program(_program("&#xD800;&#x110000;&#99999999999;")), _some("&#xD800;&#x110000;&#99999999999;"))
    _equal(plist_program(_program("&#x1F600;")), _some(chr(0x1F600)))


# Proves an unclosed comment runs to the end of the text and white space around the string is dropped. Catches a plist that
# hides a program behind a comment never closed being read.
def test_an_unclosed_comment_hides_the_rest_and_white_space_is_trimmed() raises:
    _equal(plist_program(_plist(GOOD) + "<!-- " + _program(BAD)), _some(GOOD))
    _equal(plist_program("<key>Program</key>\n  <string>\n  " + String(GOOD) + "\n  </string>"), _some(GOOD))
    _equal(plist_program("<key>ProgramArguments</key><string>" + String(BAD) + "</string>"), Optional[String]())
    _equal(plist_program("<key>ProgramArguments</key><array><true/></array>"), Optional[String]())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
