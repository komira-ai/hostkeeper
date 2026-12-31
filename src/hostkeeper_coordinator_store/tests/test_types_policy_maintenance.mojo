# =============================================================================
# test_types_policy_maintenance.mojo -- the maintenance table of a group's policy.
# =============================================================================
#
# Ports the tests of crates/hostkeeper-coordinator/src/maintenance_policy_tests.rs, with the same assertions:
# the_default_table_is_written_as_nothing_and_read_back_from_nothing,
# a_table_with_every_key_is_written_by_name_and_read_back, a_key_this_build_does_not_know_is_refused (with serde's
# whole text, which the Rust test checks by prefix), xcode_default_is_latest_or_a_version_of_up_to_three_numbers,
# a_table_with_a_bad_xcode_default_is_refused_when_read, every_maintenance_key_is_checked_at_its_bounds and
# the_first_key_out_of_range_in_the_tables_order_is_the_one_named. Added: the array form and a key named twice.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.policy_maintenance import (
    BadXcodeDefault,
    LinuxScope,
    Maintenance,
    RangeError,
    XcodeDefault,
)


def _every_key() -> Maintenance:
    return Maintenance(2, XcodeDefault.of_version_text("26.1"), True, LinuxScope.ALL, 3, 0, 900, 1800)


def _read(text: String, strict: Bool) raises -> Maintenance:
    var doc = parse_document(text)
    return Maintenance.from_json(doc, strict)


def _read_error(text: String, strict: Bool) raises -> String:
    var doc = parse_document(text)
    try:
        _ = Maintenance.from_json(doc, strict)
    except e:
        return String(e)
    return String("no error")


def _checked(table: Maintenance) -> String:
    try:
        table.check()
    except e:
        return String(e)
    return String("ok")


# Proves the default table is no Xcode kept, the newest Xcode, no major macOS, security updates, a batch of 1, one
# host serving, no deadline and the platform's return time; it is written `{}`, `{}` reads as it, and it passes the
# check. Catches a default written into every group's file, or a key read with another default.
def test_the_default_table_is_written_as_nothing_and_read_back_from_nothing() raises:
    var table = Maintenance()
    assert_equal(table.xcode_keep, 0)
    assert_true(table.xcode_default == XcodeDefault())
    assert_false(table.macos_major)
    assert_true(table.linux_scope == LinuxScope.SECURITY)
    assert_equal(table.batch, 1)
    assert_equal(table.min_serving, 1)
    assert_equal(table.drain_deadline_secs, 0)
    assert_equal(table.return_secs, 0)
    assert_equal(write_text(table.to_json()), "{}")
    assert_true(_read("{}", True) == table)
    assert_equal(_checked(table), "ok")


# Proves a table with every key away from its default is written with each key under its name, and read back equal; a
# key at its default beside one that is not is left out. Catches a key lost in the file or a default written beside
# another key.
def test_a_table_with_every_key_is_written_by_name_and_read_back() raises:
    var table = _every_key()
    var written = write_text(table.to_json())
    assert_equal(
        written,
        '{"xcode_keep":2,"xcode_default":"26.1","macos_major":true,"linux_scope":"all","batch":3,"min_serving":0,'
        '"drain_deadline_secs":900,"return_secs":1800}',
    )
    assert_true(_read(written, True) == table)
    assert_true(_read(written, False) == table)
    assert_equal(_checked(table), "ok")
    var one = Maintenance()
    one.batch = 2
    assert_equal(write_text(one.to_json()), '{"batch":2}')


