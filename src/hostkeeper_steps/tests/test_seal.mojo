# =============================================================================
# test_seal.mojo -- the seal of a package version: its published form, its
# additive reading, the refusal of what is not a plain small file, and the
# staged tree it names.
# =============================================================================
#
# The seal parts of crates/hostkeeper-steps/tests/package_layout.rs:
# `a_seal_reads_additively_and_writes_its_published_form`,
# `a_seal_that_is_a_link_a_fifo_or_too_large_is_refused` (the Rust test of this
# name asserts it through `Layout::check_tree`, which is the layout's; here
# `read_seal` is asserted directly) and
# `staged_check_refuses_a_symlink_a_setuid_file_and_a_changed_tree` (over a version
# directory made by hand, as the `Layout` is not here yet). The other tests of that
# file are the layout's.
#
# New in the Mojo port: every refusal of `Seal.parse` with its text word for word
# (the Rust test asserts the kind and the prefix; the one place the text of the
# parser's own message can differ is a text that is not JSON, pinned only by its
# prefix), the last of two members of one name, a seal of exactly the largest
# size, a seal that is not there, and the helpers of `_sys` that `read_seal` and
# the tree digest stand on (`open_nofollow`, `read_some`, `fstat_fd`, `mkfifo`,
# `IoError.is_link_loop`).
# =============================================================================

from libc.path_calls import FileKind
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import (
    IoError,
    chmod,
    fstat_fd,
    geteuid,
    join,
    lstat,
    mkdir,
    mkfifo,
    open_nofollow,
    read_some,
    real_path,
    symlink,
    unlink,
)
from hostkeeper_steps.artifact import ArtifactError, Staged, tree_digest
from hostkeeper_steps.fakes import keeps_mode_bits, scratch
from hostkeeper_steps.seal import MAX_SEAL_BYTES, SEAL_SCHEMA, Seal, SealError, read_seal

comptime PACKAGE = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
comptime TREE = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
comptime UPPER = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
comptime UNREADABLE = "the seal cannot be read: "


def _dir(name: String) raises -> String:
    """A new empty directory of the test, at its real path and at 0755."""
    var dir = real_path(scratch(test_tmpdir(), "seal_" + name))
    chmod(dir, 0o755)
    return dir^


