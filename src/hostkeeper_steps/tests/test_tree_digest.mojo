# =============================================================================
# test_tree_digest.mojo -- the tree digest is a public format: the literal
# digests of fixed trees, and the digest of a tree framed by hand.
# =============================================================================
#
# The literal digest of tests/artifact.rs (`a_tree_with_no_link_keeps_its_digest`),
# the hand-framed digest of tests/tree_links.rs (`a_link_is_read_as_kind_l_with_its_target_text`, ported
# here and not in test_tree_links.mojo), and the two literal digests of
# crates/hostkeeper-install/tests/version/formats.rs
# (`the_tree_digest_has_a_fixed_value` and
# `the_tree_digest_orders_full_names_and_not_the_order_written`), which pin the
# same format from the install side. The expected digests are written in this
# file as literals, or framed here from docs/tree-digest.md with the one-shot
# SHA-256, never by the code under test.
#
# New in the Mojo port (the Rust tests of the format never leave one chunk of a
# file, nor a sticky or setgid bit): a file of many 64 KiB chunks, the four-digit
# octal modes with a sticky and a setgid bit, and the empty tree.
# =============================================================================

from crypto import hex_lower_array_32, sha256
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import chmod, join, mkdir, symlink
from hostkeeper_steps.artifact import EntryKind, read_tree, tree_digest
from hostkeeper_steps.fakes import keeps_mode_bits, scratch

comptime MANIFEST = """schema = 1
name = "tierstore"
version = "1.5.0"
platform = "linux-x86_64"
min_hostkeeper = "0.1.0"
[hook]
command = ["bin/x", "update-hook"]
verify_deadline_secs = 2
[hook.timeout_secs]
prepare = 5
cutover = 1
verify = 1
rollback = 1
cleanup = 1
[[files]]
source = "files/c.conf"
path = "/etc/tierstore/c.conf"
"""
"""The manifest of the trees of the install crate's golden digests, byte for byte."""


def _dir(name: String) raises -> String:
    """A new empty directory of the test, `name` below the test run's scratch directory."""
    var dir = scratch(test_tmpdir(), "digest_" + name)
    chmod(dir, 0o755)
    return dir^


def _mkdir(path: String) raises:
    """Makes the directory `path` at 0755."""
    mkdir(path)
    chmod(path, 0o755)


def _file(path: String, text: String, mode: Int) raises:
    """Writes the file `path` with `text` and exactly `mode`."""
    with open(path, "w") as f:
        f.write(text)
    chmod(path, mode)


def _field(mut out: List[UInt8], text: String):
    """`text` and the NUL that ends a field of a header."""
    out.extend(text.as_bytes())
    out.append(UInt8(0))


def _frame(kind: String, name: String, mode: String, size: String, body: String) -> List[UInt8]:
    """The record of docs/tree-digest.md: the length (u64, little-endian) of the header and the bytes, the header
    `kind NUL name NUL mode NUL size NUL`, then the bytes."""
    var header = List[UInt8]()
    _field(header, kind)
    _field(header, name)
    _field(header, mode)
    _field(header, size)
    var total = UInt64(len(header) + body.byte_length())
    var out = List[UInt8]()
    for i in range(8):
        out.append(UInt8((total >> UInt64(8 * i)) & UInt64(255)))
    out.extend(Span(header))
    out.extend(body.as_bytes())
    return out^


def _then(mut out: List[UInt8], var record: List[UInt8]):
    """Appends `record` to `out`."""
    out.extend(Span(record))


def _hex_of(records: List[UInt8]) -> String:
    """The lower-case hex SHA-256 of the framed records."""
    return hex_lower_array_32(sha256(Span(records)))


