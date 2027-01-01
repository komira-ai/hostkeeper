# =============================================================================
# test_artifact.mojo -- the verified artifact: a tree that changed after it was
# verified never yields a hook.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/artifact.rs. The literal digest of the
# fixed tree (`a_tree_with_no_link_keeps_its_digest`) is in test_tree_digest.mojo
# with the other literal digests. `the_rigs_two_releases_differ` needs the `Rig`: it is in
# test_runner_record.mojo.
#
# The owner of a file is injected, as in the Rust: a test that needs a file of
# another user gives `check_as` an `OwnerOf` that says so; nothing is chowned.
# A test of `check` passes only where the scratch directory and every directory
# above it are closed to group and others and owned by this user or root (the
# check refuses any other place, as it should); where that is not so the test
# says why and stops (`_place_is_open`), as the tests of the place itself cannot
# run there.
#
# New in the Mojo port: the error texts word for word, a tree that is gone when it
# is checked, a parent that is a file, the `OwnerOf` of the host, and `list_entries`
# and `real_path` of `_sys`.
# =============================================================================

from byte_buffer.file_identity import set_file_mtime_ns
from libc.path_calls import FileKind, FileStat
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import (
    IoError,
    chmod,
    geteuid,
    join,
    list_entries,
    lstat,
    mkdir,
    mkfifo,
    real_path,
    remove_tree,
    rename,
    symlink,
    unlink,
)
from hostkeeper_steps.artifact import (
    ArtifactError,
    EntryKind,
    HostOwner,
    Owner,
    OwnerOf,
    Staged,
    read_tree,
    tree_digest,
    trusted_owners,
)
from hostkeeper_steps.fakes import keeps_mode_bits, scratch

comptime HOOK = "#!hook\n"


struct _Foreign(OwnerOf, Copyable, Movable):
    """An owner port that gives the files, or the links, to the user 4242 and leaves the rest to the host."""

    var files: Bool
    var links: Bool

    def __init__(out self, files: Bool, links: Bool):
        self.files = files
        self.links = links

    def owner(self, stat: FileStat) -> Owner:
        if (self.files and stat.kind == FileKind.REGULAR) or (self.links and stat.kind == FileKind.SYMLINK):
            return Owner(UInt32(4242), stat.gid)
        return Owner(stat.uid, stat.gid)


def _dir(name: String) raises -> String:
    """A new empty directory of the test, at its real path and at 0755."""
    var dir = real_path(scratch(test_tmpdir(), "artifact_" + name))
    chmod(dir, 0o755)
    return dir^


def _mkdir(path: String) raises:
    """Makes the directory `path` at 0755."""
    mkdir(path)
    chmod(path, 0o755)


def _put(path: String, text: String) raises:
    """Writes the file `path` with `text` at 0644."""
    with open(path, "w") as f:
        f.write(text)
    chmod(path, 0o644)


def _tree(name: String) raises -> String:
    """The tree of the Rust tests: `bin/hook` and `VERSION`."""
    var p = _dir(name)
    _mkdir(join(p, "bin"))
    _put(join(p, "bin/hook"), HOOK)
    _put(join(p, "VERSION"), "2.0.0\n")
    return p^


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


def _digest_err(dir: String) raises -> ArtifactError:
    """The error `tree_digest` of `dir` fails with; raises when it does not."""
    try:
        _ = tree_digest(dir)
    except e:
        return e.copy()
    raise Error("taken: the digest of " + dir + " was read")


def _seal_err(dir: String) raises -> ArtifactError:
    """The error `Staged.seal` of `dir` fails with; raises when it does not."""
    try:
        _ = Staged.seal(dir)
    except e:
        return e.copy()
    raise Error("taken: " + dir + " was sealed")


def _check_err(staged: Staged, hook: String) raises -> ArtifactError:
    """The error `check` of `hook` fails with; raises when it does not."""
    try:
        _ = staged.check(hook)
    except e:
        return e.copy()
    raise Error("taken: the check of " + hook + " passed")


