# =============================================================================
# test_version_formats.mojo -- the public formats a publish writes: the tree digest and the seal
# (AGENTS.md B8: they change additively only).
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/version/formats.rs, but the two tests of the
# production port (`the_host_port_takes_plain_paths_and_follows_no_link` and
# `what_the_host_port_creates_is_given_to_its_owner`, in test_version_host_fs.mojo) and the error
# test (`every_error_has_one_reason_and_says_what_happened`, in test_version_error.mojo). The four
# tests here keep their Rust names. The golden digests are the Rust literals, which
# test_tree_digest.mojo of hostkeeper_steps pins from the other side (the format, framed by hand).
# The trees are written by `_Tree`, a `FillTree` that makes the entries in the order it holds them,
# files 0555 or 0444 by their execute bit, and the directories 0555 last, deepest first.
#
# New in the Mojo port: the seal a publish writes is exactly the published form of the seal, byte
# for byte, and reads back as the golden digest.
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.daemon import Sha256Hex
from hostkeeper_config.names import ServiceName, Version
from hostkeeper_steps._sys import chmod, join, mkdir, read_text, write_atomic
from hostkeeper_steps.artifact import tree_digest
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.seal import SEAL_SCHEMA, Seal, SealError, read_seal

from hostkeeper_install.fakes import MANIFEST, SERVICE, VERSION, VersionRig, sha256_hex
from hostkeeper_install.version_error import UnpackError
from hostkeeper_install.version_fill import (
    CallerError,
    FillError,
    FillOrder,
    FillTree,
    Filled,
    SameCheck,
    stage_filled,
)

comptime GOLDEN_TREE_DIGEST = "2060e19cfc96ecacbcb0122b8c4126c0319a439840f75bd4b458c8ef4e134a45"
"""The tree digest of the tree of `package_entries`: the manifest, `bin/x`, `units/tierstore.service`, `files/c.conf` and their three directories."""

comptime GOLDEN_PREFIX_TREE_DIGEST = "85dfbc97472ae3de86d597f5ed577d5c8aaccf6a7156f9a34f2112171970dd6f"
"""The tree digest of a tree in which full-name order and directory-by-directory order differ: `bin/a-` sorts before `bin/a/x`, though `bin/a` sorts before `bin/a-`."""


struct _Tree(FillTree, Copyable, Movable):
    """A tree to write into a stage, entry by entry in the order given: a directory, or a file with its mode and text."""

    var names: List[String]
    var is_dir: List[Bool]
    var modes: List[Int]
    var texts: List[String]

    def __init__(out self):
        self.names = List[String]()
        self.is_dir = List[Bool]()
        self.modes = List[Int]()
        self.texts = List[String]()

    def dir(mut self, name: String):
        self.names.append(name)
        self.is_dir.append(True)
        self.modes.append(0o755)
        self.texts.append(String())

    def file(mut self, name: String, mode: Int, text: String):
        self.names.append(name)
        self.is_dir.append(False)
        self.modes.append(mode)
        self.texts.append(text)

    def _write(self, stage: String) raises:
        var dirs = List[String]()
        for i in range(len(self.names)):
            var path = join(stage, self.names[i])
            if self.is_dir[i]:
                mkdir(path)
                dirs.append(self.names[i])
            else:
                with open(path, "w") as f:
                    f.write(self.texts[i])
                chmod(path, 0o555 if (self.modes[i] & 0o111) != 0 else 0o444)
        # The deepest first: a directory is made read-only after what is in it.
        var left = dirs.copy()
        while len(left) > 0:
            var at = 0
            for j in range(len(left)):
                if left[j].byte_length() > left[at].byte_length():
                    at = j
            chmod(join(stage, left[at]), 0o555)
            _ = left.pop(at)

    def fill(self, stage: String) raises CallerError:
        try:
            self._write(stage)
        except e:
            raise CallerError(String(e))


struct _Refuse(FillTree, Copyable, Movable):
    """A fill that must not be called."""

    def __init__(out self):
        pass

    def fill(self, stage: String) raises CallerError:
        raise CallerError("filled a version that is there")


struct _Pass(SameCheck, Copyable, Movable):
    def __init__(out self):
        pass

    def check(self, dir: String) raises CallerError:
        pass


def _digest() -> Sha256Hex:
    return Sha256Hex.parse(sha256_hex("the package")).value().copy()


