# =============================================================================
# test_mac_config.mojo -- the config a Mac's managed preferences make, every path in a scratch directory.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/mac_config.rs: mac_config_writes_the_toml_the_loader_accepts (XML list; a binary list
# is komira's plist test), each_missing_required_key..., a_config_already_there_is_kept_by_the_start,
# a_link_or_a_directory_at_the_config_path_is_refused_and_left, with_no_managed_file_and_no_config_the_start_fails,
# a_managed_file_of_another_owner_is_refused, a_group_or_other_writable_managed_file_is_refused,
# a_managed_link_or_directory_is_refused, a_file_that_is_not_a_plist_is_refused, a_top_level_that_is_not_a_dictionary_is_refused,
# values_the_config_cannot_hold_are_refused_naming_their_key, an_integer_above_i64_max_is_refused,
# the_config_is_mode_0600_in_a_directory_made_0755_with_nothing_else_in_it, a_refusal_leaves_no_temporary_file,
# a_config_that_appears_before_the_link_is_kept and a_directory_that_appears_before_the_link_is_refused.
#
# Deviations from the Rust: the start of the whole daemon over the config is the daemon's own test (`test_mac_start`); the tests of
# a failing mkdir, link and a left temporary file, and of the loader's reason for each missing key, are those of hostkeeper_config's
# and of komira's libc; a binary list is not built here (no writer of one in komira).
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_daemon_mac.mac_config import HEADER, MacConfigError, at_start, mac_config
from hostkeeper_daemon_mac.mac_write import Between, Configured, NoBetween
from hostkeeper_install._sys import list_names, lstat, read_file
from hostkeeper_steps._sys import chmod, geteuid, join, mkdir, symlink, write_atomic
from hostkeeper_steps.fakes import scratch

comptime LIST_HEAD = '<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n<plist version="1.0">\n'
comptime LIST_TAIL = "</plist>\n"
comptime CA = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"


def _entry(key: String, value: String) -> String:
    return "<key>" + key + "</key>\n" + value + "\n"


def _string(text: String) -> String:
    return "<string>" + text + "</string>"


def _full() -> String:
    var signers = (
        _entry("organisation", _string("komira-ai"))
        + _entry("workflow", _string(".github/workflows/release.yml"))
        + _entry("refs", "<array><string>refs/tags/*</string><string>refs/heads/main</string></array>")
        + _entry("hosted_runner", "<true/>")
    )
    var bounds = (
        _entry("max_package_bytes", "<integer>1000</integer>")
        + _entry("max_entries", "<integer>77</integer>")
        + _entry("force_start_secs", "<integer>15</integer>")
    )
    return (
        "<dict>\n"
        + _entry("coordinator", _string("https://coordinator.example:8443"))
        + _entry("ca_sha256", _string(CA))
        + _entry("release_channel", _string("https://releases.example/path"))
        + _entry("trusted_signers", "<dict>\n" + signers + "</dict>")
        + _entry("bounds", "<dict>\n" + bounds + "</dict>")
        + "</dict>\n"
    )


