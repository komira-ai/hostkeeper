# =============================================================================
# test_tree_links.mojo -- links inside `tree/` of a version directory: hashed
# by their target text, accepted by the check only there, never followed, and
# never on the way to a hook (docs/tree-digest.md, "The tree digest").
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/tree_links.rs. The test
# `a_link_is_read_as_kind_l_with_its_target_text` (the hand-framed digest of a
# link) is in test_tree_digest.mojo with the other literal digests; the rest are
# here. As in test_artifact.mojo, a test of `check` runs only where the scratch
# directory and every directory above it are closed to group and others and
# owned by this user or root, and says why when it does not; the owner of a
# link is injected (`OwnerOf`), never chowned.
# =============================================================================

from libc.path_calls import FileKind, FileStat
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import (
    chmod,
    geteuid,
    join,
    lstat,
    mkdir_p,
    real_path,
    remove_tree,
    rename,
    symlink,
    unlink,
)
from hostkeeper_steps.artifact import (
    ArtifactError,
    HostOwner,
    Owner,
    OwnerOf,
    Staged,
    read_tree,
    tree_digest,
)
from hostkeeper_steps.fakes import keeps_mode_bits, scratch


struct _Foreign(OwnerOf, Copyable, Movable):
    """An owner port that gives the links to the user 4242 and leaves the rest to the host."""

    def __init__(out self):
        pass

    def owner(self, stat: FileStat) -> Owner:
        if stat.kind == FileKind.SYMLINK:
            return Owner(UInt32(4242), stat.gid)
        return Owner(stat.uid, stat.gid)


def _mkdirs(path: String) raises:
    """Makes the directory `path` and the ones above it that are missing, and gives `path` 0755."""
    mkdir_p(path)
    chmod(path, 0o755)


def _put(path: String, text: String) raises:
    """Writes the file `path` with `text` at 0644."""
    with open(path, "w") as f:
        f.write(text)
    chmod(path, 0o644)


def _dir(name: String) raises -> String:
    """A new empty directory of the test, at its real path and at 0755."""
    var dir = real_path(scratch(test_tmpdir(), "links_" + name))
    chmod(dir, 0o755)
    return dir^


def _version(name: String) raises -> String:
    """A version directory: `target.json`, `apt/pkg.deb` and `tree/` with a real hook, a directory of it and a link
    `tree/usr/lib/x -> ../share/x` to a directory that is there."""
    var p = _dir(name)
    _put(join(p, "target.json"), "{}")
    _mkdirs(join(p, "apt"))
    _put(join(p, "apt/pkg.deb"), "deb")
    _mkdirs(join(p, "tree"))
    _mkdirs(join(p, "tree/usr"))
    _mkdirs(join(p, "tree/usr/lib"))
    _mkdirs(join(p, "tree/usr/share"))
    _mkdirs(join(p, "tree/usr/share/x"))
    _mkdirs(join(p, "tree/bin"))
    _put(join(p, "tree/bin/hook"), "#!hook\n")
    symlink("../share/x", join(p, "tree/usr/lib/x"))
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


def _tree_err(staged: Staged) raises -> ArtifactError:
    """The error `check_tree` fails with; raises when it does not."""
    try:
        staged.check_tree()
    except e:
        return e.copy()
    raise Error("taken: the check of the tree passed")


def _tree_as_err[O: OwnerOf](staged: Staged, trusted: List[UInt32], owner: O) raises -> ArtifactError:
    """The error `check_tree_as` fails with, the owners and the owner port given; raises when it does not."""
    try:
        staged.check_tree_as(trusted, owner)
    except e:
        return e.copy()
    raise Error("taken: the check of the tree passed")


def _seal_err(dir: String) raises -> ArtifactError:
    """The error `Staged.seal` of `dir` fails with; raises when it does not."""
    try:
        _ = Staged.seal(dir)
    except e:
        return e.copy()
    raise Error("taken: " + dir + " was sealed")


def _digest_err(dir: String) raises -> ArtifactError:
    """The error `tree_digest` of `dir` fails with; raises when it does not."""
    try:
        _ = tree_digest(dir)
    except e:
        return e.copy()
    raise Error("taken: the digest of " + dir + " was read")


def _hook_err(staged: Staged, hook: String) raises -> ArtifactError:
    """The error `check` of `hook` fails with; raises when it does not."""
    try:
        _ = staged.check(hook)
    except e:
        return e.copy()
    raise Error("taken: the check of " + hook + " passed")


# Proves a link inside `tree/` is an entry of the tree: it seals, checks (its own
# mode is not judged), and its digest follows its target text, which is never
# resolved: relinked to `../share/y` the digest moves and the check says Changed;
# relinked back it is the digest it was. Catches a link hashed by what it points to.
def test_a_link_inside_tree_seals_checks_and_follows_its_target_text() raises:
    var p = _version("inside")
    if _place_is_open(p):
        return
    var staged = Staged.seal(p)
    staged.check_tree()
    _ = staged.check("tree/bin/hook")
    var before = tree_digest(p)
    unlink(join(p, "tree/usr/lib/x"))
    symlink("../share/y", join(p, "tree/usr/lib/x"))
    assert_true(tree_digest(p) != before)
    assert_true(_tree_err(staged).kind == ArtifactError.CHANGED)
    unlink(join(p, "tree/usr/lib/x"))
    symlink("../share/x", join(p, "tree/usr/lib/x"))
    assert_equal(tree_digest(p), before)
    staged.check_tree()