def _check_as_err[
    O: OwnerOf
](staged: Staged, hook: String, trusted: List[UInt32], owner: O) raises -> ArtifactError:
    """The error `check_as` of `hook` fails with, the owners and the owner port given; raises when it does not."""
    try:
        _ = staged.check_as(hook, trusted, owner)
    except e:
        return e.copy()
    raise Error("taken: the check of " + hook + " passed")


def _has(text: String, part: String) -> Bool:
    return text.find(part).or_else(-1) >= 0


def _moved(p: String, mut seen: List[String]) raises:
    """The digest of `p` is one it never had; remembers it."""
    var d = tree_digest(p)
    assert_false(d in seen)
    seen.append(d)


# Proves a digest is a function of the tree: the same tree twice gives one
# digest, and it is 64 lower-case hex digits. Catches a digest that is not a
# function of the tree.
def test_the_digest_of_a_tree_is_stable_hex() raises:
    var p = _tree("stable")
    var a = tree_digest(p)
    assert_equal(a, tree_digest(p))
    assert_equal(a.byte_length(), 64)
    for b in a.as_bytes():
        assert_true((b >= UInt8(ord("0")) and b <= UInt8(ord("9"))) or (b >= UInt8(ord("a")) and b <= UInt8(ord("f"))))


# Proves every kind of change moves the digest to a value it never had: a
# content edit, a mode, an added file, a rename, an empty directory added, a file
# removed, a directory made a file. Catches a digest that misses a kind of change.
def test_every_kind_of_change_moves_the_digest() raises:
    var p = _tree("moves")
    var seen = List[String]()
    seen.append(tree_digest(p))
    _put(join(p, "VERSION"), "2.0.1\n")
    _moved(p, seen)
    chmod(join(p, "bin/hook"), 0o755)
    _moved(p, seen)
    _put(join(p, "extra"), "")
    _moved(p, seen)
    rename(join(p, "extra"), join(p, "extra2"))
    _moved(p, seen)
    _mkdir(join(p, "empty"))
    _moved(p, seen)
    unlink(join(p, "extra2"))
    _moved(p, seen)
    remove_tree(join(p, "empty"))
    _put(join(p, "empty"), "")
    _moved(p, seen)


# Proves the framing keeps names and contents apart: a file `ab` holding `c` and
# a file `a` holding `bc` are different trees. Catches a framing that lets two
# different trees hash alike.
def test_names_and_contents_cannot_run_together() raises:
    var x = _dir("frame_x")
    var y = _dir("frame_y")
    _put(join(x, "ab"), "c")
    _put(join(y, "a"), "bc")
    assert_true(tree_digest(x) != tree_digest(y))


# Proves a check never returns a hook of a tree it did not compare: sealed, it
# yields the path of the hook; altered by one byte, it is Changed with both
# digests named, and its text says so. Catches a check that skips the digest.
def test_a_tree_altered_after_sealing_is_refused() raises:
    var p = _tree("altered")
    if _place_is_open(p):
        return
    var staged = Staged.seal(p)
    assert_equal(staged.check("bin/hook"), join(p, "bin/hook"))
    _put(join(p, "bin/hook"), "#!hook!\n")
    var err = _check_err(staged, "bin/hook")
    assert_true(err.kind == ArtifactError.CHANGED)
    assert_equal(err.expected, staged.digest())
    assert_true(err.found != err.expected)
    assert_true(_has(String(err), "changed after it was verified"))