def _bytes(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    out.extend(text.as_bytes())
    return out^


def _write(path: String, text: String) raises:
    """Writes the file `path` with `text` at 0644."""
    with open(path, "w") as f:
        f.write(text)
    chmod(path, 0o644)


def _json(tree: String, package: String) -> String:
    """A seal of schema 1, as the publisher writes it."""
    return '{"schema":1,"tree_digest":"' + tree + '","package_digest":"' + package + '"}'


def _run(c: String, n: Int) -> String:
    """`c` repeated `n` times."""
    var out = String()
    for _ in range(n):
        out += c
    return out^


def _padded(text: String, size: Int) -> String:
    """`text` followed by spaces, `size` bytes in all."""
    var out = text.copy()
    for _ in range(size - text.byte_length()):
        out += " "
    return out^


def _parse(text: String) raises -> Seal:
    """The seal `text` holds."""
    var bytes = _bytes(text)
    return Seal.parse(Span(bytes))


def _parse_err(text: String) raises -> SealError:
    """The error `Seal.parse` of `text` fails with; raises when it reads."""
    var bytes = _bytes(text)
    try:
        _ = Seal.parse(Span(bytes))
    except e:
        return e.copy()
    raise Error("taken: the seal was read: " + text)


def _unreadable(why: String) -> SealError:
    return SealError.unreadable(why)


def _read_err(path: String) raises -> IoError:
    """The error `read_seal` of `path` fails with; raises when it reads."""
    try:
        _ = read_seal(path)
    except e:
        return e.copy()
    raise Error("taken: the seal was read: " + path)


def _place_is_open(dir: String) raises -> Bool:
    """Whether `dir`, or a directory above it, is not a directory closed to group and others and owned by this user or
    root: the tests that pass `check` cannot pass there. Says why, as a skip does."""
    var me = geteuid()
    var parts = List[String]()
    for piece in dir.split("/"):
        var part = String(piece)
        if part.byte_length() > 0:
            parts.append(part^)
    var at = String("/")
    var i = 0
    while True:
        var found = lstat(at)
        var closed = False
        if found:
            var st = found.value()
            closed = st.kind == FileKind.DIRECTORY and (st.mode & 0o022) == 0 and (st.uid == me or st.uid == 0)
        if not closed:
            print("skipped: " + at + " is not a directory closed to group and others and owned by this user or root")
            return True
        if i == len(parts):
            return False
        at = join(at, parts[i])
        i += 1


# Proves a seal is written in exactly its published form and read back whole:
# `{"schema":1,"tree_digest":..,"package_digest":..}` with no space and no
# line feed, schema 1, the two digests as given. Catches a change of the
# published form, which is a public format.
def test_a_seal_is_written_in_its_published_form() raises:
    var seal = Seal.new(TREE, PACKAGE)
    assert_equal(
        seal.to_json(),
        '{"schema":1,"tree_digest":"' + String(TREE) + '","package_digest":"' + String(PACKAGE) + '"}',
    )
    assert_equal(seal.to_json().byte_length(), 177)
    assert_equal(SEAL_SCHEMA, UInt64(1))
    assert_equal(MAX_SEAL_BYTES, UInt64(4096))
    assert_equal(seal.tree_digest(), TREE)
    assert_equal(seal.package_digest(), PACKAGE)
    assert_true(_parse(seal.to_json()) == seal)


# Proves a seal is read additively: a field this release does not know (a
# string, or an object) is ignored; of two members of one name the last is read; a seal of
# schema 2 is refused as a schema (and before its digests are looked at), not as
# unreadable, with the text of the Rust crate. Catches a reader that refuses what a
# later release adds, or that mistakes a newer schema for a damaged seal.
def test_a_seal_reads_additively() raises:
    var seal = Seal.new(TREE, PACKAGE)
    var extra = _parse(
        '{"schema":1,"tree_digest":"'
        + String(TREE)
        + '","package_digest":"'
        + String(PACKAGE)
        + '","signed_by":"x","signed":{"by":["ci",1,null]}}'
    )
    assert_true(extra == seal)
    var last = _parse(
        '{"schema":2,"schema":1,"tree_digest":"x","tree_digest":"'
        + String(TREE)
        + '","package_digest":"'
        + String(PACKAGE)
        + '"}'
    )
    assert_true(last == seal)
    var newer = _parse_err('{"schema":2,"tree_digest":"' + String(TREE) + '"}')
    assert_true(newer == SealError.schema(2))
    assert_equal(String(newer), "the seal has schema 2; this release reads schema 1 only")
    assert_true(_parse_err('{"schema":0}') == SealError.schema(0))


# Proves each way a seal is unreadable says so, with the Rust text: a text that is not
# JSON (only the prefix is pinned: the parser's own message follows), bytes that are not UTF-8, a
# truncated seal and one with something after it, no schema or one that is not a whole
# number (missing, a string, negative, a fraction, too large, null, in a value that is not
# an object), and a tree or package digest that is missing, short, upper-case or not a
# string. Catches a refusal that is the wrong kind or the wrong text.
def test_a_seal_that_is_not_one_is_unreadable() raises:
    var good = _json(TREE, PACKAGE)
    var cut = _bytes(good)
    _ = cut.pop()
    var truncated = _parse_err(String(unsafe_from_utf8=Span(cut)))
    assert_true(truncated.kind == SealError.UNREADABLE)
    assert_true(String(truncated).startswith(UNREADABLE + "not a JSON object: "))
    var after = _parse_err(good + " x")
    assert_true(String(after).startswith(UNREADABLE + "not a JSON object: "))
    var not_utf8: List[UInt8] = [UInt8(0xFF), UInt8(0xFE)]
    var raised = False
    try:
        _ = Seal.parse(Span(not_utf8))
    except e:
        raised = e.kind == SealError.UNREADABLE and String(e).startswith(UNREADABLE + "not a JSON object: ")
    assert_true(raised)

    var no_schema = _unreadable("no whole-number schema")
    assert_equal(String(no_schema), UNREADABLE + "no whole-number schema")
    assert_true(_parse_err('{"tree_digest":"x"}') == no_schema)
    assert_true(_parse_err("[1]") == no_schema)
    assert_true(_parse_err('{"schema":"1"}') == no_schema)
    assert_true(_parse_err('{"schema":-1}') == no_schema)
    assert_true(_parse_err('{"schema":1.5}') == no_schema)
    assert_true(_parse_err('{"schema":1.0}') == no_schema)
    assert_true(_parse_err('{"schema":18446744073709551616}') == no_schema)
    assert_true(_parse_err('{"schema":null}') == no_schema)

    var no_tree = _unreadable("no tree_digest of 64 lower-case hex digits")
    assert_equal(String(no_tree), UNREADABLE + "no tree_digest of 64 lower-case hex digits")
    assert_true(_parse_err('{"schema":1,"package_digest":"' + String(PACKAGE) + '"}') == no_tree)
    assert_true(_parse_err(_json("ab", PACKAGE)) == no_tree)
    assert_true(_parse_err(_json(String(UPPER), PACKAGE)) == no_tree)
    assert_true(_parse_err('{"schema":1,"tree_digest":7,"package_digest":"' + String(PACKAGE) + '"}') == no_tree)
    var no_package = _unreadable("no package_digest of 64 lower-case hex digits")
    assert_equal(String(no_package), UNREADABLE + "no package_digest of 64 lower-case hex digits")
    assert_true(_parse_err('{"schema":1,"tree_digest":"' + String(TREE) + '"}') == no_package)
    assert_true(_parse_err(_json(TREE, _run("0", 63))) == no_package)
    assert_true(_parse_err(_json(TREE, _run("g", 64))) == no_package)


def _refuses(tree: String, package: String, bad: String) raises:
    """`Seal.new()` of the two digests is refused as BadDigest of `bad`, with the Rust text."""
    try:
        _ = Seal.new(tree, package)
    except e:
        assert_true(e == SealError.bad_digest(bad))
        assert_equal(String(e), bad + " is not a SHA-256 of 64 lower-case hex digits")
        return
    raise Error("taken: a seal was made of " + tree + " and " + package)


# Proves a seal is made only of two digests of 64 lower-case hex digits: the tree digest is
# looked at first, and the digest that is refused is named as given. Catches a digest
# of another length or case let through, or the wrong digest named.
def test_a_seal_holds_two_digests_of_lower_case_hex() raises:
    var upper = String(UPPER)
    var short = _run("0", 63)
    _refuses(upper, String(PACKAGE), upper)
    _refuses(String(TREE), short, short)
    _refuses(upper, short, upper)
    _refuses(String(""), String(PACKAGE), String(""))
    assert_true(SealError.schema(2) != SealError.schema(3))
    assert_true(SealError.schema(2) != SealError.bad_digest("2"))


# Proves a seal that is a link, a FIFO, a directory or larger than 4096 bytes is refused
# before it is read, as InvalidData with the text of the Rust crate, and that one that is not
# there is NotFound, one of exactly 4096 bytes reads whole, and a FIFO is not waited on. Catches a
# seal that is followed to what a link names, one that blocks the daemon, and a seal that is
# read without bound.
def test_a_seal_that_is_a_link_a_fifo_or_too_large_is_refused() raises:
    var p = _dir("refused")
    var good = join(p, "1.seal")
    var text = _json(TREE, PACKAGE)
    _write(good, text)
    assert_equal(len(read_seal(good)), 177)
    symlink("1.seal", join(p, "link.seal"))
    var err = _read_err(join(p, "link.seal"))
    assert_true(err.kind == IoError.INVALID_DATA)
    assert_equal(String(err), "the seal is a link")
    mkfifo(join(p, "fifo.seal"), 0o600)
    err = _read_err(join(p, "fifo.seal"))
    assert_true(err.kind == IoError.INVALID_DATA)
    assert_equal(String(err), "the seal is not a regular file")
    mkdir(join(p, "dir.seal"))
    assert_equal(String(_read_err(join(p, "dir.seal"))), "the seal is not a regular file")
    _write(join(p, "full.seal"), _padded(text, 4096))
    var full = read_seal(join(p, "full.seal"))
    assert_equal(len(full), 4096)
    assert_true(Seal.parse(Span(full)) == Seal.new(TREE, PACKAGE))
    _write(join(p, "big.seal"), _padded(text, 4097))
    err = _read_err(join(p, "big.seal"))
    assert_true(err.kind == IoError.INVALID_DATA)
    assert_equal(String(err), "the seal is larger than 4096 bytes")
    err = _read_err(join(p, "absent.seal"))
    assert_true(err.kind == IoError.NOT_FOUND)


# Proves the helpers the seal and the digest read through do what the Rust calls do: a file
# opened without following reads in pieces of at most the size asked and then reads 0, and its
# facts are a regular file of its size; a link is refused with `is_link_loop` and a missing file is
# not that; a FIFO opened non-blocking opens at once and is not a regular file; a directory
# opens and its read is an error of its own kind. Catches a link opened by what it names, a
# read that runs past the size asked, and a FIFO open that waits.
def test_the_nofollow_open_reads_in_pieces_and_names_a_link() raises:
    var p = _dir("nofollow")
    _write(join(p, "f"), "hello")
    var fd = open_nofollow(join(p, "f"), False)
    var chunk = List[UInt8]()
    assert_equal(read_some(fd, chunk, 3), 3)
    assert_equal(len(chunk), 3)
    assert_equal(chunk[0], UInt8(ord("h")))
    assert_equal(read_some(fd, chunk, 100), 2)
    assert_equal(read_some(fd, chunk, 100), 0)
    var st = fstat_fd(fd)
    assert_true(st.kind == FileKind.REGULAR)
    assert_equal(st.size, 5)

    symlink("f", join(p, "link"))
    var looped = False
    try:
        _ = open_nofollow(join(p, "link"), False)
    except e:
        looped = e.is_link_loop()
    assert_true(looped)
    var missing = True
    try:
        _ = open_nofollow(join(p, "none"), True)
    except e:
        missing = e.is_link_loop()
    assert_false(missing)

    mkfifo(join(p, "fifo"), 0o600)
    var pipe = open_nofollow(join(p, "fifo"), True)
    assert_true(fstat_fd(pipe).kind == FileKind.OTHER)
    var again = False
    try:
        mkfifo(join(p, "fifo"), 0o600)
    except e:
        again = e.kind == IoError.ALREADY_EXISTS
    assert_true(again)

    mkdir(join(p, "d"))
    var dir_fd = open_nofollow(join(p, "d"), False)
    var is_dir = False
    try:
        _ = read_some(dir_fd, chunk, 10)
    except e:
        is_dir = e.kind == IoError.IS_A_DIRECTORY
    assert_true(is_dir)


# Proves a staged version is checked as the tree it was sealed from: the seal's tree digest is
# the staged digest; a link beside the hook is Untrusted (named by its relative path), a setuid
# file is Untrusted, and a byte changed is Changed. Catches a staged check that passes a
# link, a setuid file or a tree that changed.
def test_staged_check_refuses_a_symlink_a_setuid_file_and_a_changed_tree() raises:
    var pkg = _dir("staged")
    if _place_is_open(pkg):
        return
    var dir = join(pkg, "v1")
    mkdir(dir)
    chmod(dir, 0o755)
    mkdir(join(dir, "bin"))
    chmod(join(dir, "bin"), 0o755)
    _write(join(dir, "bin/x"), "a")
    chmod(join(dir, "bin/x"), 0o555)
    _write(join(dir, "manifest.toml"), "schema = 1\n")
    _write(join(pkg, "v1.seal"), Seal.new(tree_digest(dir), PACKAGE).to_json())
    var staged = Staged.seal(dir)
    var sealed = read_seal(join(pkg, "v1.seal"))
    assert_equal(Seal.parse(Span(sealed)).tree_digest(), staged.digest())
    assert_equal(staged.check("bin/x"), join(dir, "bin/x"))

    symlink("x", join(dir, "bin/y"))
    var err = _check_err(staged)
    assert_true(err == ArtifactError.untrusted("bin/y"))
    unlink(join(dir, "bin/y"))

    if keeps_mode_bits(pkg, 0o4555):
        chmod(join(dir, "bin/x"), 0o4555)
        assert_true(_check_err(staged).kind == ArtifactError.UNTRUSTED)
        chmod(join(dir, "bin/x"), 0o555)

    chmod(join(dir, "bin/x"), 0o755)
    with open(join(dir, "bin/x"), "w") as f:
        f.write("b")
    chmod(join(dir, "bin/x"), 0o555)
    assert_true(_check_err(staged).kind == ArtifactError.CHANGED)


def _check_err(staged: Staged) raises -> ArtifactError:
    """The error `check` of `bin/x` fails with; raises when it passes."""
    try:
        _ = staged.check("bin/x")
    except e:
        return e.copy()
    raise Error("taken: the check passed")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
