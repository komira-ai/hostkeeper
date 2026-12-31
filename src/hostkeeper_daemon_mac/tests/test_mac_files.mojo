# =============================================================================
# test_mac_files.mojo -- the stores file and the signers file made from managed preferences, in a scratch directory.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/mac_files.rs: a_start_writes_the_stores_file_from_its_domain_when_there_is_none,
# a_start_writes_the_signers_file_from_its_domain_when_there_is_none, a_file_that_holds_the_rendered_bytes_is_not_written_again,
# a_file_that_differs_from_the_managed_preferences_is_replaced, without_a_domain_the_operators_files_are_kept_and_none_is_made,
# a_managed_file_the_loader_refuses_stops_the_start_and_changes_nothing, an_untrusted_managed_file_is_refused,
# a_link_or_a_directory_at_the_target_is_refused_and_left, a_file_with_the_rendered_bytes_and_another_mode_is_written_again and
# a_domain_that_renders_over_the_loaders_cap_is_refused_and_changes_nothing.
#
# Deviations from the Rust: the test of a domain that renders over its file's cap is not ported (a signers list over the cap has more than
# the four signers its parser allows, so the parser refuses it first, and a stores list over 64 KiB is refused by the same cap in its parser); the whole start is the daemon's own test; the stores file here has no credential file (the loader's
# check of one is hostkeeper_package's test); the Rust's tests of a failing write and of a temporary file left by a killed start are
# not ported (no hook that fails a write).
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon_mac.mac_files import macos_pkg, stores
from hostkeeper_daemon_mac.mac_write import Rendered
from hostkeeper_install._sys import list_names, lstat, read_file
from hostkeeper_steps._sys import chmod, geteuid, join, mkdir, symlink, write_atomic
from hostkeeper_steps.fakes import scratch

comptime LIST_HEAD = '<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n<plist version="1.0">\n'
comptime LEAF = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
comptime STORES_HEADER = "# Written by hostkeeper from the managed preferences of dev.hostkeeper.stores.\n"
comptime SIGNERS_HEADER = "# Written by hostkeeper from the managed preferences of dev.hostkeeper.macos-pkg.\n"


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _signers_list(leaf: String) -> String:
    return LIST_HEAD + "<dict><key>signers</key><array><string>" + leaf + "</string></array></dict></plist>\n"


def _stores_list(name: String) -> String:
    return (
        LIST_HEAD
        + "<dict><key>store</key><array><dict><key>name</key><string>"
        + name
        + "</string><key>kind</key><string>https</string><key>base</key><string>https://store.example/</string></dict></array></dict></plist>\n"
    )


struct Etc(Movable):
    var root: String
    var managed: String
    var target: String

    def __init__(out self, name: String) raises:
        self.root = scratch(test_tmpdir(), name)
        self.managed = join(self.root, "managed.plist")
        self.target = join(join(self.root, "etc"), "file.toml")

    def put(self, text: String, mode: Int = 0o644) raises:
        write_atomic(self.root, "managed.plist", Span(_bytes(text)))
        chmod(self.managed, mode)

    def names(self) raises -> List[String]:
        return list_names(join(self.root, "etc"))

    def text(self) raises -> String:
        return String(unsafe_from_utf8=Span(read_file(self.target)))


def _signers_error(etc: Etc) raises -> String:
    """What making the signers file is refused with; fails when it is made."""
    var failure = String()
    var made = False
    try:
        _ = macos_pkg(etc.managed, etc.target, geteuid())
        made = True
    except e:
        failure = String(e)
    if made:
        raise Error("the file was made")
    return failure^


def _stores_error(etc: Etc) raises -> String:
    """What making the stores file is refused with; fails when it is made."""
    var failure = String()
    var made = False
    try:
        _ = stores(etc.managed, etc.target, geteuid())
        made = True
    except e:
        failure = String(e)
    if made:
        raise Error("the file was made")
    return failure^


def _absent(path: String) -> Bool:
    """Whether nothing can be listed at `path`."""
    try:
        _ = list_names(path)
        return False
    except:
        return True


# Proves the stores file is made from its domain, the header first, mode 0644 in a directory of 0755 with nothing else in it, and
# its TOML is an array of tables the stores loader accepts. Catches a stores file the loader refuses, or a temporary left behind.
def test_the_stores_file_is_written_from_its_domain() raises:
    var etc = Etc("mac_files_stores")
    etc.put(_stores_list("lan"))
    assert_equal(stores(etc.managed, etc.target, geteuid()), Rendered.WRITTEN)
    var text = etc.text()
    assert_true(text.startswith(STORES_HEADER))
    assert_true(text.find('"name" = "lan"').or_else(-1) >= 0)
    assert_equal(lstat(etc.target).value().mode, 0o644)
    assert_equal(lstat(join(etc.root, "etc")).value().mode, 0o755)
    assert_equal(len(etc.names()), 1)


# Proves the signers file is made from its domain and holds the leaf, and a leaf that is not 64 hex digits stops it with the
# signers loader's refusal and nothing written. Catches a signers file the installer then refuses.
def test_the_signers_file_is_written_from_its_domain_and_a_bad_leaf_changes_nothing() raises:
    var etc = Etc("mac_files_signers")
    etc.put(_signers_list(LEAF))
    assert_equal(macos_pkg(etc.managed, etc.target, geteuid()), Rendered.WRITTEN)
    assert_true(etc.text().startswith(SIGNERS_HEADER))
    assert_true(etc.text().find(LEAF).or_else(-1) >= 0)
    var bad = Etc("mac_files_signers_bad")
    bad.put(_signers_list("not a leaf"))
    assert_true(_signers_error(bad).startswith("the managed preferences " + bad.managed + " of dev.hostkeeper.macos-pkg do not make a signers file: "))
    assert_true(_absent(join(bad.root, "etc")))