# Proves only a plain relative regular file is a hook: an absolute path, `..`, an
# empty path and a path through `..` are BadHookPath (the text says "relative
# path"); a directory and a missing file are HookMissing (the text says "not a
# regular file"). Catches a hook path that can leave the tree.
def test_only_a_plain_relative_regular_file_is_a_hook() raises:
    var p = _tree("hook")
    if _place_is_open(p):
        return
    var staged = Staged.seal(p)
    var bad: List[String] = ["/usr/bin/hook", "../x", "", "bin/../bin/hook", "./bin/hook"]
    for hook in bad:
        var err = _check_err(staged, hook)
        assert_true(err.kind == ArtifactError.BAD_HOOK_PATH)
        assert_true(err == ArtifactError.bad_hook_path(hook))
        assert_true(_has(String(err), "relative path"))
    var missing: List[String] = ["bin", "nothing"]
    for hook in missing:
        var err = _check_err(staged, hook)
        assert_true(err == ArtifactError.hook_missing(hook))
        assert_true(_has(String(err), "not a regular file"))


# Proves a digest does not skip what it cannot hash: a FIFO and a link outside
# `tree/` are refused by name (and the link by the seal too), and a tree that is
# not there is an I/O error that says so. Catches a digest that quietly leaves
# an entry out.
def test_what_cannot_be_hashed_is_refused() raises:
    var p = _tree("fifo")
    mkfifo(join(p, "pipe"), 0o600)
    var err = _digest_err(p)
    assert_true(err == ArtifactError.unsupported("pipe"))
    assert_true(_has(String(err), "neither a regular file nor a directory"))
    unlink(join(p, "pipe"))
    symlink("VERSION", join(p, "bin/link"))
    assert_true(_digest_err(p) == ArtifactError.unsupported("bin/link"))
    assert_true(_seal_err(p).kind == ArtifactError.UNSUPPORTED)
    var absent = join(p, "absent")
    err = _digest_err(absent)
    assert_true(err.kind == ArtifactError.IO)
    assert_true(err.io.kind == IoError.NOT_FOUND)
    assert_true(_has(String(err), "cannot read the staged release"))
    assert_true(_seal_err(absent).kind == ArtifactError.IO)


# Proves a staged release that others can change is not trusted: a tree
# writable by group and a parent writable by others are Untrusted, naming the
# one that is open (the text says "closed to group and others"); the same trees
# closed are accepted. Catches a place that is trusted while others can swap it.
def test_the_tree_and_its_parents_must_be_closed() raises:
    var s = _dir("place")
    if _place_is_open(s):
        return
    var outer = join(s, "outer")
    var inner = join(outer, "inner")
    _mkdir(outer)
    _mkdir(inner)
    _mkdir(join(inner, "bin"))
    _put(join(inner, "bin/hook"), HOOK)
    var staged = Staged.seal(inner)
    _ = staged.check("bin/hook")

    chmod(inner, 0o775)
    var err = _check_err(staged, "bin/hook")
    assert_true(err == ArtifactError.untrusted(inner))
    assert_true(_has(String(err), "closed to group and others"))
    chmod(inner, 0o755)

    chmod(outer, 0o757)
    assert_true(_check_err(staged, "bin/hook") == ArtifactError.untrusted(outer))
    chmod(outer, 0o755)
    _ = staged.check("bin/hook")