# Proves a link may dangle or lead out of the version: it is hashed as text and never
# followed, so a link to a path that is not there and one up to the root both seal and check.
# Catches a link followed.
def test_a_link_is_never_followed_even_when_it_dangles_or_leaves_the_tree() raises:
    var p = _version("dangling")
    if _place_is_open(p):
        return
    symlink("/nowhere/at/all", join(p, "tree/abs"))
    symlink("../../../../..", join(p, "tree/usr/up"))
    var staged = Staged.seal(p)
    staged.check_tree()


def _outside_refused(name: String, link: String, to_dir: Bool) raises:
    """A link `link` is added to a sealed version: the seal says Unsupported, the check Untrusted, each naming it."""
    var p = _version(name)
    if _place_is_open(p):
        return
    var staged = Staged.seal(p)
    symlink(String("tree") if to_dir else String("target.json"), join(p, link))
    assert_true(_seal_err(p) == ArtifactError.unsupported(link))
    assert_true(_tree_err(staged) == ArtifactError.untrusted(link))


# Proves a link anywhere but inside `tree/` is refused: a top-level one, one under `apt/`
# to a file and one to `tree` itself; unsealable without trust, untrusted under the check,
# each named by its relative path. Catches a link taken outside the one directory that may hold one.
def test_a_link_outside_tree_is_refused_at_seal_and_at_check() raises:
    _outside_refused("top", "x", False)
    _outside_refused("apt", "apt/x", False)
    _outside_refused("apt_dir", "apt/d", True)


# Proves `tree` itself as a link is refused, though what it names is a directory with the
# same contents: its digest and its read are Unsupported("tree"), and a sealed version whose
# `tree` is swapped for a link to a copy of itself fails the check as Untrusted("tree").
# Catches a version whose whole tree is a link.
def test_tree_itself_as_a_link_is_refused() raises:
    var p = _dir("tree_link")
    _mkdirs(join(p, "real"))
    symlink("real", join(p, "tree"))
    assert_true(_digest_err(p) == ArtifactError.unsupported("tree"))
    var refused = False
    try:
        _ = read_tree(p)
    except e:
        refused = e.kind == ArtifactError.UNSUPPORTED
    assert_true(refused)

    var v = _version("tree_swapped")
    if _place_is_open(v):
        return
    var staged = Staged.seal(v)
    var copy = v + ".copy"
    remove_tree(copy)
    rename(join(v, "tree"), copy)
    symlink(copy, join(v, "tree"))
    assert_true(_tree_err(staged) == ArtifactError.untrusted("tree"))
    remove_tree(copy)


# Proves a link inside `tree/` still needs a trusted owner (read without following it): with
# the host's owners the version passes; with the links given to another user the check says
# Untrusted, naming the link. Catches a link whose owner is not looked at.
def test_a_link_inside_tree_owned_by_a_foreign_user_is_untrusted() raises:
    var p = _version("foreign")
    if _place_is_open(p):
        return
    var staged = Staged.seal(p)
    var trusted: List[UInt32] = [geteuid(), UInt32(0)]
    staged.check_tree_as(trusted, HostOwner())
    assert_true(_tree_as_err(staged, trusted, _Foreign()) == ArtifactError.untrusted("tree/usr/lib/x"))


# Proves files and directories inside `tree/` keep every rule beside a link: a setuid
# file and a directory writable by others are still refused, each named. Catches a
# relaxation of the rules for the entries of `tree/`.
def test_files_and_directories_inside_tree_keep_their_rules() raises:
    var p = _version("rules")
    if _place_is_open(p):
        return
    var staged = Staged.seal(p)
    if keeps_mode_bits(p, 0o4755):
        chmod(join(p, "tree/bin/hook"), 0o4755)
        assert_true(_tree_err(staged) == ArtifactError.untrusted("tree/bin/hook"))
        chmod(join(p, "tree/bin/hook"), 0o644)
    chmod(join(p, "tree/usr"), 0o777)
    assert_true(_tree_err(staged) == ArtifactError.untrusted("tree/usr"))


# Proves a hook never passes through a link: a directory component that is a link to a
# real directory holding the hook, and a last component that is a link to a regular file,
# are HookMissing, as are a file that is not there, a link, a directory as the last
# component and a file used as a directory; the real hook is returned on the real path.
# Catches a hook that leaves the tree through a link.
def test_a_hook_path_through_a_link_is_missing() raises:
    var p = _version("hook")
    if _place_is_open(p):
        return
    symlink("bin", join(p, "tree/sbin"))
    symlink("bin/hook", join(p, "tree/hook"))
    var staged = Staged.seal(p)
    assert_equal(staged.check("tree/bin/hook"), join(staged.dir(), "tree/bin/hook"))
    var missing: List[String] = [
        "tree/sbin/hook",
        "tree/hook",
        "tree/bin/absent",
        "tree/usr/lib/x",
        "tree/bin",
        "tree/bin/hook/more",
    ]
    for hook in missing:
        assert_true(_hook_err(staged, hook) == ArtifactError.hook_missing(hook))


# Proves `check_tree` passes on an unchanged tree and says Changed after a file edit, that
# it does not look at any hook, and that it still judges the place: with no trusted owner it
# is Untrusted. Catches a check of the tree that stops at the digest.
def test_check_tree_passes_unchanged_and_notices_an_edit() raises:
    var p = _version("check_tree")
    if _place_is_open(p):
        return
    var staged = Staged.seal(p)
    staged.check_tree()
    var nobody = List[UInt32]()
    assert_true(_tree_as_err(staged, nobody, HostOwner()).kind == ArtifactError.UNTRUSTED)
    _put(join(p, "tree/bin/hook"), "#!other\n")
    assert_true(_tree_err(staged).kind == ArtifactError.CHANGED)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
