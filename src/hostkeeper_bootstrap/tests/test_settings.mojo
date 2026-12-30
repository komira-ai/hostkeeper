# =============================================================================
# test_settings.mojo -- the farm values and the tunables: where they are read from, what they default to, what refuses them, and the
# daemon config they make.
# =============================================================================
#
# The port of crates/hostkeeper-bootstrap/tests/bootstrap/settings.rs (the tests of the values; the sources and their refusals are in
# test_settings_sources.mojo), and the exact text of the two files the bootstrap writes: `hostkeeper.toml`, through komira's
# `write_toml`, as the Rust `toml` crate writes the table (keys in byte order, the header line first). A property list is written as XML
# text, and as binary by `BinPlist`, since komira writes the XML form only.
# =============================================================================

from libc.process_calls import geteuid
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_bootstrap.settings import (
    DEFAULT_RELEASE_CHANNEL,
    DEFAULT_TEAM_ID,
    HEADER,
    Bounds,
    Settings,
    SettingsError,
    Signers,
    Sources,
)
from hostkeeper_bootstrap.testing import (
    BASE,
    CA,
    BinPlist,
    farm_plist,
    leaf_hex,
    paths_in,
    plist_entry,
    plist_string,
    plist_xml,
    settings_text,
    write_bytes_mode,
    write_mode,
)
from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_steps._sys import join
from hostkeeper_steps.fakes import scratch


def _dir(name: String) raises -> String:
    return scratch(test_tmpdir(), "bootstrap_settings_" + name)


def _sources(dir: String) -> Sources:
    return Sources(join(dir, "managed.plist"), join(dir, "bootstrap.toml"), geteuid())


def _refusal(path: String, text: String) -> SettingsError:
    try:
        _ = Settings.parse(path, text)
    except e:
        return e.copy()
    return SettingsError(-1)


def _text_of(extra: String) -> String:
    return String(_refusal("settings.toml", settings_text(extra)))


# Proves the farm's two values come from the managed preferences of dev.hostkeeper.config; every other key has its default, and the default
# release channel and Team ID are the public ones. Catches a default that drifted, or a value read from the wrong key.
def test_farm_values_are_read_from_the_managed_preference_domain() raises:
    var dir = _dir("managed")
    write_mode(join(dir, "managed.plist"), farm_plist("https://managed.example", ""), 0o600)
    var settings = _sources(dir).load()
    assert_equal(settings.coordinator, "https://managed.example")
    assert_equal(settings.ca_sha256, CA)
    assert_equal(settings.release_channel, DEFAULT_RELEASE_CHANNEL)
    assert_equal(settings.release_channel, "https://packages.komira.ai")
    assert_equal(settings.team_id, DEFAULT_TEAM_ID)
    assert_equal(settings.team_id, "U7RTX4XD3X")
    assert_true(settings.bounds == Bounds())
    assert_equal(len(settings.macos_pkg_signers), 0)
    assert_true(settings.trusted_signers.hosted_runner)


# Proves the defaults of the bounds are the ones the design names. Catches a bound that changed without the design.
def test_the_default_bounds_are_the_designs() raises:
    var bounds = Bounds()
    assert_equal(bounds.fetch_timeout_secs, UInt64(1800))
    assert_equal(bounds.connect_timeout_secs, UInt64(30))
    assert_equal(bounds.max_package_bytes, UInt64(536_870_912))
    assert_equal(bounds.tool_timeout_secs, UInt64(60))
    assert_equal(bounds.installer_timeout_secs, UInt64(600))
    assert_equal(bounds.wait_secs, UInt64(900))
    assert_equal(bounds.retry_secs, UInt64(30))
    var signers = Signers()
    assert_equal(signers.organisation, "komira-ai")
    assert_equal(signers.workflow, ".github/workflows/release.yml")
    assert_equal(len(signers.refs), 1)
    assert_equal(signers.refs[0], "refs/tags/*")
    assert_true(signers.hosted_runner)