# Proves a tree sealed through a link above it is named by its real path (as on
# macOS, where `/var` is a link to `/private/var`): the seal has the real path and
# the digest of the same tree sealed directly, and the check passes and returns the
# hook on that path; the real parents are still judged (one open to others is
# Untrusted, named by its real path), a byte changed is still Changed, and a tree
# that is itself a link is Untrusted, sealed directly or through the linked
# parent. Catches a refusal of every tree under a linked parent and a trust of a
# linked tree.
def test_a_linked_parent_is_judged_by_its_real_path() raises:
    var real = _dir("linked_parent")
    if _place_is_open(real):
        return
    var outer = join(real, "private/var")
    var inner = join(outer, "inner")
    _mkdir(join(real, "private"))
    _mkdir(outer)
    _mkdir(inner)
    _mkdir(join(inner, "bin"))
    _put(join(inner, "bin/hook"), HOOK)
    var var_link = join(real, "var")
    symlink("private/var", var_link)
    var hook = String("bin/hook")

    var through = Staged.seal(join(var_link, "inner"))
    assert_equal(through.dir(), inner)
    assert_equal(through.digest(), Staged.seal(inner).digest())
    assert_equal(through.check(hook), join(inner, "bin/hook"))

    chmod(outer, 0o757)
    assert_true(_check_err(through, hook) == ArtifactError.untrusted(outer))
    chmod(outer, 0o755)

    _put(join(inner, "bin/hook"), "#!hoox\n")
    var err = _check_err(through, hook)
    assert_true(err.kind == ArtifactError.CHANGED)
    assert_equal(err.expected, through.digest())
    assert_true(err.found != err.expected)

    var linked_tree = join(outer, "linked")
    symlink("inner", linked_tree)
    var sealed = Staged.seal(linked_tree)
    assert_true(_check_err(sealed, hook) == ArtifactError.untrusted(linked_tree))
    var via = Staged.seal(join(var_link, "linked"))
    assert_true(_check_err(via, hook) == ArtifactError.untrusted(linked_tree))


# Proves a tree whose parent cannot be resolved cannot be sealed: a missing
# parent is an I/O error of kind NotFound, and a parent below a file is one of
# kind NotADirectory. Catches a seal of a tree that cannot be read.
def test_a_tree_whose_parent_is_missing_cannot_be_sealed() raises:
    var s = _dir("parent_missing")
    var err = _seal_err(join(s, "missing/tree"))
    assert_true(err.kind == ArtifactError.IO)
    assert_true(err.io.kind == IoError.NOT_FOUND)
    _put(join(s, "file"), "x")
    err = _seal_err(join(s, "file/sub/tree"))
    assert_true(err.kind == ArtifactError.IO)
    assert_true(err.io.kind == IoError.NOT_A_DIRECTORY)


def _link_refused(s: String, staged: Staged, link: String, target: String) raises:
    """A link `link` to `target` is added to the sealed tree `s`: the seal refuses it as unsupported and the check of
    a hook through it as untrusted; then it is removed."""
    symlink(target, join(s, link))
    assert_true(_seal_err(s) == ArtifactError.unsupported(link))
    assert_true(_check_err(staged, link + "/hook") == ArtifactError.untrusted(link))
    unlink(join(s, link))


# Proves a link in a release is not trusted: a link to a directory inside or
# outside the tree cannot be sealed, and one added after sealing (beside the
# hook, or in the hook's place) makes the check refuse the tree as Untrusted,
# naming the link. Catches a link taken for the directory it names.
def test_a_link_in_the_tree_is_refused_at_seal_and_at_check() raises:
    var s = _dir("mid_link")
    var outside = _dir("mid_link_out")
    if _place_is_open(s):
        return
    _put(join(outside, "hook"), "#!out\n")
    _mkdir(join(s, "real"))
    _put(join(s, "real/hook"), "#!in\n")
    var staged = Staged.seal(s)
    _ = staged.check("real/hook")
    _link_refused(s, staged, "inside", join(s, "real"))
    _link_refused(s, staged, "outside", outside)
    unlink(join(s, "real/hook"))
    symlink(join(outside, "hook"), join(s, "real/hook"))
    assert_true(_check_err(staged, "real/hook") == ArtifactError.untrusted("real/hook"))


