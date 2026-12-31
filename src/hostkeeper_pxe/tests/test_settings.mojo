# =============================================================================
# test_settings.mojo -- the settings file of `pxe`: how its tables expand into flags, what is refused, and the trust the
# file must have.
#
# The port of crates/hostkeeper-pxe/src/settings_tests.rs, with the same names:
# a_string_an_integer_and_an_array_expand_to_flags, a_file_that_is_not_settings_is_refused_by_name,
# the_file_must_be_the_owners_and_not_writable_by_others and the_repositories_key_expands_to_its_flag. Every case of the
# Rust tests is here.
#
# New in the Mojo port: a table that is not a table of a file that reads, the texts of `Settings`, and the keys of a value
# that is not a table, refused rather than read as none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from toml import TomlValue, parse_toml

from hostkeeper_steps._sys import chmod, geteuid, join

from hostkeeper_pxe._sys import write_bytes
from hostkeeper_pxe.settings import Settings, SettingsError, _sorted_keys, parse, read
from hostkeeper_pxe.testing import bytes_of, scratch


def _args(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item.copy())
    return out^


def _parsed(text: String) raises -> Settings:
    return parse(text)


def _refusal(text: String) -> String:
    """The refusal of `text`, empty when it is accepted."""
    try:
        _ = parse(text)
    except e:
        return e.message
    return String()


def test_a_string_an_integer_and_an_array_expand_to_flags() raises:
    """Proves strings and integers become `--key value`, an array one pair per element in order, and an absent `[prepare]`
    expands to nothing. Catches an array collapsed to its first element, an integer dropped, and a `[prepare]` table read
    into the flags of `serve`."""
    var settings = _parsed(
        '[serve]\nmode = "router"\nuser-id = 65534\nreinstall = ["web-1", "web-2"]\n'
        + '[prepare]\nplatform = ["linux-arm64"]\ndownload-timeout-secs = 600\n'
    )
    assert_true(
        settings.serve
        == _args("--mode", "router", "--reinstall", "web-1", "--reinstall", "web-2", "--user-id", "65534")
    )
    assert_true(settings.prepare == _args("--download-timeout-secs", "600", "--platform", "linux-arm64"))
    var bare = _parsed('[serve]\nmode = "proxy"\nreinstall = []\n')
    assert_true(bare.serve == _args("--mode", "proxy"))
    assert_equal(len(bare.prepare), 0)


def test_a_file_that_is_not_settings_is_refused_by_name() raises:
    """Proves each file that is not a settings file is refused with the line that says why. Catches a key of another table, a
    value of a type no flag takes, and a missing `[serve]` being read as a file of no flags."""
    var bad = '[serve] "bad": a value is a string or an integer, or an array of them'
    assert_equal(
        _refusal('mode = "proxy"\n'), 'key "mode" is not a table of this file: only [serve] and [prepare]'
    )
    assert_equal(_refusal('[prepare]\ngh = "/x"\n'), "there is no [serve] table")
    assert_equal(_refusal("serve = 1\n"), '"serve" must be a table')
    assert_equal(_refusal('[serve]\nmode = "proxy"\n[prepare]\n'), "")
    assert_equal(_refusal("[serve]\nbad = true\n"), bad)
    assert_equal(_refusal("[serve]\nbad = 1.5\n"), bad)
    assert_equal(_refusal("[serve.bad]\nx = 1\n"), bad)
    assert_equal(_refusal("[serve]\nbad = [true]\n"), bad)
    assert_equal(_refusal("[serve]\nbad = [[1]]\n"), bad)
    assert_equal(_refusal("[serve]\nbad = 2030-05-27\n"), bad)
    assert_equal(
        _refusal('[serve]\nmode = "proxy"\n[prepare]\nbad = false\n'),
        '[prepare] "bad": a value is a string or an integer, or an array of them',
    )
    assert_true(_refusal("[serve\n").byte_length() > 0)
    assert_equal(_refusal('prepare = 3\n[serve]\nmode = "proxy"\n'), '"prepare" must be a table')


def test_the_file_must_be_the_owners_and_not_writable_by_others() raises:
    """Proves the file is read with the trust of a config: its owner, its mode, UTF-8. Catches a settings file that anyone
    could have written being obeyed as root's."""
    var dir = scratch("settings")
    var path = join(dir, "pxe.toml")
    write_bytes(path, bytes_of('[serve]\nmode = "proxy"\n'))
    chmod(path, 0o600)
    var owner = geteuid()
    assert_true(read(path, owner).serve == _args("--mode", "proxy"))
    var other = String()
    try:
        _ = read(path, owner + 1)
    except e:
        other = e.message
    assert_true(other.startswith(path + ": "))
    chmod(path, 0o660)
    var writable = String()
    try:
        _ = read(path, owner)
    except e:
        writable = e.message
    assert_true(writable.startswith(path + ": "))
    assert_true(writable.endswith("lets the group or others write it"))
    chmod(path, 0o600)
    var junk = List[UInt8]()
    junk.append(0xFF)
    junk.append(0xFE)
    write_bytes(path, junk)
    var utf8 = String()
    try:
        _ = read(path, owner)
    except e:
        utf8 = e.message
    assert_equal(utf8, path + ": not UTF-8")
    write_bytes(path, bytes_of("[prepare]\n"))
    var noserve = String()
    try:
        _ = read(path, owner)
    except e:
        noserve = e.message
    assert_equal(noserve, path + ": there is no [serve] table")
    var missing = String()
    try:
        _ = read(join(dir, "none.toml"), owner)
    except e:
        missing = e.message
    assert_true("none.toml: " in missing)
    assert_true(missing.endswith("No such file or directory (os error 2)"))


def test_the_repositories_key_expands_to_its_flag() raises:
    """Proves a `[serve]` key `repositories` expands to `--repositories <dir>`, the flag that names the directory of the
    installed hosts' repository entries. Catches a settings reader that knows only a fixed list of keys and drops this one."""
    var settings = _parsed('[serve]\nrepositories = "/etc/pxe/repositories"\n')
    assert_true(settings.serve == _args("--repositories", "/etc/pxe/repositories"))


def test_the_settings_and_their_errors_write_their_text() raises:
    """Proves `Settings` and `SettingsError` compare and write. Catches a refusal that says nothing."""
    var a = _parsed('[serve]\nmode = "proxy"\n')
    var b = _parsed('[serve]\nmode = "router"\n')
    assert_true(a != b)
    assert_true(a == a.copy())
    assert_equal(String(a), "Settings { serve: 2 arguments, prepare: 0 arguments }")
    assert_equal(String(SettingsError("x")), "x")
    assert_true(SettingsError("x") != SettingsError("y"))


def test_the_keys_of_a_value_that_is_not_a_table_are_refused_not_dropped() raises:
    """Proves that reading the keys of a value that is not a table raises a `SettingsError` saying so, with the TOML reader's
    reason, and that a table's keys come back in byte order. Catches a failed read of the keys taken as a table with no keys,
    which would drop every flag of the table without a word."""
    var refused = String()
    try:
        _ = _sorted_keys(TomlValue(string="router"))
    except e:
        refused = String(e)
    assert_equal(refused, "the keys of the value cannot be read: expected table, found string")
    var table = parse_toml(String("b = 1\na = 2\nB = 3\n").as_bytes())
    assert_true(_sorted_keys(table) == _args("B", "a", "b"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