def _package_tree() -> _Tree:
    """The package of the golden digest, each directory before what is in it."""
    var tree = _Tree()
    tree.file("manifest.toml", 0o644, MANIFEST)
    tree.dir("bin")
    tree.file("bin/x", 0o755, "#!x\n")
    tree.dir("units")
    tree.file("units/tierstore.service", 0o644, "[Service]\n")
    tree.dir("files")
    tree.file("files/c.conf", 0o640, "c\n")
    return tree^


def _publish_tree(rig: VersionRig, tree: _Tree) raises -> Filled:
    """Publishes `tree` as the version of the tests on the healthy port."""
    var order = FillOrder(ServiceName.parse(SERVICE), Version.parse(VERSION), _digest())
    return stage_filled(order, rig.host(), _Pass(), tree)


def _seal_of(rig: VersionRig) raises -> Seal:
    var bytes = read_seal(Layout.package(rig.service()).seal_path(VERSION))
    return Seal.parse(Span(bytes))


def _taken_as_it_is(rig: VersionRig) raises -> UnpackError:
    """The core's error of the fill-free path of `stage_filled` on a version that is there; raises when the version is
    taken as it is (the caller then asks `_taken` instead)."""
    var order = FillOrder(ServiceName.parse(SERVICE), Version.parse(VERSION), _digest())
    var host = rig.host()
    try:
        _ = stage_filled(order, host, _Pass(), _Refuse())
    except e:
        if e.kind == FillError.UNPACK:
            return e.unpack.copy()
        raise Error("the fill was called: " + String(e))
    raise Error("taken as it is")


def _taken(rig: VersionRig) raises -> Filled:
    var order = FillOrder(ServiceName.parse(SERVICE), Version.parse(VERSION), _digest())
    return stage_filled(order, rig.host(), _Pass(), _Refuse())


def _replace_seal(rig: VersionRig, bytes: Span[UInt8, _]) raises:
    """Puts `bytes` in the place of the seal of the version, which the publish wrote 0400."""
    write_atomic(rig.service(), VERSION + ".seal", bytes)


# Proves a fixed tree has a committed digest, both in the seal the publish wrote and as walked
# again. Catches any change of the tree digest's format (the record framing, the kind letters, the
# mode's spelling, the order of entries, what is hashed).
def test_the_tree_digest_has_a_fixed_value() raises:
    var rig = VersionRig.new(test_tmpdir(), "fmt_golden")
    _ = _publish_tree(rig, _package_tree())
    assert_equal(_seal_of(rig).tree_digest(), GOLDEN_TREE_DIGEST)
    assert_equal(tree_digest(join(rig.service(), VERSION)), GOLDEN_TREE_DIGEST)


# Proves the formats are additive only: the tree digest of the fixed tree is the committed one, a
# seal with a field this release does not know is read as the same seal, and a version sealed so is
# taken as it is by a second publish. Catches a format change that an older or newer release could not read.
def test_the_seal_and_tree_digest_formats_are_additive_only() raises:
    var rig = VersionRig.new(test_tmpdir(), "fmt_additive")
    if rig.place_is_open():
        return
    _ = _publish_tree(rig, _package_tree())
    var seal = _seal_of(rig)
    assert_equal(seal.tree_digest(), GOLDEN_TREE_DIGEST)
    var newer = String(
        '{"schema":1,"tree_digest":"'
        + seal.tree_digest()
        + '","package_digest":"'
        + seal.package_digest()
        + '","signed":{"by":"ci"}}'
    )
    assert_true(Seal.parse(newer.as_bytes()) == seal)
    _replace_seal(rig, newer.as_bytes())
    assert_false(_taken(rig).fresh)