# Proves the digest holds kind, name, mode, size and bytes only: a file whose
# times change keeps the whole tree it was read as, and the entries read back
# carry the names in digest order, kind, size, mode and contents. Catches an
# owner or a time in the digest (an unpacked package has neither from its
# archive).
def test_the_digest_holds_kind_name_mode_size_and_bytes_only() raises:
    var p = _tree("owner_digest")
    var before = read_tree(p)
    assert_true(set_file_mtime_ns(join(p, "VERSION"), 0))
    assert_true(before == read_tree(p))
    assert_equal(len(before.entries), 3)
    var names = List[String]()
    for i in range(len(before.entries)):
        names.append(before.entries[i].name.copy())
    var expected: List[String] = ["VERSION", "bin", "bin/hook"]
    assert_true(names == expected)
    var version = before.entries[0].copy()
    assert_true(version.kind == EntryKind.FILE)
    assert_equal(version.size, 6)
    assert_equal(version.mode & 0o7000, 0)
    assert_true(Bool(version.content))
    assert_true(before.entries[1].kind == EntryKind.DIR)
    assert_false(Bool(before.entries[1].content))
    assert_true(before.entries[0] != before.entries[2])
    chmod(join(p, "VERSION"), 0o755)
    assert_true(before != read_tree(p))


# Proves only the trusted owners may own the tree and what is in it: with this
# user and root trusted the tree passes; with no one trusted it is Untrusted; a
# file owned by another user is Untrusted though the directories are fine.
# Catches a foreign owner being trusted.
def test_only_the_trusted_owners_may_own_the_tree_and_what_is_in_it() raises:
    var p = _tree("foreign")
    if _place_is_open(p):
        return
    var staged = Staged.seal(p)
    var trusted: List[UInt32] = [geteuid(), UInt32(0)]
    _ = staged.check_as("bin/hook", trusted, HostOwner())
    var nobody = List[UInt32]()
    assert_true(_check_as_err(staged, "bin/hook", nobody, HostOwner()).kind == ArtifactError.UNTRUSTED)
    var err = _check_as_err(staged, "bin/hook", trusted, _Foreign(True, False))
    assert_true(err.kind == ArtifactError.UNTRUSTED)
    assert_true(err.path.endswith("VERSION") or err.path.endswith("hook"))


def _entry_refused(name: String, mode: Int, is_dir: Bool) raises:
    """After sealing a tree, the entry is given `mode`: the check refuses the tree as Untrusted."""
    var p = _tree("entry_" + name)
    if _place_is_open(p):
        return
    if not keeps_mode_bits(p, mode):
        return
    var staged = Staged.seal(p)
    var target = join(p, String("bin") if is_dir else String("VERSION"))
    chmod(target, mode)
    assert_true(_check_err(staged, "bin/hook").kind == ArtifactError.UNTRUSTED)


# Proves an entry a service could rewrite, or that runs with more than its
# owner's rights, is refused: a setuid file, a setgid file, a file writable by
# group or by others, and a directory writable by group. Catches a mode that is
# trusted.
def test_a_tree_with_setuid_or_writable_entries_is_refused() raises:
    _entry_refused("suid", 0o4755, False)
    _entry_refused("sgid", 0o2755, False)
    _entry_refused("gw", 0o664, False)
    _entry_refused("ow", 0o646, False)
    _entry_refused("dgw", 0o775, True)


# Proves a staged directory must be absolute and plain: a relative path, one
# with `..`, an empty one and the root are Untrusted with the path as given, and
# are not even sealed. Catches a check of the ancestors of something other than
# the tree that is run.
def test_the_staged_directory_must_be_absolute_and_plain() raises:
    var dirs: List[String] = ["relative/tree", "/a/../b", "", "/"]
    for staged_dir in dirs:
        assert_true(_seal_err(staged_dir) == ArtifactError.untrusted(staged_dir))


# Proves a tree that is gone when it is checked is an I/O error of kind
# NotFound (the place is read first and cannot be). Catches a check that takes a
# missing tree for a trusted one.
def test_a_tree_that_is_gone_is_an_io_error() raises:
    var p = _tree("gone")
    if _place_is_open(p):
        return
    var staged = Staged.seal(p)
    remove_tree(p)
    var err = _check_err(staged, "bin/hook")
    assert_true(err.kind == ArtifactError.IO)
    assert_true(err.io.kind == IoError.NOT_FOUND)


