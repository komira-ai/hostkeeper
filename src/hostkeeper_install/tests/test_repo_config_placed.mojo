# =============================================================================
# test_repo_config_placed.mojo -- `load_as` (packages-repositories.md section 3.2): the rules
# of `load` over a directory the host will see at another path, and `read_file`.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/repositories_placed.rs (all six tests, under the
# same names). `load_as` lets `pxe serve` check the operator's directory before it writes the
# files to `/etc/hostkeeper/repositories/` of an installed host.
#
# New in the Mojo port: `read_file` of a directory and of a file of exactly the bound, and the
# text of every `FileFault` that carries data.
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import chmod, geteuid, join, mkdir, symlink, unlink, write_private
from hostkeeper_steps.fakes import scratch

from hostkeeper_install.repository_config import (
    FileFault,
    RepositoriesError,
    Rule,
    load,
    load_as,
    read_file,
)

comptime PLACED = "/etc/hostkeeper/repositories"


def _keyring() -> List[UInt8]:
    """A keyring's bytes as the loader takes them: binary, its first byte an OpenPGP packet header (bit 7 set)."""
    var out = List[UInt8]()
    out.append(0x99)
    out.append(0x01)
    out.append(0x0D)
    out.append(0x04)
    out.append(0x00)
    out.append(0xFF)
    out.append(0x0A)
    return out^


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(text.as_bytes())
    return out^


def _me() -> UInt32:
    return geteuid()


def _put(dir: String, name: String, bytes: List[UInt8], mode: Int) raises -> String:
    var path = join(dir, name)
    write_private(path, Span(bytes))
    chmod(path, mode)
    return path^


def _source(name: String) raises -> String:
    """A source directory (mode 0755) holding the keyring `k.gpg`."""
    var dir = join(scratch(test_tmpdir(), "cfg_placed_" + name), "src")
    mkdir(dir)
    chmod(dir, 0o755)
    _ = _put(dir, "k.gpg", _keyring(), 0o644)
    return dir^


def _stanza(signed_by: String) -> String:
    return (
        "Types: deb\nURIs: https://repo.example.com/debian\nSuites: stable\nComponents: main\nSigned-By: "
        + signed_by
        + "\n"
    )


def _refused_as(dir: String) raises -> RepositoriesError:
    try:
        _ = load_as(dir, PLACED, _me())
    except e:
        return e.copy()
    raise Error("the start was not refused")


def _fault(path: String, owner: UInt32, max: Int) raises -> FileFault:
    try:
        _ = read_file(path, owner, max)
    except e:
        return e.copy()
    raise Error("the file was read: " + path)


# Proves a directory whose stanzas name the placed path loads, with each entry's keyring under
# the placed path and its text as written.
# Catches a keyring path that is the staging directory's.
def test_a_directory_whose_stanzas_name_the_placed_path_loads() raises:
    var dir = _source("ok")
    var text = _stanza(PLACED + "/k.gpg")
    _ = _put(dir, "a.sources", _bytes(text), 0o644)
    var loaded = load_as(dir, PLACED, _me())
    var entry = loaded.get("a").value().copy()
    assert_equal(entry.keyring, PLACED + "/k.gpg")
    assert_equal(entry.text, text)


# Proves `load` is `load_as` of a directory placed where it is.
# Catches two loaders that drift apart.
def test_load_is_load_as_at_the_same_path() raises:
    var dir = _source("same")
    _ = _put(dir, "a.sources", _bytes(_stanza(dir + "/k.gpg")), 0o644)
    assert_true(load(dir, _me()) == load_as(dir, dir, _me()))


# Proves a Signed-By naming the source directory, or another directory, is refused naming the
# file in the source directory. Catches a stanza that is checked against the wrong directory.
def test_a_signed_by_outside_the_placed_directory_is_refused() raises:
    for which in range(2):
        var dir = _source("outside_" + String(which))
        var value = dir + "/k.gpg" if which == 0 else String("/etc/other/k.gpg")
        _ = _put(dir, "a.sources", _bytes(_stanza(value)), 0o644)
        var error = _refused_as(dir)
        assert_true(error == RepositoriesError.stanza(join(dir, "a.sources"), Rule.signed_by(value)))