# Proves tunables arrive in the managed domain as nested dictionaries, arrays and integers, and override the defaults, and a trailing `/` of
# the channel is dropped. Catches a dictionary that is not read as a table, or a channel that keeps its slash.
def test_the_managed_domain_carries_tunables_as_dictionaries_and_arrays() raises:
    var dir = _dir("tunables")
    var bounds = plist_entry(
        "bounds",
        "<dict>\n<key>wait_secs</key>\n<integer>120</integer>\n<key>retry_secs</key>\n<integer>7</integer>\n</dict>",
    )
    var signers = plist_entry("trusted_signers", "<dict>\n<key>hosted_runner</key>\n<false/>\n</dict>")
    var extra = (
        plist_entry("team_id", plist_string("ABCDE12345"))
        + plist_entry("release_channel", plist_string("https://mirror.example/"))
        + plist_entry("macos_pkg_signers", "<array>\n" + plist_string(leaf_hex()) + "\n</array>")
        + bounds
        + signers
    )
    write_mode(join(dir, "managed.plist"), farm_plist("https://managed.example", extra), 0o644)
    var settings = _sources(dir).load()
    assert_equal(settings.team_id, "ABCDE12345")
    assert_equal(settings.release_channel, "https://mirror.example")
    assert_equal(len(settings.macos_pkg_signers), 1)
    assert_equal(settings.macos_pkg_signers[0], leaf_hex())
    assert_equal(settings.bounds.wait_secs, UInt64(120))
    assert_equal(settings.bounds.retry_secs, UInt64(7))
    assert_false(settings.trusted_signers.hosted_runner)
    assert_equal(settings.trusted_signers.organisation, "komira-ai")


# Proves the binary form of a property list is read as the XML form is. Catches a source that only reads one of the two forms macOS writes.
def test_a_binary_property_list_is_read() raises:
    var dir = _dir("binary")
    var plist = BinPlist()
    var keys = List[Int]()
    keys.append(plist.string("coordinator"))
    keys.append(plist.string("ca_sha256"))
    var values = List[Int]()
    values.append(plist.string("https://binary.example"))
    values.append(plist.string(CA))
    var top = plist.dict(keys, values)
    write_bytes_mode(join(dir, "managed.plist"), plist.render(top), 0o600)
    var settings = _sources(dir).load()
    assert_equal(settings.coordinator, "https://binary.example")
    assert_equal(settings.ca_sha256, CA)


# Proves a string of the property list reaches the settings as it is, whatever it holds: a quote, a backslash, a tab and letters outside
# ASCII; and one with a line break is refused by its key. Catches a value changed on its way through the TOML text the settings are
# read from.
def test_a_string_with_characters_toml_escapes_is_read_back_as_it_was() raises:
    var dir = _dir("escapes")
    var keys = (
        plist_entry("update_account_name", plist_string("hkupdate"))
        + plist_entry("admin_name", plist_string("admin"))
        + plist_entry("admin_password", plist_string("secret"))
    )
    var with_tab = keys + plist_entry("update_account_password", plist_string('a"b\\c&#9;d é ☃'))
    write_mode(join(dir, "managed.plist"), farm_plist("https://managed.example", with_tab), 0o600)
    var settings = _sources(dir).load()
    assert_equal(settings.update_account.value().account.password.expose(), 'a"b\\c\td é ☃')
    var with_break = keys + plist_entry("update_account_password", plist_string("one&#10;two"))
    write_mode(join(dir, "managed.plist"), farm_plist("https://managed.example", with_break), 0o600)
    var message = String()
    try:
        _ = _sources(dir).load()
    except e:
        message = String(e)
    assert_true("update_account_password holds a line break" in message)