# Proves the seal reader is additive and halts on no seal it cannot read: an extra field reads, schema 2 is its own error
# (`SealSchema`, reason `daemon_too_old`), and a truncated seal and one that is not UTF-8 are unreadable, which a publish
# reports as a deferral to try again (`io_error`, "cannot be read"), never as a bad package. Catches a seal reader that is not
# additive.
def test_the_seal_is_read_additively() raises:
    var rig = VersionRig.new(test_tmpdir(), "fmt_additive_read")
    if rig.place_is_open():
        return
    _ = _publish_tree(rig, _package_tree())
    var seal = _seal_of(rig)
    assert_equal(SEAL_SCHEMA, UInt64(1))
    var json = seal.to_json()
    var extra = json.replace("}", ',"note":"x"}')
    assert_true(Seal.parse(extra.as_bytes()) == seal)
    var two = json.replace('"schema":1', '"schema":2')
    var schema = False
    try:
        _ = Seal.parse(two.as_bytes())
    except e:
        schema = e == SealError.schema(2)
    assert_true(schema)
    _replace_seal(rig, two.as_bytes())
    var err = _taken_as_it_is(rig)
    assert_true(err.kind == UnpackError.SEAL_SCHEMA)
    assert_equal(err.found, UInt64(2))
    assert_equal(err.reason(), "daemon_too_old")

    var truncated = List[UInt8]()
    var bytes = json.as_bytes()
    for i in range(len(bytes) - 2):
        truncated.append(bytes[i])
    var not_utf8 = List[UInt8]()
    not_utf8.append(UInt8(0xC3))
    not_utf8.append(UInt8(0x28))
    not_utf8.append(UInt8(0xFF))
    for bad in [truncated.copy(), not_utf8.copy()]:
        var unreadable = False
        try:
            _ = Seal.parse(Span(bad))
        except e:
            unreadable = e.kind == SealError.UNREADABLE
        assert_true(unreadable)
        _replace_seal(rig, Span(bad))
        var refused = _taken_as_it_is(rig)
        assert_true(refused.kind == UnpackError.SEAL_UNREADABLE)
        assert_equal(refused.reason(), "io_error")
        assert_true("cannot be read" in String(refused), String(refused))


# New in the Mojo port. Proves the seal a publish writes is the published form byte for byte: no space, no line feed, the
# schema, the tree digest, then the package digest, and nothing else. Catches a seal written in another layout.
def test_the_seal_a_publish_writes_is_the_published_form() raises:
    var rig = VersionRig.new(test_tmpdir(), "fmt_seal_form")
    _ = _publish_tree(rig, _package_tree())
    assert_equal(
        read_text(join(rig.service(), VERSION + ".seal")),
        '{"schema":1,"tree_digest":"' + GOLDEN_TREE_DIGEST + '","package_digest":"' + _digest().as_str() + '"}',
    )


def _prefix_entry(tree: _Tree, at: Int) -> _Tree:
    """`tree` with the entry number `at` of the prefix tree added."""
    var out = tree.copy()
    if at == 0:
        out.dir("bin")
    elif at == 1:
        out.dir("bin/a")
    elif at == 2:
        out.file("bin/a/x", 0o755, "x\n")
    elif at == 3:
        out.file("bin/a-", 0o644, "a-\n")
    elif at == 4:
        out.dir("files")
    elif at == 5:
        out.file("files/c.conf", 0o644, "c\n")
    else:
        out.file("manifest.toml", 0o644, MANIFEST)
    return out^


def _dir_length(at: Int) -> Int:
    """The length of the name of the directory the entry number `at` of the prefix tree is, or 0 for a file."""
    if at == 0:
        return 3
    if at == 1 or at == 4:
        return 5
    return 0


def _prefix_tree(order: List[Int]) -> _Tree:
    """The prefix tree with its entries in `order`, a directory made before what is in it whatever the order: the
    directories first, by the length of their names, then the files in the order given."""
    var tree = _Tree()
    for length in [3, 5]:
        for at in order:
            if _dir_length(at) == length:
                tree = _prefix_entry(tree, at)
    for at in order:
        if _dir_length(at) == 0:
            tree = _prefix_entry(tree, at)
    return tree^


# Proves the tree digest walks full names in byte order and not directory by directory, and does not depend on the order the tree
# was written in: the prefix tree (`bin/a-` before `bin/a/x`) has its committed digest, and the same tree written in
# three other orders has the same one. Catches the tree digest walking directory by directory.
def test_the_tree_digest_orders_full_names_and_not_the_order_written() raises:
    var orders = List[List[Int]]()
    orders.append(_order(0, 1, 2, 3, 4, 5, 6))
    orders.append(_order(6, 4, 5, 0, 3, 1, 2))
    orders.append(_order(0, 3, 1, 2, 6, 4, 5))
    orders.append(_order(4, 0, 1, 5, 2, 6, 3))
    for i in range(len(orders)):
        var rig = VersionRig.new(test_tmpdir(), "fmt_prefix")
        var filled = _publish_tree(rig, _prefix_tree(orders[i]))
        assert_equal(tree_digest(filled.dir), GOLDEN_PREFIX_TREE_DIGEST, "order " + String(i))


def _order(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int, g: Int) -> List[Int]:
    var out = List[Int]()
    out.append(a)
    out.append(b)
    out.append(c)
    out.append(d)
    out.append(e)
    out.append(f)
    out.append(g)
    return out^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