# Proves the trusted owners are this user and root, and the host's owner of a
# file is the user and group the file system holds. Catches an owner read from
# the wrong field.
def test_the_host_owners_are_the_user_and_root() raises:
    var owners = trusted_owners()
    assert_equal(len(owners), 2)
    assert_equal(owners[0], geteuid())
    assert_equal(owners[1], UInt32(0))
    var p = _tree("host_owner")
    var found = lstat(join(p, "VERSION"))
    assert_true(Bool(found))
    var st = found.value()
    var owner = HostOwner().owner(st)
    assert_equal(owner.uid, st.uid)
    assert_equal(owner.gid, st.gid)


# Proves every error writes the text of the Rust crate, word for word, and two errors are equal
# only when they are the same error. Catches a text that drifts from the one the runner reports.
def test_every_artifact_error_writes_its_rust_text() raises:
    assert_equal(
        String(ArtifactError.from_io(IoError.os(2))),
        "cannot read the staged release: No such file or directory (os error 2)",
    )
    assert_equal(
        String(ArtifactError.unsupported("bin/x")),
        'the staged release holds "bin/x", which is neither a regular file nor a directory (a link is taken only inside'
        " tree/)",
    )
    assert_equal(
        String(ArtifactError.changed("aa", "bb")),
        "the staged release changed after it was verified: it was aa, it is bb",
    )
    assert_equal(
        String(ArtifactError.untrusted("/a/b")),
        '"/a/b" is not trusted: it must be an absolute plain path of real directories owned by the updater or root and'
        " closed to group and others, and nothing in the tree may be a link, owned by another user, setuid, setgid or"
        " writable by group or others",
    )
    assert_equal(
        String(ArtifactError.bad_hook_path("../x")),
        'the hook path "../x" is not a relative path of plain names',
    )
    assert_equal(
        String(ArtifactError.hook_missing("bin")),
        'the hook "bin" is not a regular file of the staged release',
    )
    assert_true(ArtifactError.unsupported("a") == ArtifactError.unsupported("a"))
    assert_true(ArtifactError.unsupported("a") != ArtifactError.unsupported("b"))
    assert_true(ArtifactError.unsupported("a") != ArtifactError.untrusted("a"))
    assert_true(ArtifactError.changed("a", "b") != ArtifactError.changed("a", "c"))


# Proves `list_entries` gives the entries of a directory in byte order with the
# facts of each, a link described and not followed, and refuses a directory that
# is not there; `real_path` resolves a link and refuses a path with nothing at
# its end (NotFound) and one below a file (NotADirectory). Catches a listing
# that follows links and a real path that guesses.
def test_list_entries_and_real_path() raises:
    var p = _dir("sys_helpers")
    _mkdir(join(p, "a"))
    _put(join(p, "b"), "xyz")
    symlink("a", join(p, "c"))
    var entries = list_entries(p)
    assert_equal(len(entries), 3)
    assert_equal(entries[0].path, "a")
    assert_true(entries[0].stat.kind == FileKind.DIRECTORY)
    assert_equal(entries[1].path, "b")
    assert_true(entries[1].stat.kind == FileKind.REGULAR)
    assert_equal(entries[1].stat.size, 3)
    assert_equal(entries[2].path, "c")
    assert_true(entries[2].stat.kind == FileKind.SYMLINK)
    var missing = False
    try:
        _ = list_entries(join(p, "none"))
    except e:
        missing = e.kind == IoError.NOT_FOUND
    assert_true(missing)
    assert_equal(real_path(join(p, "c")), join(p, "a"))
    var absent = False
    try:
        _ = real_path(join(p, "none"))
    except e:
        absent = e.kind == IoError.NOT_FOUND
    assert_true(absent)
    var below_file = False
    try:
        _ = real_path(join(p, "b/x"))
    except e:
        below_file = e.kind == IoError.NOT_A_DIRECTORY
    assert_true(below_file)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