# Proves a string with a control character, which only the binary form can hold, reaches the settings as it is (escaped in the TOML text it
# passes through), and a list of two strings and a boolean that is true are read. Catches a control character dropped or written
# unescaped, a list read with a separator lost, or a true read as false.
def test_a_control_character_a_list_and_a_true_survive_the_property_list() raises:
    var dir = _dir("control")
    var plist = BinPlist()
    var names = List[Int]()
    var values = List[Int]()
    names.append(plist.string("coordinator"))
    values.append(plist.string("https://binary.example"))
    names.append(plist.string("ca_sha256"))
    values.append(plist.string(CA))
    names.append(plist.string("update_account_name"))
    values.append(plist.string("hkupdate"))
    names.append(plist.string("update_account_password"))
    values.append(plist.string("a\x01b\x7fc"))
    names.append(plist.string("admin_name"))
    values.append(plist.string("admin"))
    names.append(plist.string("admin_password"))
    values.append(plist.string("secret"))
    var refs = List[Int]()
    refs.append(plist.string("refs/heads/main"))
    refs.append(plist.string("refs/tags/*"))
    var signer_names = List[Int]()
    var signer_values = List[Int]()
    signer_names.append(plist.string("refs"))
    signer_values.append(plist.array(refs))
    names.append(plist.string("trusted_signers"))
    values.append(plist.dict(signer_names, signer_values))
    var top = plist.dict(names, values)
    write_bytes_mode(join(dir, "managed.plist"), plist.render(top), 0o600)
    var settings = _sources(dir).load()
    assert_equal(settings.update_account.value().account.password.expose(), "a\x01b\x7fc")
    assert_equal(len(settings.trusted_signers.refs), 2)
    assert_equal(settings.trusted_signers.refs[0], "refs/heads/main")
    assert_equal(settings.trusted_signers.refs[1], "refs/tags/*")
    var xml = plist_entry("trusted_signers", "<dict>\n<key>hosted_runner</key>\n<true/>\n</dict>")
    write_mode(join(dir, "managed.plist"), farm_plist("https://managed.example", xml), 0o600)
    assert_true(_sources(dir).load().trusted_signers.hosted_runner)


# Proves a table of the trusted signers that names some keys keeps the defaults of the others. Catches a table that replaces the defaults
# wholesale.
def test_a_partial_signers_table_keeps_the_other_defaults() raises:
    var settings = Settings.parse("settings.toml", settings_text('[trusted_signers]\norganisation = "acme"\n'))
    assert_equal(settings.trusted_signers.organisation, "acme")
    assert_equal(settings.trusted_signers.workflow, ".github/workflows/release.yml")
    assert_equal(settings.trusted_signers.refs[0], "refs/tags/*")
    assert_true(settings.trusted_signers.hosted_runner)


# Proves the fallback file of a manual install is the source when there are no managed preferences, with every key of every table.
# Catches a key of the file that is ignored.
def test_the_fallback_file_is_read_when_there_are_no_managed_preferences() raises:
    var dir = _dir("fallback")
    var paths = paths_in(
        dir,
        "[bounds]\nwait_secs = 5\nretry_secs = 5\nfetch_timeout_secs = 9\nconnect_timeout_secs = 3\nmax_package_bytes = 99\ntool_timeout_secs = 4\ninstaller_timeout_secs = 8\n\n[trusted_signers]\norganisation = \"acme\"\nworkflow = \"w.yml\"\nrefs = [\"refs/heads/main\"]\nhosted_runner = false\n",
    )
    var settings = paths.sources.load()
    assert_equal(settings.coordinator, "https://coordinator.example")
    assert_equal(settings.release_channel, BASE)
    assert_equal(settings.bounds.max_package_bytes, UInt64(99))
    assert_equal(settings.bounds.fetch_timeout_secs, UInt64(9))
    assert_equal(settings.bounds.connect_timeout_secs, UInt64(3))
    assert_equal(settings.bounds.tool_timeout_secs, UInt64(4))
    assert_equal(settings.bounds.installer_timeout_secs, UInt64(8))
    assert_equal(settings.bounds.wait_secs, UInt64(5))
    assert_equal(settings.bounds.retry_secs, UInt64(5))
    assert_equal(settings.trusted_signers.organisation, "acme")
    assert_equal(settings.trusted_signers.workflow, "w.yml")
    assert_equal(settings.trusted_signers.refs[0], "refs/heads/main")
    assert_false(settings.trusted_signers.hosted_runner)