# Proves a file no Signed-By names is refused as stray, naming the file in the source directory.
# Catches a stray file that is accepted because the placed directory is not looked at.
def test_a_stray_file_is_refused_naming_the_source_file() raises:
    var dir = _source("stray")
    _ = _put(dir, "a.sources", _bytes(_stanza(PLACED + "/k.gpg")), 0o644)
    _ = _put(dir, "extra.txt", _bytes("x"), 0o644)
    assert_true(_refused_as(dir) == RepositoriesError.stray(join(dir, "extra.txt")))


# Proves a keyring the stanza names but the source directory lacks is refused, naming the
# entry's file in the source directory (the placed path does not exist here and is never read).
# Catches a keyring read from the placed path.
def test_a_keyring_missing_from_the_source_directory_is_refused() raises:
    var dir = _source("missing")
    unlink(join(dir, "k.gpg"))
    _ = _put(dir, "a.sources", _bytes(_stanza(PLACED + "/gone.gpg")), 0o644)
    var error = _refused_as(dir)
    assert_true(error.kind == RepositoriesError.KEYRING)
    assert_equal(error.path, join(dir, "a.sources"))
    assert_true(error.fault.kind == FileFault.UNREADABLE, String(error.fault))


# Proves `read_file` returns a file's bytes, and refuses a link, a file over the bound, a file
# another user owns, a group-writable file and a missing one, each with its fault.
# Catches a read that follows a link, or reads past the bound.
def test_read_file_returns_the_bytes_or_the_fault() raises:
    var dir = _source("read_file")
    var path = join(dir, "k.gpg")
    assert_true(read_file(path, _me(), 7) == _keyring())
    assert_true(_fault(path, _me(), 6) == FileFault.over(6))
    var other = _me() + 1
    assert_true(_fault(path, other, 7) == FileFault.wrong_owner(Int(_me()), Int(other)))
    var link = join(dir, "link.gpg")
    symlink(path, link)
    assert_true(_fault(link, _me(), 7) == FileFault.link())
    var loose = _put(dir, "loose.gpg", _bytes("x"), 0o664)
    assert_true(_fault(loose, _me(), 7) == FileFault.writable(0o664))
    assert_true(_fault(join(dir, "none"), _me(), 7).kind == FileFault.UNREADABLE)
    assert_equal(String(FileFault.over(6)), "is over 6 bytes")


# New in the Mojo port. Proves a file of exactly the bound is read whole, a directory is not a
# regular file, an empty file is read as no bytes, and the text of the faults that carry data
# is the Rust `Display`. Catches a bound that is off by one, and a fault text that loses its
# number.
def test_read_file_at_the_bound_a_directory_and_the_texts_of_the_faults() raises:
    var dir = _source("read_bound")
    var seven = _put(dir, "seven", _keyring(), 0o644)
    assert_equal(len(read_file(seven, _me(), 7)), 7)
    assert_true(_fault(seven, _me(), 6) == FileFault.over(6))
    var empty = _put(dir, "empty", List[UInt8](), 0o644)
    assert_equal(len(read_file(empty, _me(), 0)), 0)
    assert_true(_fault(dir, _me(), 7) == FileFault.not_regular())
    assert_equal(String(FileFault.wrong_owner(5, 7)), "is owned by uid 5, not 7")
    assert_equal(String(FileFault.writable(0o664)), "has mode 0664: group or others can write it")
    assert_equal(String(FileFault.writable(0o20)), "has mode 0020: group or others can write it")
    assert_equal(String(FileFault.unreadable("boom")), "cannot be read: boom")
    assert_equal(String(FileFault.too_large()), "is over 16384 bytes")
    assert_equal(String(FileFault.link()), "is a symbolic link")
    assert_equal(String(FileFault.not_regular()), "is not a regular file")
    assert_equal(String(FileFault.not_directory()), "is not a directory")
    assert_equal(String(FileFault.not_utf8()), "is not UTF-8")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