# Proves a file that holds the rendered bytes with its mode is untouched (same inode content, `Unchanged`), one that differs is
# replaced, and one with the bytes and another mode is written again. Catches a rewrite at every start, or a stale file kept.
def test_an_up_to_date_file_is_left_and_another_is_replaced() raises:
    var etc = Etc("mac_files_replace")
    etc.put(_signers_list(LEAF))
    _ = macos_pkg(etc.managed, etc.target, geteuid())
    assert_equal(macos_pkg(etc.managed, etc.target, geteuid()), Rendered.UNCHANGED)
    write_atomic(join(etc.root, "etc"), "file.toml", Span(_bytes("operator text")))
    chmod(etc.target, 0o644)
    assert_equal(macos_pkg(etc.managed, etc.target, geteuid()), Rendered.WRITTEN)
    assert_true(etc.text().startswith(SIGNERS_HEADER))
    chmod(etc.target, 0o600)
    assert_equal(macos_pkg(etc.managed, etc.target, geteuid()), Rendered.WRITTEN)
    assert_equal(lstat(etc.target).value().mode, 0o644)
    assert_equal(len(etc.names()), 1)


# Proves without a managed file the operator's file is kept and none is made. Catches a start that blanks an operator's file.
def test_without_a_domain_the_operators_files_are_kept_and_none_is_made() raises:
    var etc = Etc("mac_files_absent")
    assert_equal(stores(etc.managed, etc.target, geteuid()), Rendered.ABSENT)
    assert_true(_absent(join(etc.root, "etc")))
    mkdir(join(etc.root, "etc"))
    write_atomic(join(etc.root, "etc"), "file.toml", Span(_bytes("operator text")))
    assert_equal(macos_pkg(etc.managed, etc.target, geteuid()), Rendered.ABSENT)
    assert_equal(etc.text(), "operator text")


# Proves a managed file of another group or others' write, and one that is no property list, are refused naming the domain and the
# path, and a link or a directory at the target is refused and left. Catches a file anyone could change used, or a link replaced.
def test_an_untrusted_or_unrenderable_file_and_a_target_that_is_not_a_file_are_refused() raises:
    var etc = Etc("mac_files_refused")
    etc.put(_signers_list(LEAF), 0o666)
    assert_true(_signers_error(etc).startswith("the managed preferences " + etc.managed + " of dev.hostkeeper.macos-pkg are refused: "))
    etc.put("not a list")
    assert_true(_stores_error(etc).startswith("the managed preferences " + etc.managed + " of dev.hostkeeper.stores are refused: not a property list: "))
    etc.put(_signers_list(LEAF))
    mkdir(join(etc.root, "etc"))
    mkdir(etc.target)
    assert_equal(_signers_error(etc), etc.target + " is there but is not a regular file; it is not replaced")
    var other = Etc("mac_files_link")
    other.put(_signers_list(LEAF))
    mkdir(join(other.root, "etc"))
    symlink(other.managed, other.target)
    assert_equal(_signers_error(other), other.target + " is there but is not a regular file; it is not replaced")


# Proves a stores list the stores loader refuses stops the start with the loader's refusal and nothing is written, a managed path
# under a file is refused as unreadable, a target under a file is an I/O error naming it, and a list that renders over the stores
# file's cap is refused with its size and the cap. Catches a stores file written that the next start refuses.
def test_a_stores_file_that_is_not_sound_or_not_writable_or_too_large_is_refused() raises:
    var bad = Etc("mac_files_stores_bad")
    bad.put(
        LIST_HEAD
        + "<dict><key>store</key><array><dict><key>name</key><string>lan</string><key>kind</key><string>nope</string></dict></array></dict></plist>\n"
    )
    assert_true(_stores_error(bad).startswith("the managed preferences " + bad.managed + " of dev.hostkeeper.stores do not make a stores file: "))
    assert_true(_absent(join(bad.root, "etc")))
    var under = Etc("mac_files_under")
    write_atomic(under.root, "plain", Span(_bytes("x")))
    under.managed = join(join(under.root, "plain"), "managed.plist")
    assert_true(_stores_error(under).startswith("the managed preferences " + under.managed + " of dev.hostkeeper.stores are refused: "))
    var io = Etc("mac_files_io")
    io.put(_stores_list("lan"))
    write_atomic(io.root, "plain", Span(_bytes("x")))
    io.target = join(join(io.root, "plain"), "file.toml")
    assert_true(_stores_error(io).startswith(io.target + ": "))
    var many = Etc("mac_files_many")
    var entries = String()
    for n in range(800):
        entries += "<dict><key>name</key><string>store-" + String(n) + "</string><key>kind</key><string>https</string><key>base</key><string>https://store.example/a/path/long/enough/</string></dict>"
    many.put(LIST_HEAD + "<dict><key>store</key><array>" + entries + "</array></dict></plist>\n")
    var text = _stores_error(many)
    assert_true(text.startswith("the managed preferences " + many.managed + " of dev.hostkeeper.stores render to "))
    assert_true(text.endswith(" bytes, over the 65536 its file may hold"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
