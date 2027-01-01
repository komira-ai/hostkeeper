# =============================================================================
# test_host.mojo -- the host's file system as an installer sees it: logical paths under a
# root, and the accounts a check trusts.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/host_tests.rs. Every test of that file is here
# under its name but two: `walk_refuses_an_entry_whose_name_is_not_utf8` and
# `a_macs_filesystem_refuses_an_entry_name_that_is_not_utf8` (see not_ported in the answer:
# Mojo's `String` cannot name such an entry, and the second runs on a Mac only).
# `walk` answers a list of `WalkEntry` in the byte order of the logical paths (the Rust
# `BTreeMap`); a path is a String.
#
# New in the Mojo port: the digest of a file of exactly one buffer, of the empty file and of a
# file with a link on its way; `walk` of a directory with no entry; `parents` of a path with a
# trailing slash; the `Meta` of a fifo is the kind `Other`; `Host.mac()` is the root `/`.
#
# No fixture file is read.
# =============================================================================

from crypto import hex_lower_array_32, sha256
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError, chmod, join, lstat, mkdir, mkdir_p, mkfifo, symlink, write_atomic
from hostkeeper_steps.fakes import keeps_mode_bits, scratch

from hostkeeper_install.host import (
    GID_ADMIN,
    GID_WHEEL,
    Host,
    Ids,
    Kind,
    file_digest,
    link_target,
    logical,
    meta_of,
    parents,
    remove_tree,
    walk,
)

comptime U32_MAX = UInt32(0xFFFFFFFF)


def _dir(name: String) raises -> String:
    return scratch(test_tmpdir(), "host_" + name)


def _ids(dir: String) raises IoError -> Ids:
    """The accounts of the test: the scratch owner is root, its group is `wheel`."""
    var st = lstat(dir).value()
    return Ids(st.uid, st.gid, st.gid + 7)