# Proves the managed preferences win over the fallback file when both are there. Catches the fallback shadowing a profile.
def test_the_managed_preferences_win_over_the_fallback_file() raises:
    var dir = _dir("both")
    var paths = paths_in(dir, "")
    write_mode(paths.sources.managed, farm_plist("https://managed.example", ""), 0o600)
    assert_equal(paths.sources.load().coordinator, "https://managed.example")


# Proves each way a source can be wrong is refused with its own reason: a missing key, an unknown key, a bad Team ID, too many or
# malformed signers, a retry of 0, a config the daemon would refuse, and text that is not UTF-8. Catches a bad source taken whole.
def test_bad_sources_are_refused_with_the_reason() raises:
    var dir = _dir("bad")
    var path = join(dir, "bootstrap.toml")
    var sources = _sources(dir)
    var texts = List[String]()
    var contains = List[String]()
    texts.append('coordinator = "https://c.example"\n')
    contains.append("no ca_sha256")
    texts.append('ca_sha256 = "' + CA + '"\n')
    contains.append("no coordinator")
    texts.append(settings_text("surprise = 1\n"))
    contains.append("not settings")
    texts.append(settings_text('team_id = "u7rtx4xd3x"\n'))
    contains.append("team_id")
    texts.append(settings_text('team_id = "SHORT"\n'))
    contains.append("team_id")
    texts.append(settings_text('macos_pkg_signers = ["1","2","3","4","5"]\n'))
    contains.append("more than 4")
    texts.append(settings_text('macos_pkg_signers = ["12"]\n'))
    contains.append("64 hex digits")
    texts.append(settings_text("[bounds]\nretry_secs = 0\n"))
    contains.append("bounds.retry_secs")
    texts.append('coordinator = "http://plain.example"\nca_sha256 = "' + CA + '"\n')
    contains.append("daemon would refuse")
    texts.append(settings_text("[bounds]\nsurprise = 1\n"))
    contains.append("not settings")
    texts.append(settings_text("[trusted_signers]\nsurprise = 1\n"))
    contains.append("not settings")
    texts.append("coordinator = ")
    contains.append("not settings")
    for i in range(len(texts)):
        write_mode(path, texts[i], 0o600)
        var message = String()
        try:
            _ = sources.load()
        except e:
            message = String(e)
        assert_true(contains[i] in message)
        assert_true(path in message)
    write_mode(path, "", 0o600)
    var bad = List[UInt8]()
    bad.append(0xFF)
    bad.append(0xFE)
    write_bytes_mode(path, bad, 0o600)
    var not_utf8 = String()
    try:
        _ = sources.load()
    except e:
        not_utf8 = String(e)
    assert_true("not UTF-8" in not_utf8)