# Proves a key this build does not know is refused with the keys it knows named, a Linux scope that is neither
# `security` nor `all` is refused, and a wrong type is refused. Catches a key a newer release added read as absent.
def test_a_key_this_build_does_not_know_is_refused() raises:
    assert_equal(
        _read_error('{"reboot":true}', True),
        "unknown field `reboot`, expected one of `xcode_keep`, `xcode_default`, `macos_major`, `linux_scope`, `batch`,"
        " `min_serving`, `drain_deadline_secs`, `return_secs`",
    )
    assert_equal(
        _read_error('{"linux_scope":"kernel"}', False), "unknown variant `kernel`, expected `security` or `all`"
    )
    assert_equal(_read_error('{"batch":null}', False), "invalid type: null, expected u32")
    assert_equal(_read_error('{"batch":-1}', False), "invalid value: integer `-1`, expected u32")
    assert_equal(_read_error("3", False), "invalid type: integer `3`, expected struct Maintenance")


# Proves a table named twice in the text is refused when the text is read (serde's strict reader) and the last wins
# when a parsed value is read. Catches a duplicate key taken silently from a stored column.
def test_a_key_named_twice_is_refused_when_the_text_is_read() raises:
    assert_equal(_read_error('{"batch":2,"batch":3}', True), "duplicate field `batch`")
    assert_equal(_read('{"batch":2,"batch":3}', False).batch, 3)


# Proves a table written as an array reads its elements as the keys in order and the rest as defaults. Catches the
# sequence form of serde's derived reader being refused.
def test_a_table_written_as_an_array_reads_by_position() raises:
    var table = _read("[2]", True)
    assert_equal(table.xcode_keep, 2)
    assert_equal(table.batch, 1)


# Proves `xcode_default` is `latest` or 1 to 3 numbers of 1 to 4 digits joined by `.`; every other text is refused with
# the text named; a version reads back as the text it was read from. Catches a version `xcode-select` would be pointed
# at that is no version (an empty number, a fourth number, a fifth digit, a letter, a sign), or `Latest` in another case.
def test_xcode_default_is_latest_or_a_version_of_up_to_three_numbers() raises:
    assert_true(XcodeDefault.parse("latest") == XcodeDefault())
    var goods = List[String]()
    goods.append("26")
    goods.append("26.1")
    goods.append("26.1.1")
    goods.append("9999.0.1")
    for i in range(len(goods)):
        var parsed = XcodeDefault.parse(goods[i])
        assert_true(parsed == XcodeDefault.of_version_text(goods[i]))
        assert_equal(parsed.as_text(), goods[i])
        assert_equal(String(parsed), goods[i])
    var bads = List[String]()
    bads.append("")
    bads.append("Latest")
    bads.append("26.")
    bads.append(".1")
    bads.append("27.2.1.9999")
    bads.append("12345")
    bads.append("26.1b")
    bads.append("26 1")
    bads.append("-1")
    bads.append("1..2")
    for i in range(len(bads)):
        var refused = False
        try:
            _ = XcodeDefault.parse(bads[i])
        except e:
            refused = True
            assert_true(e == BadXcodeDefault(bads[i]))
        assert_true(refused, bads[i])
    var text = String()
    try:
        _ = XcodeDefault.parse("26.")
    except e:
        text = String(e)
    assert_equal(
        text, 'xcode_default "26." is neither latest nor a version of 1 to 3 numbers of 1 to 4 digits joined by .'
    )
    assert_equal(XcodeDefault().as_text(), "latest")
    assert_equal(XcodeDefault.of_version_text("26.1").as_text(), "26.1")


# Proves a table whose `xcode_default` is not `latest` or a version is refused when read, with the text of the
# refusal, and a good one is read. Catches a bad Xcode version stored in a group and met when a Mac is maintained.
def test_a_table_with_a_bad_xcode_default_is_refused_when_read() raises:
    assert_equal(
        _read_error('{"xcode_default":"26.1b"}', False),
        'xcode_default "26.1b" is neither latest nor a version of 1 to 3 numbers of 1 to 4 digits joined by .',
    )
    assert_true(_read('{"xcode_default":"latest"}', False) == Maintenance())
    assert_equal(_read_error('{"xcode_default":5}', False), "invalid type: integer `5`, expected a string")