def _write(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _exists(path: String) raises -> Bool:
    return Bool(lstat(path))


def _fails_meta(host: Host, path: String) raises -> Bool:
    try:
        _ = host.meta(path)
    except e:
        return True
    return False


# Proves the host's root maps to 0 and no other account maps to 0: root 501 is 0, 7 is 7, and
# 0 is 1. Catches an account that is taken for root.
def test_ids_map_the_hosts_root_to_zero_and_never_map_another_account_to_zero() raises:
    var ids = Ids(501, 20, 21)
    assert_equal(ids.uid(501), UInt32(0))
    assert_equal(ids.uid(7), UInt32(7))
    assert_equal(ids.uid(0), UInt32(1))


# Proves wheel and admin map to 0 and 80 and no other group takes either number (it takes the
# largest id), and a Mac's own ids map to themselves. Catches a host account that is not wheel
# or admin taking the id of a Mac's wheel or admin.
def test_ids_map_wheel_and_admin_and_keep_other_groups_off_their_numbers() raises:
    var ids = Ids(501, 20, 21)
    assert_equal(ids.gid(20), UInt32(GID_WHEEL))
    assert_equal(ids.gid(21), UInt32(GID_ADMIN))
    assert_equal(ids.gid(100), UInt32(100))
    assert_equal(ids.gid(UInt32(GID_WHEEL)), U32_MAX)
    assert_equal(ids.gid(UInt32(GID_ADMIN)), U32_MAX)
    assert_equal(Ids.mac().gid(80), UInt32(80))
    assert_equal(Ids.mac().uid(0), UInt32(0))
    assert_equal(GID_WHEEL, 0)
    assert_equal(GID_ADMIN, 80)


# Proves the kind of each file-type bit pattern: a file, a directory, a link, and anything else
# (a fifo, a socket, a device) is `Other`. Catches a type read from the permission bits.
def test_kind_of_mode_names_each_file_type() raises:
    assert_true(Kind.of_mode(0o100644) == Kind.FILE)
    assert_true(Kind.of_mode(0o040755) == Kind.DIR)
    assert_true(Kind.of_mode(0o120777) == Kind.LINK)
    assert_true(Kind.of_mode(0o010644) == Kind.OTHER)
    assert_true(Kind.of_mode(0o140644) == Kind.OTHER)
    assert_true(Kind.of_mode(0o020644) == Kind.OTHER)


# Proves a logical path is placed under the root (a doubled slash too), the root and the accounts
# are what the host was given, and a Mac's host is the real `/`. Catches a path that climbs out of
# the root.
def test_real_places_a_logical_path_under_the_root() raises:
    var host = Host("/scratch/root", Ids.mac())
    assert_equal(host.real("/Library/x"), "/scratch/root/Library/x")
    assert_equal(host.real("//a"), "/scratch/root/a")
    assert_equal(host.root(), "/scratch/root")
    assert_true(host.ids() == Ids.mac())
    assert_equal(Host.mac().real("/usr/bin/lsbom"), "/usr/bin/lsbom")
    assert_equal(Host.mac().root(), "/")


# Proves `meta` reads the kind, the mode with its setuid bit, and the accounts as a Mac numbers
# them, of a file, a link (not followed) and a directory, and nothing for a path that is not
# there. Catches a link followed, and an owner that is not mapped.
def test_meta_reads_kind_mode_and_accounts_without_following_a_link() raises:
    var dir = _dir("meta")
    var host = Host(dir, _ids(dir))
    # A file system that drops the setuid bit of a file (a farm Mac does) reads back the mode without it.
    var kept = keeps_mode_bits(dir, 0o4755)
    _write(join(dir, "f"), "x")
    chmod(join(dir, "f"), 0o4755)
    symlink("f", join(dir, "l"))
    mkdir(join(dir, "d"))
    var file = host.meta("/f").value()
    assert_true(file.kind == Kind.FILE)
    assert_equal(file.mode, 0o4755 if kept else 0o755)
    assert_equal(file.uid, UInt32(0))
    assert_equal(file.gid, UInt32(GID_WHEEL))
    assert_true(host.meta("/l").value().kind == Kind.LINK)
    assert_true(host.meta("/d").value().kind == Kind.DIR)
    assert_false(Bool(host.meta("/none")))


# Proves `meta` of a path below a file is an error, not nothing. Catches a failed look
# that reads as "not there".
def test_meta_through_a_file_is_an_error_not_nothing() raises:
    var dir = _dir("metaerr")
    var host = Host(dir, _ids(dir))
    _write(join(dir, "f"), "x")
    assert_true(_fails_meta(host, "/f/below"))


# Proves `through_link` is true when a directory above the path is a link or a file, and false
# for real directories, missing ones and a path at the top. Catches a delete that would go through a
# link to another place than the path names.
def test_through_link_finds_a_link_or_a_file_among_the_parents() raises:
    var dir = _dir("through")
    var host = Host(dir, _ids(dir))
    mkdir_p(join(dir, "real/sub"))
    symlink("real", join(dir, "link"))
    _write(join(dir, "file"), "x")
    assert_true(host.through_link("/link/sub/x"))
    assert_true(host.through_link("/file/x"))
    assert_false(host.through_link("/real/sub/x"))
    assert_false(host.through_link("/missing/sub/x"))
    assert_false(host.through_link("/x"))


# Proves `delete_file` deletes a file and a link (not its target) and leaves a directory or
# nothing, answering whether it deleted. Catches a link's target deleted, or a directory removed.
def test_delete_file_deletes_a_file_and_a_link_and_leaves_a_directory_or_nothing() raises:
    var dir = _dir("delfile")
    var host = Host(dir, _ids(dir))
    _write(join(dir, "f"), "x")
    _write(join(dir, "target"), "t")
    symlink("target", join(dir, "l"))
    mkdir(join(dir, "d"))
    assert_true(host.delete_file("/f"))
    assert_false(_exists(join(dir, "f")))
    assert_true(host.delete_file("/l"))
    assert_true(_exists(join(dir, "target")), "the link's target stays")
    assert_false(host.delete_file("/d"))
    assert_true(_exists(join(dir, "d")))
    assert_false(host.delete_file("/missing"))


# Proves a failed look at the path (below a file) is an error of `delete_file`. Catches an
# error read as "nothing to delete".
def test_delete_file_reports_a_meta_error() raises:
    var dir = _dir("delfileerr")
    var host = Host(dir, _ids(dir))
    _write(join(dir, "f"), "x")
    var failed = False
    try:
        _ = host.delete_file("/f/below")
    except e:
        failed = True
    assert_true(failed)


# Proves `delete_empty_dir` deletes an empty directory only: one with something in it, a
# missing path and a file are left. Catches a directory emptied by the delete, and a file removed.
def test_delete_empty_dir_deletes_only_an_empty_directory() raises:
    var dir = _dir("deldir")
    var host = Host(dir, _ids(dir))
    mkdir(join(dir, "empty"))
    mkdir_p(join(dir, "full/inner"))
    _write(join(dir, "file"), "x")
    assert_true(host.delete_empty_dir("/empty"))
    assert_false(_exists(join(dir, "empty")))
    assert_false(host.delete_empty_dir("/full"))
    assert_true(_exists(join(dir, "full/inner")))
    assert_false(host.delete_empty_dir("/missing"))
    assert_false(host.delete_empty_dir("/file"))
    assert_true(_exists(join(dir, "file")))


# Proves `parents` lists the directories above a path, `/` excluded, outermost first, empty
# for a top-level path and for `/`, and that doubled slashes are passed over. Catches a path
# listed with itself, or the root listed.
def test_parents_lists_the_directories_above_a_path_outermost_first() raises:
    var found = parents("/Library/LaunchDaemons/x.plist")
    assert_equal(len(found), 2)
    assert_equal(found[0], "/Library")
    assert_equal(found[1], "/Library/LaunchDaemons")
    assert_equal(len(parents("/x")), 0)
    assert_equal(len(parents("/")), 0)
    var doubled = parents("//a//b/c")
    assert_equal(len(doubled), 2)
    assert_equal(doubled[0], "/a")
    assert_equal(doubled[1], "/a/b")


# Proves `walk` lists every nested entry by its logical path with its kind, in the byte order of
# the paths, and does not follow a link out of the directory. Catches a walk that follows a link
# and lists what is outside.
def test_walk_lists_nested_entries_by_logical_path_and_does_not_follow_a_link() raises:
    var dir = _dir("walk")
    var outside = _dir("walkout")
    _write(join(outside, "secret"), "s")
    mkdir_p(join(dir, "a/b"))
    _write(join(dir, "a/b/f"), "x")
    symlink(outside, join(dir, "a/out"))
    var found = walk(dir, _ids(dir))
    assert_equal(len(found), 4)
    assert_equal(found[0].path, "/a")
    assert_true(found[0].meta.kind == Kind.DIR)
    assert_equal(found[1].path, "/a/b")
    assert_true(found[1].meta.kind == Kind.DIR)
    assert_equal(found[2].path, "/a/b/f")
    assert_true(found[2].meta.kind == Kind.FILE)
    assert_equal(found[3].path, "/a/out")
    assert_true(found[3].meta.kind == Kind.LINK)


# Proves the walk of a directory that is not there is an error. Catches an empty listing for a
# missing directory.
def test_walk_of_a_missing_directory_is_an_error() raises:
    var dir = _dir("walkmissing")
    var failed = False
    try:
        _ = walk(join(dir, "none"), _ids(dir))
    except e:
        failed = e.kind == IoError.NOT_FOUND
    assert_true(failed)


# Proves a path outside the walked directory, and a path whose component is `..`, are refused
# with the Rust text, and a path below the directory is its logical path. Catches an entry
# listed under a name that does not stand for it.
def test_logical_refuses_a_path_outside_the_directory_and_a_non_plain_component() raises:
    var outside = String()
    try:
        _ = logical("/a/b", "/c/d")
    except e:
        outside = String(e)
    assert_equal(outside, "an entry outside the walked directory")
    var dots = String()
    try:
        _ = logical("/a", "/a/../b")
    except e:
        dots = String(e)
    assert_equal(dots, "an entry name that is not a plain name")
    assert_equal(logical("/a", "/a/b/c"), "/b/c")


# Proves the digest of a regular file is its SHA-256 in lower-case hex. Catches a digest in
# upper case or of another hash.
def test_file_digest_hashes_a_regular_file_in_lower_case_hex() raises:
    var dir = _dir("digest")
    _write(join(dir, "f"), "abc")
    assert_equal(
        file_digest(join(dir, "f")).value(),
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
    )


# Proves a file larger than the buffer (64 KiB) is hashed whole, one of exactly the buffer and the
# empty file too. Catches a digest of the first buffer only.
def test_file_digest_reads_a_file_larger_than_its_buffer() raises:
    var dir = _dir("digestbig")
    for size in [64 * 1024 * 2 + 5, 64 * 1024, 0]:
        var bytes = List[UInt8]()
        for _ in range(size):
            bytes.append(UInt8(ord("a")))
        write_atomic(dir, "big" + String(size), Span(bytes))
        var want = hex_lower_array_32(sha256(Span(bytes)))
        assert_equal(file_digest(join(dir, "big" + String(size))).value(), want)


# Proves a link, a directory and a path with nothing are no regular file, so no digest. Catches
# a link or a directory hashed as if it were the file it stands for.
def test_file_digest_is_none_for_a_directory_a_link_and_nothing() raises:
    var dir = _dir("digestnone")
    _write(join(dir, "f"), "abc")
    symlink("f", join(dir, "l"))
    mkdir(join(dir, "d"))
    assert_false(Bool(file_digest(join(dir, "d"))))
    assert_false(Bool(file_digest(join(dir, "l"))))
    assert_false(Bool(file_digest(join(dir, "none"))))


# Proves the digest of a path below a file is an error. Catches an error read as "no file".
def test_file_digest_through_a_file_is_an_error() raises:
    var dir = _dir("digesterr")
    _write(join(dir, "f"), "abc")
    var failed = False
    try:
        _ = file_digest(join(dir, "f/below"))
    except e:
        failed = True
    assert_true(failed)


# Proves `link_target` answers the text of a link as written, nothing for a file or a missing
# path, and an error below a file. Catches a link resolved instead of read.
def test_link_target_gives_the_text_of_a_link_and_none_for_anything_else() raises:
    var dir = _dir("target")
    _write(join(dir, "f"), "x")
    symlink("../elsewhere", join(dir, "l"))
    assert_equal(link_target(join(dir, "l")).value(), "../elsewhere")
    assert_false(Bool(link_target(join(dir, "f"))))
    assert_false(Bool(link_target(join(dir, "none"))))
    var failed = False
    try:
        _ = link_target(join(dir, "f/below"))
    except e:
        failed = True
    assert_true(failed)


# Proves `remove_tree` deletes a sealed tree: directories at 0555 are made writable first.
# Catches a delete that stops at a read-only directory, which every sealed version is.
def test_remove_tree_deletes_a_sealed_tree() raises:
    var dir = _dir("tree")
    var tree = join(dir, "tree")
    mkdir_p(join(tree, "a/b"))
    _write(join(tree, "a/b/f"), "x")
    _write(join(tree, "top"), "y")
    chmod(join(tree, "a/b"), 0o555)
    chmod(join(tree, "a"), 0o555)
    chmod(tree, 0o555)
    remove_tree(tree)
    assert_false(_exists(tree))


# Proves a path that is not there is done already and a file is deleted. Catches an error for
# nothing to remove.
def test_remove_tree_of_a_missing_path_is_done_and_of_a_file_deletes_it() raises:
    var dir = _dir("treefile")
    remove_tree(join(dir, "none"))
    _write(join(dir, "f"), "x")
    remove_tree(join(dir, "f"))
    assert_false(_exists(join(dir, "f")))


# Proves a path below a file is an error of `remove_tree`. Catches an error swallowed as
# "nothing there".
def test_remove_tree_through_a_file_is_an_error() raises:
    var dir = _dir("treeerr")
    _write(join(dir, "f"), "x")
    var failed = False
    try:
        remove_tree(join(dir, "f/below"))
    except e:
        failed = True
    assert_true(failed)


# Proves a link in the tree is deleted and its target is not. Catches a link followed, so its
# target's files are deleted.
def test_remove_tree_deletes_a_link_and_not_its_target() raises:
    var dir = _dir("treelink")
    var outside = _dir("treeout")
    _write(join(outside, "keep"), "k")
    mkdir(join(dir, "t"))
    symlink(outside, join(dir, "t/l"))
    remove_tree(join(dir, "t"))
    assert_true(_exists(join(outside, "keep")))
    assert_false(_exists(join(dir, "t")))


# New in the Mojo port. Proves `meta_of` reads a path by its real path, and answers nothing for
# a missing one, and that a fifo is the kind `Other`. Catches a fifo taken for a file.
def test_meta_of_reads_a_real_path_and_a_fifo_is_other() raises:
    var dir = _dir("metaof")
    var ids = _ids(dir)
    mkfifo(join(dir, "pipe"), 0o644)
    assert_true(meta_of(join(dir, "pipe"), ids).value().kind == Kind.OTHER)
    assert_false(Bool(meta_of(join(dir, "none"), ids)))


# New in the Mojo port. Proves the walk of an empty directory lists nothing, and a fifo below it
# is listed as `Other`. Catches a walk that lists the directory itself.
def test_walk_of_an_empty_directory_is_empty_and_lists_a_fifo_as_other() raises:
    var dir = _dir("walkempty")
    assert_equal(len(walk(dir, _ids(dir))), 0)
    mkfifo(join(dir, "pipe"), 0o644)
    var found = walk(dir, _ids(dir))
    assert_equal(len(found), 1)
    assert_equal(found[0].path, "/pipe")
    assert_true(found[0].meta.kind == Kind.OTHER)


# New in the Mojo port. Proves `parents` of a path with a trailing slash is the same as without.
# Catches an empty name listed as a directory.
def test_parents_of_a_path_with_a_trailing_slash() raises:
    var found = parents("/a/b/")
    assert_equal(len(found), 1)
    assert_equal(found[0], "/a")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
