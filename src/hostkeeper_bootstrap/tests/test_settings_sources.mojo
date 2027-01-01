# =============================================================================
# test_settings_sources.mojo -- where the settings are read from: the two sources, the trust rule they are read under, and the
# property lists that cannot be settings.
# =============================================================================
#
# The port of the source tests of crates/hostkeeper-bootstrap/tests/bootstrap/settings.rs (`a_refused_managed_file_is_not_replaced_by_the_
# fallback`, `a_source_owned_by_another_account_is_refused`, `no_source_names_both_paths`, `an_oversized_source_is_refused`,
# `bad_managed_preferences_are_refused_with_the_reason`, `a_managed_link_is_refused`). The values with no form in the settings are
# written as XML text, and the one that has none in XML (a UID) as binary by `BinPlist`.
# =============================================================================

from libc.process_calls import geteuid
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_bootstrap.settings import SettingsError, Sources
from hostkeeper_bootstrap.testing import (
    CA,
    BinPlist,
    farm_plist,
    paths_in,
    plist_entry,
    plist_xml,
    repeat,
    write_bytes_mode,
    write_mode,
)
from hostkeeper_steps._sys import join, symlink
from hostkeeper_steps.fakes import scratch


def _dir(name: String) raises -> String:
    return scratch(test_tmpdir(), "bootstrap_sources_" + name)


def _sources(dir: String) -> Sources:
    return Sources(join(dir, "managed.plist"), join(dir, "bootstrap.toml"), geteuid())


def _error(sources: Sources) -> SettingsError:
    try:
        _ = sources.load()
    except e:
        return e.copy()
    return SettingsError(-1)


# Proves a managed file that is refused is an error: the fallback does not hide it. Catches a profile that is group-writable being
# skipped for the manual file.
def test_a_refused_managed_file_is_not_replaced_by_the_fallback() raises:
    var dir = _dir("refused")
    var paths = paths_in(dir, "")
    write_mode(paths.sources.managed, farm_plist("https://managed.example", ""), 0o666)
    var error = _error(paths.sources)
    assert_equal(error.kind, SettingsError.REFUSED)
    assert_true("managed.plist" in String(error))
    assert_true(String(error).startswith(paths.sources.managed + " is refused: "))


# Proves a file another account owns is refused as the daemon refuses its own config. Catches a source of another owner being trusted.
def test_a_source_owned_by_another_account_is_refused() raises:
    var dir = _dir("owner")
    var paths = paths_in(dir, "")
    var other = Sources(paths.sources.managed, paths.sources.fallback, paths.sources.trusted_uid + 1)
    assert_equal(_error(other).kind, SettingsError.REFUSED)


# Proves with neither source the error names both paths. Catches an error that does not say where the farm values were looked for.
def test_no_source_names_both_paths() raises:
    var dir = _dir("none")
    var sources = _sources(dir)
    var error = _error(sources)
    assert_equal(error.kind, SettingsError.NO_SOURCE)
    assert_equal(
        String(error),
        "no farm values: neither " + sources.managed + " nor " + sources.fallback + " is there",
    )


# Proves a source larger than the bound is refused before it is parsed. Catches an unbounded read of a source.
def test_an_oversized_source_is_refused() raises:
    var dir = _dir("big")
    var paths = paths_in(dir, "")
    write_mode(paths.sources.fallback, repeat("# padding\n", 8000), 0o600)
    var error = _error(paths.sources)
    assert_equal(error.kind, SettingsError.TOO_LARGE)
    assert_equal(String(error), paths.sources.fallback + " is larger than 65536 bytes")


# Proves a managed file that is a link is refused (it is opened without following it), and is not replaced by the fallback. Catches a link
# to a file the attacker owns being read as the managed preferences.
def test_a_managed_link_is_refused() raises:
    var dir = _dir("link")
    var paths = paths_in(dir, "")
    symlink(paths.sources.fallback, paths.sources.managed)
    assert_equal(_error(paths.sources).kind, SettingsError.REFUSED)


# Proves property lists that cannot be settings are refused: not a property list, not a dictionary, and values with no settings form, each
# naming its key. Catches a real, a date, data, a UID or an integer past 64 bits taken as text.
def test_bad_managed_preferences_are_refused_with_the_reason() raises:
    var dir = _dir("bad_plist")
    var managed = join(dir, "managed.plist")
    var sources = _sources(dir)
    write_mode(managed, "not a plist", 0o600)
    assert_equal(_error(sources).kind, SettingsError.NOT_PLIST)
    write_mode(
        managed,
        '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0">\n<array>\n</array>\n</plist>\n',
        0o600,
    )
    var not_dictionary = _error(sources)
    assert_equal(not_dictionary.kind, SettingsError.NOT_PLIST)
    assert_equal(
        String(not_dictionary),
        managed + " is not a property list of one dictionary: the top level is not a dictionary",
    )
    var keys = List[String]()
    var values = List[String]()
    var kinds = List[String]()
    keys.append("a")
    values.append("<real>1.5</real>")
    kinds.append("a real")
    keys.append("b")
    values.append("<date>2026-11-14T10:00:00Z</date>")
    kinds.append("a date")
    keys.append("c")
    values.append("<data>AQ==</data>")
    kinds.append("data")
    keys.append("d")
    values.append("<integer>18446744073709551615</integer>")
    kinds.append("an integer that does not fit 64 bits")
    for i in range(len(keys)):
        var extra = plist_entry(keys[i], "<array>\n" + values[i] + "\n</array>")
        write_mode(managed, farm_plist("https://c.example", extra), 0o600)
        var error = _error(sources)
        assert_equal(error.kind, SettingsError.UNSUPPORTED)
        assert_equal(
            String(error),
            managed
            + " holds "
            + keys[i]
            + ", which is "
            + kinds[i]
            + ": the settings take strings, numbers, booleans, lists and dictionaries",
        )
    var nested = plist_entry("t", "<dict>\n<key>u</key>\n<real>2.5</real>\n</dict>")
    write_mode(managed, farm_plist("https://c.example", nested), 0o600)
    assert_true("holds t.u, which is a real" in String(_error(sources)))


# Proves a UID of a binary property list, which has no XML form, is refused naming its key. Catches a kind of the binary form taken as a
# string.
def test_a_uid_in_a_binary_property_list_is_refused() raises:
    var dir = _dir("uid")
    var managed = join(dir, "managed.plist")
    var plist = BinPlist()
    var keys = List[Int]()
    keys.append(plist.string("coordinator"))
    keys.append(plist.string("ca_sha256"))
    keys.append(plist.string("e"))
    var uid = List[Int]()
    uid.append(plist.uid(1))
    var values = List[Int]()
    values.append(plist.string("https://c.example"))
    values.append(plist.string(CA))
    values.append(plist.array(uid))
    var top = plist.dict(keys, values)
    write_bytes_mode(managed, plist.render(top), 0o600)
    var error = _error(_sources(dir))
    assert_equal(error.kind, SettingsError.UNSUPPORTED)
    assert_true("holds e, which is a uid" in String(error))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