# Proves a tree with no link keeps the digest it had before links were allowed in
# `tree/` (formats change additively only): the fixed tree of VERSION (0444),
# bin (0555) and bin/hook (0555) has the committed digest, a literal. Catches
# any change of the record layout, the order of the entries or the mode
# formatting.
def test_a_tree_with_no_link_keeps_its_digest() raises:
    var p = _dir("golden")
    _mkdir(join(p, "bin"))
    _file(join(p, "bin/hook"), "#!hook\n", 0o555)
    _file(join(p, "VERSION"), "2.0.0\n", 0o444)
    chmod(join(p, "bin"), 0o555)
    var digest = tree_digest(p)
    chmod(join(p, "bin"), 0o755)
    assert_equal(digest, "f5bc6d1e5400b1db4138cafc7349424d6ddfc966ee06fe95840acc9dca63f1d6")


# Proves the same tree is the three records of docs/tree-digest.md: the
# digest equals the SHA-256 of the records framed by hand here. Catches a
# length that leaves out the header or the bytes, or a name that is not
# framed.
def test_the_digest_is_the_hash_of_the_framed_records() raises:
    var p = _dir("framed")
    _mkdir(join(p, "bin"))
    _file(join(p, "bin/hook"), "#!hook\n", 0o555)
    _file(join(p, "VERSION"), "2.0.0\n", 0o444)
    chmod(join(p, "bin"), 0o555)
    var records = _frame("f", "VERSION", "0444", "6", "2.0.0\n")
    _then(records, _frame("d", "bin", "0555", "0", ""))
    _then(records, _frame("f", "bin/hook", "0555", "7", "#!hook\n"))
    var digest = tree_digest(p)
    chmod(join(p, "bin"), 0o755)
    assert_equal(digest, _hex_of(records))


# Proves a link inside `tree/` is read as the record `l` with its target text:
# the entries are `tree` and `tree/x`, the link has kind Link, mode 0, size 4
# and the SHA-256 of `../y` as its content, and the digest is that of the two
# records framed by hand (`d`, `tree`, 0755; `l`, `tree/x`, 0000, `../y`).
# Catches a link hashed by what it points to, with its own mode, or without its
# target text.
def test_a_link_is_read_as_kind_l_with_its_target_text() raises:
    var p = _dir("link")
    _mkdir(join(p, "tree"))
    symlink("../y", join(p, "tree/x"))
    var tree = read_tree(p)
    assert_equal(len(tree.entries), 2)
    assert_equal(tree.entries[0].name, "tree")
    assert_equal(tree.entries[1].name, "tree/x")
    assert_true(tree.entries[0].kind == EntryKind.DIR)
    var link = tree.entries[1].copy()
    assert_true(link.kind == EntryKind.LINK)
    assert_equal(link.mode, 0)
    assert_equal(link.size, 4)
    assert_true(Bool(link.content))
    var target = String("../y")
    var own = sha256(target.as_bytes())
    var expected = List[UInt8]()
    expected.extend(Span(own))
    assert_true(link.content.value() == expected)
    var records = _frame("d", "tree", "0755", "0", "")
    _then(records, _frame("l", "tree/x", "0000", "4", "../y"))
    assert_equal(tree.digest, _hex_of(records))


# Proves the install crate's package tree has its committed digest: a manifest, `bin/x`, `units/tierstore.service`
# and `files/c.conf` with their three directories, files at 0555 or 0444 and directories at 0555, hashes to the
# literal of the install crate. Catches a digest that differs between the two languages.
def test_the_tree_digest_has_a_fixed_value() raises:
    var p = _dir("package")
    _file(join(p, "manifest.toml"), MANIFEST, 0o444)
    _mkdir(join(p, "bin"))
    _file(join(p, "bin/x"), "#!x\n", 0o555)
    _mkdir(join(p, "units"))
    _file(join(p, "units/tierstore.service"), "[Service]\n", 0o444)
    _mkdir(join(p, "files"))
    _file(join(p, "files/c.conf"), "c\n", 0o444)
    chmod(join(p, "files"), 0o555)
    chmod(join(p, "units"), 0o555)
    chmod(join(p, "bin"), 0o555)
    var digest = tree_digest(p)
    chmod(join(p, "files"), 0o755)
    chmod(join(p, "units"), 0o755)
    chmod(join(p, "bin"), 0o755)
    assert_equal(digest, "2060e19cfc96ecacbcb0122b8c4126c0319a439840f75bd4b458c8ef4e134a45")