# Proves the exact words of the refusals of a value: the Team ID, the signers and the retry. Catches a message that stopped naming the
# key and the rule.
def test_the_refusals_of_a_value_say_which_key_and_what_rule() raises:
    var path = "settings.toml"
    assert_equal(
        _text_of('team_id = "u7rtx4xd3x"\n'),
        path + " team_id is not 10 upper-case letters and digits",
    )
    assert_equal(
        _text_of('macos_pkg_signers = ["1","2","3","4","5"]\n'),
        path + " macos_pkg_signers names more than 4 signers",
    )
    assert_equal(
        _text_of('macos_pkg_signers = ["12"]\n'),
        path + " macos_pkg_signers names a value that is not 64 hex digits",
    )
    assert_equal(
        _text_of("[bounds]\nretry_secs = 0\n"),
        path + " bounds.retry_secs is 0; it is at least 1 second",
    )
    assert_equal(String(_refusal(path, "ca_sha256 = 'x'\n")), path + " has no coordinator")
    assert_equal(_refusal(path, "ca_sha256 = 'x'\n").kind, SettingsError.MISSING)
    assert_equal(String(_refusal(path, "coordinator = 'x'\n")), path + " has no ca_sha256")
    assert_equal(_refusal(path, "surprise = 1\n").kind, SettingsError.SYNTAX)
    assert_equal(_refusal(path, "coordinator = 5\n").kind, SettingsError.SYNTAX)
    assert_equal(_refusal(path, settings_text("[bounds]\nwait_secs = -1\n")).kind, SettingsError.SYNTAX)
    assert_equal(_refusal(path, settings_text("[bounds]\nwait_secs = 'x'\n")).kind, SettingsError.SYNTAX)
    assert_equal(_refusal(path, settings_text("[trusted_signers]\nhosted_runner = 1\n")).kind, SettingsError.SYNTAX)
    assert_equal(_refusal(path, settings_text("[trusted_signers]\nrefs = 1\n")).kind, SettingsError.SYNTAX)
    assert_equal(_refusal(path, settings_text("[trusted_signers]\nrefs = [1]\n")).kind, SettingsError.SYNTAX)
    assert_equal(_refusal(path, settings_text("macos_pkg_signers = 'x'\n")).kind, SettingsError.SYNTAX)
    assert_equal(_refusal(path, settings_text("bounds = 3\n")).kind, SettingsError.SYNTAX)
    assert_equal(_refusal(path, settings_text("trusted_signers = 3\n")).kind, SettingsError.SYNTAX)
    assert_equal(_refusal(path, settings_text("[bounds]\nwait_secs = 1\nwait_secs = 2\n")).kind, SettingsError.SYNTAX)


# Proves the daemon config the settings make is exactly what the daemon's loader reads, with the farm values, the channel and the signers,
# and is the text komira's `write_toml` writes: the header line, the keys in byte order, the signers' table after a blank line. Catches a
# key out of order, a changed header, or a config the daemon would refuse.
def test_the_daemon_config_is_the_text_the_daemons_loader_accepts() raises:
    var dir = _dir("daemon")
    var paths = paths_in(dir, "")
    var settings = paths.sources.load()
    var text = settings.daemon_config()
    assert_equal(
        text,
        "# Written by hostkeeper-bootstrap (docs/design/mac-bootstrap.md).\n"
        'ca_sha256 = "' + CA + '"\n'
        'coordinator = "https://coordinator.example"\n'
        'release_channel = "' + BASE + '"\n'
        "\n"
        "[trusted_signers]\n"
        "hosted_runner = true\n"
        'organisation = "komira-ai"\n'
        'refs = ["refs/tags/*"]\n'
        'workflow = ".github/workflows/release.yml"\n',
    )
    assert_true(text.startswith(HEADER))
    var config = DaemonConfig.parse(text)
    assert_equal(config.coordinator.as_str(), "https://coordinator.example")
    assert_equal(config.ca_sha256.as_str(), CA)
    assert_equal(config.trusted_signers.organisation, "komira-ai")


# Proves the signers of the settings reach the daemon config: the organisation, the workflow, the refs and the runner flag, as the
# settings named them. Catches a signer key dropped on its way to the daemon's config.
def test_the_daemon_config_carries_the_settings_signers() raises:
    var settings = Settings.parse(
        "settings.toml",
        settings_text(
            '[trusted_signers]\norganisation = "acme"\nworkflow = "w.yml"\nrefs = ["a", "b"]\nhosted_runner = false\n'
        ),
    )
    assert_equal(
        settings.daemon_config(),
        "# Written by hostkeeper-bootstrap (docs/design/mac-bootstrap.md).\n"
        'ca_sha256 = "' + CA + '"\n'
        'coordinator = "https://coordinator.example"\n'
        'release_channel = "' + BASE + '"\n'
        "\n"
        "[trusted_signers]\n"
        "hosted_runner = false\n"
        'organisation = "acme"\n'
        'refs = ["a", "b"]\n'
        'workflow = "w.yml"\n',
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