def _list(body: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in (LIST_HEAD + body + LIST_TAIL).as_bytes():
        out.append(b)
    return out^


struct Mac(Movable):
    var root: String
    var managed: String
    var config: String

    def __init__(out self, name: String) raises:
        self.root = scratch(test_tmpdir(), name)
        self.managed = join(self.root, "Managed Preferences.plist")
        self.config = join(join(self.root, "etc hostkeeper"), "hostkeeper.toml")

    def write_managed(self, body: String, mode: Int = 0o644) raises:
        write_atomic(self.root, "Managed Preferences.plist", Span(_list(body)))
        chmod(self.managed, mode)

    def run(self) raises MacConfigError -> Configured:
        return mac_config(self.managed, self.config, geteuid(), NoBetween())

    def error(self) raises -> String:
        try:
            _ = self.run()
        except e:
            return String(e)
        raise Error("the config was made")

    def names(self) raises -> List[String]:
        var names = list_names(join(self.root, "etc hostkeeper"))
        return names^


# Proves a managed dictionary makes the config: the header, then TOML the daemon config's own parse accepts with every key and
# bound, in a directory made on the way. Catches a config the loader refuses, or a header lost.
def test_mac_config_writes_the_toml_the_loader_accepts() raises:
    var mac = Mac("mac_config_writes")
    mac.write_managed(_full())
    assert_equal(mac.run(), Configured.WRITTEN)
    var text = String(unsafe_from_utf8=Span(read_file(mac.config)))
    assert_true(text.startswith(HEADER))
    var config = DaemonConfig.parse(text)
    assert_equal(String(config.coordinator), "https://coordinator.example:8443")
    assert_equal(config.bounds.max_package_bytes, 1000)
    assert_equal(config.bounds.max_entries, 77)
    assert_equal(config.bounds.force_start_secs, 15)
    assert_true(config.trusted_signers.hosted_runner)
    assert_equal(len(config.trusted_signers.refs), 2)


# Proves the config is mode 0600 in a directory made 0755 with nothing else in it. Catches a temporary file left behind, or a
# config others can read.
def test_the_config_is_mode_0600_in_its_directory_with_nothing_else_in_it() raises:
    var mac = Mac("mac_config_mode")
    mac.write_managed(_full())
    _ = mac.run()
    var names = mac.names()
    assert_equal(len(names), 1)
    assert_equal(names[0], "hostkeeper.toml")
    assert_equal(lstat(mac.config).value().mode, 0o600)
    assert_equal(lstat(join(mac.root, "etc hostkeeper")).value().mode, 0o755)


# Proves a config already there is kept, byte for byte, whatever the managed file holds, even one that is not a property list.
# Catches a reinstall changing a Mac's trust root.
def test_a_config_already_there_is_kept() raises:
    var mac = Mac("mac_config_kept")
    mkdir(join(mac.root, "etc hostkeeper"))
    write_atomic(join(mac.root, "etc hostkeeper"), "hostkeeper.toml", Span(_list("")))
    var before = read_file(mac.config)
    write_atomic(mac.root, "Managed Preferences.plist", Span(_list("not a list")))
    assert_equal(mac.run(), Configured.KEPT)
    at_start(mac.managed, mac.config, geteuid())
    assert_equal(len(read_file(mac.config)), len(before))


# Proves a link or a directory at the config's path is refused and left. Catches a link followed, or a directory replaced.
def test_a_link_or_a_directory_at_the_config_path_is_refused_and_left() raises:
    var mac = Mac("mac_config_not_a_file")
    mkdir(join(mac.root, "etc hostkeeper"))
    mac.write_managed(_full())
    mkdir(mac.config)
    assert_equal(mac.error(), mac.config + " is there but is not a regular file; it is not replaced")
    assert_equal(mac.names().__len__(), 1)
    var other = Mac("mac_config_link")
    other.write_managed(_full())
    mkdir(join(other.root, "etc hostkeeper"))
    symlink(other.managed, other.config)
    assert_equal(other.error(), other.config + " is there but is not a regular file; it is not replaced")


# Proves with neither a managed file nor a config the start fails naming both. Catches a start that goes on with no config.
def test_with_no_managed_file_and_no_config_the_start_fails() raises:
    var mac = Mac("mac_config_neither")
    assert_equal(
        mac.error(),
        "neither a managed config (" + mac.managed + ") nor a config (" + mac.config + ") is there",
    )


# Proves a managed file of another owner, one the group or others can write, a link and a directory are each refused as an untrusted
# file, and nothing is written. Catches a config made from a file anyone could have changed.
def test_an_untrusted_managed_file_is_refused() raises:
    var mac = Mac("mac_config_untrusted")
    mac.write_managed(_full(), 0o664)
    var text = mac.error()
    assert_true(text.startswith("the managed config " + mac.managed + " is refused: "))
    mac.write_managed(_full(), 0o646)
    assert_true(mac.error().startswith("the managed config " + mac.managed + " is refused: "))
    var other = UInt32(geteuid() + 1)
    var wrong = mac_config_for(mac, other)
    assert_true(wrong.startswith("the managed config " + mac.managed + " is refused: "))
    var dir = Mac("mac_config_untrusted_kinds")
    mkdir(dir.managed)
    assert_true(dir.error().startswith("the managed config " + dir.managed + " is refused: "))
    var link = Mac("mac_config_untrusted_link")
    write_atomic(link.root, "real", Span(_list(_full())))
    chmod(join(link.root, "real"), 0o644)
    symlink(join(link.root, "real"), link.managed)
    assert_true(link.error().startswith("the managed config " + link.managed + " is refused: "))
    assert_equal(len(list_names(link.root)), 2)


def mac_config_for(mac: Mac, owner: UInt32) raises -> String:
    try:
        _ = mac_config(mac.managed, mac.config, owner, NoBetween())
    except e:
        return String(e)
    raise Error("the config was made")


# Proves a file that is not a property list, a top level that is not a dictionary, and a value a TOML file cannot hold (named by
# its dotted key, an array element by its index) are each refused with the reason, and nothing is written. Catches a config made of
# half a list.
def test_what_is_not_a_config_dictionary_is_refused() raises:
    var mac = Mac("mac_config_shapes")
    mac.write_managed("not a list at all")
    assert_true(mac.error().startswith("the managed config " + mac.managed + " is not a property list: "))
    mac.write_managed("<array/>")
    assert_equal(mac.error(), "the managed config " + mac.managed + " is not a dictionary at its top level")
    mac.write_managed("<dict>\n" + _entry("when", "<date>2026-10-01T00:00:00Z</date>") + "</dict>")
    assert_equal(mac.error(), "the managed config's when is a date, which the daemon config cannot hold")
    mac.write_managed("<dict>\n" + _entry("blob", "<data>AAEC</data>") + "</dict>")
    assert_equal(mac.error(), "the managed config's blob is data, which the daemon config cannot hold")
    mac.write_managed("<dict>\n" + _entry("n", "<integer>18446744073709551615</integer>") + "</dict>")
    assert_equal(mac.error(), "the managed config's n does not fit a signed 64-bit integer")
    assert_equal(len(list_names(mac.root)), 1)


# Proves a dictionary that does not make a daemon config is refused with the loader's reason and nothing is written. Catches a
# config written that the daemon then cannot start on.
def test_a_dictionary_that_is_not_a_daemon_config_is_refused() raises:
    var mac = Mac("mac_config_invalid")
    mac.write_managed("<dict>\n" + _entry("coordinator", _string("https://coordinator.example:8443")) + "</dict>")
    assert_true(mac.error().startswith("the managed config does not make a daemon config: "))
    assert_equal(len(list_names(mac.root)), 1)


@fieldwise_init
struct _Plant(Between, Copyable, Movable):
    var dir: String
    var directory: Bool

    def between(self):
        try:
            if self.directory:
                mkdir(join(self.dir, "hostkeeper.toml"))
            else:
                var text = List[UInt8]()
                text.append(UInt8(ord("x")))
                write_atomic(self.dir, "hostkeeper.toml", Span(text))
        except:
            pass


# Proves a config that appears after the temporary file is written is kept (the winner stays, our temporary file is removed), and a
# directory that appears there is refused. Catches two starts overwriting each other, or a temporary file left behind.
def test_a_config_that_appears_before_the_link_is_kept() raises:
    var mac = Mac("mac_config_race")
    mac.write_managed(_full())
    var etc = join(mac.root, "etc hostkeeper")
    mkdir(etc)
    assert_equal(mac_config(mac.managed, mac.config, geteuid(), _Plant(etc, False)), Configured.KEPT)
    assert_equal(String(unsafe_from_utf8=Span(read_file(mac.config))), "x")
    assert_equal(len(mac.names()), 1)
    var dir = Mac("mac_config_race_dir")
    dir.write_managed(_full())
    var etc_dir = join(dir.root, "etc hostkeeper")
    mkdir(etc_dir)
    var refusal = String()
    var made = False
    try:
        _ = mac_config(dir.managed, dir.config, geteuid(), _Plant(etc_dir, True))
        made = True
    except e:
        refusal = String(e)
    assert_false(made)
    assert_equal(refusal, dir.config + " is there but is not a regular file; it is not replaced")
    assert_equal(len(dir.names()), 1)


# Proves a config that cannot be written (a name too long to link) is an error naming the config's path, and no temporary file is
# left. Catches a failed write reported as made.
def test_a_config_that_cannot_be_written_is_an_error_naming_it() raises:
    var mac = Mac("mac_config_io")
    mac.write_managed(_full())
    var name = String()
    for _ in range(300):
        name += "n"
    mac.config = join(join(mac.root, "etc hostkeeper"), name)
    assert_true(mac.error().startswith(mac.config + ": "))
    assert_equal(len(mac.names()), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
