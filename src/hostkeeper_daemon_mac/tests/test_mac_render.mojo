# =============================================================================
# test_mac_render.mojo -- a property list of managed preferences as TOML text.
# =============================================================================
#
# The port of the tests of `render` of crates/hostkeeper-daemon/src/mac_config.rs (values_the_config_cannot_hold_are_refused_naming_
# their_key, an_integer_above_i64_max_is_refused, a_file_that_is_not_a_plist_is_refused, a_top_level_that_is_not_a_dictionary_is_
# refused) over `render` itself, and of the kinds of value the config files hold.
#
# Deviations from the Rust: the TOML text is the inline form of `mac_render` (the Rust's is `[table]` sections), so the expected
# texts are those of this module.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon_mac.mac_render import quoted, render

comptime HEAD = '<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n<plist version="1.0">\n'


def _list(body: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in (HEAD + body + "</plist>\n").as_bytes():
        out.append(b)
    return out^


def _text(body: String) raises -> String:
    return render(_list(body))


def _refusal(bytes: List[UInt8]) raises -> String:
    var failure = String()
    var made = False
    try:
        _ = render(bytes)
        made = True
    except e:
        failure = String(e)
    if made:
        raise Error("the list was rendered")
    return failure^


# Proves each kind of value a config holds renders as its TOML form: a string with every escape, a boolean of either value, an
# integer, a real, an array (of strings and of tables) and nested dictionaries as inline tables, an empty one as `{}`. Catches a
# value rendered as another kind, or a string that breaks out of its quotes.
def test_each_kind_of_value_renders_as_toml() raises:
    assert_equal(_text("<dict/>"), "")
    assert_equal(_text("<dict><key>a</key><string>x</string></dict>"), '"a" = "x"\n')
    assert_equal(_text("<dict><key>t</key><true/><key>f</key><false/></dict>"), '"t" = true\n"f" = false\n')
    assert_equal(_text("<dict><key>n</key><integer>-7</integer></dict>"), '"n" = -7\n')
    assert_equal(_text("<dict><key>r</key><real>1.5</real></dict>"), '"r" = 1.5\n')
    assert_equal(
        _text("<dict><key>l</key><array><string>a</string><string>b</string></array></dict>"), '"l" = ["a", "b"]\n'
    )
    assert_equal(_text("<dict><key>l</key><array/></dict>"), '"l" = []\n')
    assert_equal(
        _text("<dict><key>s</key><array><dict><key>name</key><string>lan</string></dict></array></dict>"),
        '"s" = [{ "name" = "lan" }]\n',
    )
    assert_equal(_text("<dict><key>d</key><dict><key>k</key><true/><key>e</key><dict/></dict></dict>"), '"d" = { "k" = true, "e" = {} }\n')


# Proves a string is quoted so it reads back the same: the quote, the backslash, a line feed, a tab and the delete character are
# escaped. Catches a string with a quote that ends the value early.
def test_a_string_is_quoted_with_its_escapes() raises:
    assert_equal(quoted('a"b\\c\nd\te'), '"a\\"b\\\\c\\nd\\te"')
    assert_equal(quoted("\x7f"), '"\\u007f"')
    assert_equal(quoted(""), '""')


# Proves a value a TOML file cannot hold is refused naming its dotted key, an array element by its index: a date, data and an
# integer above the signed 64-bit range. Catches a date or data written as a string, or an integer that wraps.
def test_a_value_the_config_cannot_hold_is_refused_naming_its_key() raises:
    assert_equal(
        _refusal(_list("<dict><key>when</key><date>2026-10-01T00:00:00Z</date></dict>")),
        "when is a date, which a TOML file cannot hold",
    )
    assert_equal(
        _refusal(_list("<dict><key>t</key><dict><key>blob</key><data>AAEC</data></dict></dict>")),
        "t.blob is data, which a TOML file cannot hold",
    )
    assert_equal(
        _refusal(_list("<dict><key>l</key><array><string>a</string><date>2026-10-01T00:00:00Z</date></array></dict>")),
        "l[1] is a date, which a TOML file cannot hold",
    )
    assert_equal(
        _refusal(_list("<dict><key>n</key><integer>18446744073709551615</integer></dict>")),
        "n does not fit a signed 64-bit integer",
    )


# Proves a binary list renders as an XML one does, and a uid in it is refused naming its key. Catches the binary reader's list
# refused, or a uid written as an integer.
def test_a_binary_list_renders_and_a_uid_is_refused() raises:
    var head = String("bplist00")
    var body = List[UInt8]()
    for b in head.as_bytes():
        body.append(b)
    # object 0: a dictionary of one pair (key object 1, value object 2); 1: the string "u"; 2: the uid 1.
    var objects = List[UInt8]()
    objects.append(0xD1)
    objects.append(0x01)
    objects.append(0x02)
    objects.append(0x51)
    objects.append(UInt8(ord("u")))
    objects.append(0x80)
    objects.append(0x01)
    body.extend(objects^)
    body.append(8)
    body.append(11)
    body.append(13)
    for _ in range(5):
        body.append(0)
    body.append(0)
    body.append(1)
    body.append(1)
    for _ in range(7):
        body.append(0)
    body.append(3)
    for _ in range(8):
        body.append(0)
    for _ in range(7):
        body.append(0)
    body.append(15)
    assert_equal(_refusal(body), "u is a uid, which a TOML file cannot hold")


# Proves a text that is no property list, and a list whose top level is not a dictionary, are refused with their reasons. Catches
# a config made from text that is not a list.
def test_what_is_not_a_dictionary_list_is_refused() raises:
    var text = _refusal(_list("<dict><key>a</key>"))
    assert_true(text.startswith("not a property list: "))
    assert_equal(_refusal(_list("<array/>")), "not a dictionary at its top level")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