# Proves each key's range is checked at its bounds: the last value inside is taken and the first outside is refused with
# the exact reason; a version as `xcode_default` needs an `xcode_keep` of 1 or more; a drain deadline of any length is
# taken. Catches an off-by-one at a bound stored and acted on.
def test_every_maintenance_key_is_checked_at_its_bounds() raises:
    var m = Maintenance()
    m.xcode_keep = 4
    assert_equal(_checked(m), "ok")
    m.xcode_keep = 5
    assert_equal(_checked(m), "xcode_keep is over 4")
    m = Maintenance()
    m.xcode_default = XcodeDefault.of_version_text("26.1")
    assert_equal(_checked(m), "xcode_default names 26.1, but an xcode_keep of 0 keeps no Xcode")
    m.xcode_keep = 1
    assert_equal(_checked(m), "ok")
    m = Maintenance()
    m.batch = 1
    assert_equal(_checked(m), "ok")
    m.batch = 10000
    assert_equal(_checked(m), "ok")
    m.batch = 0
    assert_equal(_checked(m), "batch is not 1 to 10000")
    m.batch = 10001
    assert_equal(_checked(m), "batch is not 1 to 10000")
    m = Maintenance()
    m.min_serving = 0
    assert_equal(_checked(m), "ok")
    m.min_serving = 10000
    assert_equal(_checked(m), "ok")
    m.min_serving = 10001
    assert_equal(_checked(m), "min_serving is over 10000")
    m = Maintenance()
    m.return_secs = 0
    assert_equal(_checked(m), "ok")
    m.return_secs = 60
    assert_equal(_checked(m), "ok")
    m.return_secs = 86400
    assert_equal(_checked(m), "ok")
    m.return_secs = 59
    assert_equal(_checked(m), "return_secs is not 0 or 60 to 86400")
    m.return_secs = 86401
    assert_equal(_checked(m), "return_secs is not 0 or 60 to 86400")
    m = Maintenance()
    m.drain_deadline_secs = UInt64.max
    assert_equal(_checked(m), "ok")


# Proves that when several keys are out of range the first in the table's order is named. Catches a refusal that names
# a later key than the first.
def test_the_first_key_out_of_range_in_the_tables_order_is_the_one_named() raises:
    var m = Maintenance()
    m.xcode_keep = 5
    m.batch = 0
    m.return_secs = 1
    assert_equal(_checked(m), "xcode_keep is over 4")
    m = Maintenance()
    m.batch = 0
    m.min_serving = 10001
    m.return_secs = 1
    assert_equal(_checked(m), "batch is not 1 to 10000")
    m = Maintenance()
    m.min_serving = 10001
    m.return_secs = 1
    assert_equal(_checked(m), "min_serving is over 10000")


# Proves the scope and the range error read as they are written and compare field by field. Catches an equality that
# ignores a field, which would keep a changed table from being written.
def test_tables_compare_by_every_field() raises:
    assert_true(LinuxScope.ALL != LinuxScope.SECURITY)
    assert_equal(String(LinuxScope.ALL), "all")
    assert_true(RangeError("a") == RangeError("a"))
    assert_true(RangeError("a") != RangeError("b"))
    var base = Maintenance()
    var edits = List[Maintenance]()
    for i in range(8):
        var m = Maintenance()
        if i == 0:
            m.xcode_keep = 1
        elif i == 1:
            m.xcode_default = XcodeDefault.of_version_text("1")
        elif i == 2:
            m.macos_major = True
        elif i == 3:
            m.linux_scope = LinuxScope.ALL
        elif i == 4:
            m.batch = 2
        elif i == 5:
            m.min_serving = 2
        elif i == 6:
            m.drain_deadline_secs = 1
        else:
            m.return_secs = 1
        edits.append(m^)
    for i in range(len(edits)):
        assert_true(edits[i] != base)
        assert_true(edits[i] == edits[i].copy())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