def _prefix_tree(p: String, files_first: Bool) raises:
    """The prefix tree of the install crate, written in the order `files_first` says, at 0555 and 0444."""
    if files_first:
        _mkdir(join(p, "files"))
        _file(join(p, "files/c.conf"), "c\n", 0o444)
        _file(join(p, "manifest.toml"), MANIFEST, 0o444)
        _mkdir(join(p, "bin"))
        _file(join(p, "bin/a-"), "a-\n", 0o444)
        _mkdir(join(p, "bin/a"))
        _file(join(p, "bin/a/x"), "x\n", 0o555)
    else:
        _mkdir(join(p, "bin"))
        _mkdir(join(p, "bin/a"))
        _file(join(p, "bin/a/x"), "x\n", 0o555)
        _file(join(p, "bin/a-"), "a-\n", 0o444)
        _mkdir(join(p, "files"))
        _file(join(p, "files/c.conf"), "c\n", 0o444)
        _file(join(p, "manifest.toml"), MANIFEST, 0o444)
    chmod(join(p, "bin/a"), 0o555)
    chmod(join(p, "bin"), 0o555)
    chmod(join(p, "files"), 0o555)


# Proves the entries are in the byte order of their full names, whatever the
# order they were written in: `bin/a-` sorts before `bin/a/x` (`-` is below
# `/`) though `bin/a` sorts before `bin/a-`, and two writes of the prefix tree
# in other orders give the committed digest. Catches a digest that walks
# directory by directory, or one that depends on the order of the directory
# listing.
def test_the_tree_digest_orders_full_names_and_not_the_order_written() raises:
    for files_first in [False, True]:
        var p = _dir("prefix_" + String(files_first))
        _prefix_tree(p, files_first)
        var tree = read_tree(p)
        chmod(join(p, "bin/a"), 0o755)
        chmod(join(p, "bin"), 0o755)
        chmod(join(p, "files"), 0o755)
        var names = List[String]()
        for i in range(len(tree.entries)):
            names.append(tree.entries[i].name.copy())
        var expected: List[String] = ["bin", "bin/a", "bin/a-", "bin/a/x", "files", "files/c.conf", "manifest.toml"]
        assert_true(names == expected)
        assert_equal(tree.digest, "85dfbc97472ae3de86d597f5ed577d5c8aaccf6a7156f9a34f2112171970dd6f")


# Proves a file of many 64 KiB chunks is hashed whole: 150000 bytes (two full
# chunks and a part) in a tree of one file hash to the framed record. Catches a
# read that stops after one chunk, or that feeds a chunk twice.
def test_a_file_of_many_chunks_is_hashed_whole() raises:
    var p = _dir("chunks")
    var text = String()
    for i in range(150000):
        text += String(chr(97 + i % 26))
    _file(join(p, "big"), text, 0o444)
    var records = _frame("f", "big", "0444", "150000", text)
    assert_equal(tree_digest(p), _hex_of(records))


# Proves the mode is four octal digits with the sticky and setgid bits kept: a
# file at 01755 reads `1755` and one at 02755 reads `2755` in the header. Catches
# a mode masked to 0777 or written with three digits.
def test_a_sticky_and_a_setgid_mode_are_four_octal_digits() raises:
    var p = _dir("modes")
    if not keeps_mode_bits(p, 0o1755) or not keeps_mode_bits(p, 0o2755):
        return
    _file(join(p, "a"), "x", 0o1755)
    _file(join(p, "b"), "y", 0o2755)
    var records = _frame("f", "a", "1755", "1", "x")
    _then(records, _frame("f", "b", "2755", "1", "y"))
    assert_equal(tree_digest(p), _hex_of(records))


# Proves a tree with nothing in it has the digest of no bytes at all (the root
# is not an entry). Catches a root directory hashed as an entry.
def test_an_empty_tree_has_the_digest_of_no_bytes() raises:
    var p = _dir("empty")
    assert_equal(tree_digest(p), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
