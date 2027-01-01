# =============================================================================
# test_sys.mojo -- the package's file layer: the `io::Error`, whole-file reads
# and durable writes, names, links and directories.
# =============================================================================
#
# New in the Mojo port: Rust's `std::fs` is its standard library, so the Rust
# crate has no tests of it; the crate's own tests exercise these calls through
# the record, the layout and the self-update. Here each function of `_sys` is held
# to the Rust call it stands for, over a scratch directory of the test.
# =============================================================================

from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind
from runtime_paths import test_tmpdir
from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import (
    IoError,
    _fchmod,
    _from_text,
    _fsync,
    _rmdir,
    _write_all,
    _split,
    chmod,
    copy_new_file,
    fstat_fd,
    fsync_dir,
    geteuid,
    join,
    list_names,
    lstat,
    mkdir,
    mkdir_p,
    read_file,
    read_text,
    readlink,
    remove_tree,
    rename,
    sleep_micros,
    sleep_secs,
    stat_follow,
    symlink,
    unlink,
    unlink_if_there,
    write_atomic,
    write_private,
)



def _os(linux: Int, macos: Int) -> Int:
    """The operating-system error number on this platform: `linux` there, `macos` on a Mac (removing a directory with `unlink`
    is EISDIR on Linux and EPERM on a Mac; a directory that is not empty is ENOTEMPTY, 39 and 66)."""
    comptime if CompilationTarget.is_macos():
        return macos
    else:
        return linux

def _scratch(name: String) raises -> String:
    """A new empty directory of the test, `name` below the test run's scratch directory."""
    var dir = join(test_tmpdir(), "sys_" + name)
    remove_tree(dir)
    mkdir_p(dir)
    return dir^


def _put(path: String, text: String) raises:
    """Writes the fixture `path` with `text`."""
    with open(path, "w") as f:
        f.write(text)


def _got(path: String) raises -> String:
    """The text of `path`, read as the test's own check does."""
    with open(path, "r") as f:
        return f.read()


def _mode(path: String) raises -> Int:
    """The permission bits of `path`."""
    var found = lstat(path)
    if not found:
        raise Error("taken: nothing at " + path)
    return found.value().mode


# Proves an operating-system error reads as Rust's `io::Error`: the text of the
# errno and `(os error N)`, the errno kept, and the kind Rust gives it (missing,
# denied by permission or by owner, taken, invalid input, not or is a
# directory), `Other` for the rest; an error of the package's own writes the
# text it was given, with errno 0. Catches a message in komira's `(errno N)`
# spelling, a kind that is not the Rust one, and errors that compare equal
# across kinds.
def test_an_io_error_is_the_rust_io_error() raises:
    var missing = IoError.os(2)
    assert_equal(missing.errno, 2)
    assert_equal(missing.kind, IoError.NOT_FOUND)
    assert_equal(String(missing), "No such file or directory (os error 2)")
    assert_equal(IoError.os(13).kind, IoError.PERMISSION_DENIED)
    assert_equal(IoError.os(1).kind, IoError.PERMISSION_DENIED)
    assert_equal(IoError.os(17).kind, IoError.ALREADY_EXISTS)
    assert_equal(IoError.os(22).kind, IoError.INVALID_INPUT)
    assert_equal(IoError.os(20).kind, IoError.NOT_A_DIRECTORY)
    assert_equal(IoError.os(21).kind, IoError.IS_A_DIRECTORY)
    assert_equal(IoError.os(5).kind, IoError.OTHER)
    var own = IoError.own(IoError.INVALID_FILENAME, "a version that is a link")
    assert_equal(own.errno, 0)
    assert_equal(own.kind, IoError.INVALID_FILENAME)
    assert_equal(String(own), "a version that is a link")
    var other = IoError.other("failure")
    assert_equal(other.kind, IoError.OTHER)
    assert_equal(String(other), "failure")
    assert_true(IoError.os(2) == missing)
    assert_false(IoError.os(2) != missing)
    assert_true(IoError.os(13) != missing)
    assert_true(IoError.other("failure") != IoError.own(IoError.INVALID_DATA, "failure"))


# Proves the errno is read back from komira's text where it ends `(errno N)`:
# `lstat('x'): ENOENT (errno 2)` is the Rust not-found error; a text that is not
# so spelled (no closing bracket, no digits, a different word before them, too
# short) is an error of the package's own, with that text. Catches an errno
# read from a text that only looks like one, and a failure with no errno
# reported as a system error.
def test_an_errno_is_read_back_from_komiras_text() raises:
    assert_equal(_from_text("lstat('x'): ENOENT (errno 2)"), IoError.os(2))
    assert_equal(_from_text("list_dir('x'): EACCES (errno 13)").kind, IoError.PERMISSION_DENIED)
    assert_equal(_from_text("x (errno 40"), IoError.other("x (errno 40"))
    assert_equal(_from_text("x (errno )"), IoError.other("x (errno )"))
    assert_equal(_from_text("x (errnx 2)"), IoError.other("x (errnx 2)"))
    assert_equal(_from_text("(errno 2)"), IoError.os(2))
    assert_equal(_from_text("2)"), IoError.other("2)"))
    assert_equal(_from_text("write failed"), IoError.other("write failed"))
    assert_equal(String(_from_text("a (errno 17)")), "File exists (os error 17)")


# Proves a path splits into its directory and its last part as Rust's `parent`
# and `file_name` do: `a/b/c` is `a/b` and `c`, `/c` is `/` and `c`, `c` is `.`
# and `c`; and join adds a slash unless the directory has one. Catches a
# temporary file named in the wrong directory.
def test_a_path_splits_and_joins() raises:
    var nested = _split("a/b/c")
    assert_equal(nested[0], "a/b")
    assert_equal(nested[1], "c")
    var rooted = _split("/c")
    assert_equal(rooted[0], "/")
    assert_equal(rooted[1], "c")
    var bare = _split("c")
    assert_equal(bare[0], ".")
    assert_equal(bare[1], "c")
    assert_equal(join("a", "b"), "a/b")
    assert_equal(join("a/", "b"), "a/b")


# Proves a file reads whole, whatever its size (one longer than a read of 64
# KiB included) and whatever its bytes, and that a missing file is NotFound, a
# directory is the Is-a-directory error, and read_text refuses a file that is
# not UTF-8 with InvalidData as `read_to_string` does. Catches a read that stops
# at the first chunk, changes bytes, or reports a missing file as another error.
def test_a_file_reads_whole_and_what_cannot_be_read_says_why() raises:
    var dir = _scratch("read")
    var long = String()
    for i in range(20000):
        long += String(i) + "\n"
    _put(join(dir, "long"), long)
    var bytes = read_file(join(dir, "long"))
    assert_true(len(bytes) > 65536)
    assert_equal(len(bytes), long.byte_length())
    assert_equal(read_text(join(dir, "long")), long)

    var raw: List[UInt8] = [UInt8(0xFF), UInt8(0x00), UInt8(0x0A)]
    write_atomic(dir, "binary", Span(raw))
    var binary = read_file(join(dir, "binary"))
    assert_equal(len(binary), 3)
    assert_equal(Int(binary[0]), 0xFF)
    assert_equal(Int(binary[1]), 0)

    var invalid = IoError.other("not taken")
    var failed = False
    try:
        _ = read_text(join(dir, "binary"))
    except e:
        failed = True
        invalid = e.copy()
    assert_true(failed)
    assert_equal(invalid.kind, IoError.INVALID_DATA)
    assert_equal(String(invalid), "stream did not contain valid UTF-8")

    var absent = IoError.other("not taken")
    failed = False
    try:
        _ = read_file(join(dir, "nothing"))
    except e:
        failed = True
        absent = e.copy()
    assert_true(failed)
    assert_equal(absent, IoError.os(2))

    var directory = IoError.other("not taken")
    failed = False
    try:
        _ = read_file(dir)
    except e:
        failed = True
        directory = e.copy()
    assert_true(failed)
    assert_equal(directory, IoError.os(21))


# Proves write_atomic leaves the new bytes at `<dir>/<name>`, replaces what was
# there, leaves no `<name>.tmp`, takes the default mode (so not owner-only at a
# usual umask: the owner can read and write it), and says NotFound when the
# directory is not there. Catches a write that leaves its temporary file, does
# not replace, or makes the record private.
def test_write_atomic_replaces_the_file_and_leaves_no_temporary() raises:
    var dir = _scratch("atomic")
    write_atomic(dir, "record", "one".as_bytes())
    assert_equal(_got(join(dir, "record")), "one")
    write_atomic(dir, "record", "two, longer".as_bytes())
    assert_equal(_got(join(dir, "record")), "two, longer")
    write_atomic(dir, "record", "".as_bytes())
    assert_equal(_got(join(dir, "record")), "")
    var names = list_names(dir)
    assert_equal(len(names), 1)
    assert_equal(names[0], "record")
    assert_equal(_mode(join(dir, "record")) & 0o600, 0o600)

    var absent = IoError.other("not taken")
    var failed = False
    try:
        write_atomic(join(dir, "missing"), "record", "x".as_bytes())
    except e:
        failed = True
        absent = e.copy()
    assert_true(failed)
    assert_equal(absent, IoError.os(2))


# Proves write_private makes the file owner-only: mode 0600 whatever the
# temporary file a crash left had (here a 0644 `<name>.tmp` with other text),
# the bytes replace the old ones, no temporary is left; and a missing directory
# is NotFound. Catches a private file left readable by others, and a leftover
# temporary that is not made private again.
def test_write_private_makes_the_file_owner_only() raises:
    var dir = _scratch("private")
    _put(join(dir, "bad-versions.tmp"), "stale")
    chmod(join(dir, "bad-versions.tmp"), 0o644)
    _put(join(dir, "bad-versions"), "old")
    write_private(join(dir, "bad-versions"), "new".as_bytes())
    assert_equal(_got(join(dir, "bad-versions")), "new")
    assert_equal(_mode(join(dir, "bad-versions")), 0o600)
    assert_equal(len(list_names(dir)), 1)

    var absent = IoError.other("not taken")
    var failed = False
    try:
        write_private(join(dir, "missing/file"), "x".as_bytes())
    except e:
        failed = True
        absent = e.copy()
    assert_true(failed)
    assert_equal(absent, IoError.os(2))


# Proves lstat says what is at a path and does not follow a link: a file, a
# directory and a link to the directory are each their own kind, a missing path
# is none, and the link's size is the length of its target. Catches a stat that
# follows the link, and a missing path raised as an error.
def test_lstat_describes_a_path_and_does_not_follow_a_link() raises:
    var dir = _scratch("lstat")
    _put(join(dir, "file"), "abc")
    mkdir(join(dir, "sub"))
    symlink("sub", join(dir, "link"))
    var file = lstat(join(dir, "file"))
    assert_true(Bool(file))
    assert_true(file.value().kind == FileKind.REGULAR)
    assert_equal(file.value().size, 3)
    assert_equal(file.value().uid, geteuid())
    assert_true(lstat(join(dir, "sub")).value().kind == FileKind.DIRECTORY)
    var link = lstat(join(dir, "link"))
    assert_true(link.value().kind == FileKind.SYMLINK)
    assert_equal(link.value().size, 3)
    assert_false(Bool(lstat(join(dir, "nothing"))))
    var through = IoError.other("not taken")
    var failed = False
    try:
        _ = lstat(join(dir, "file/below"))
    except e:
        failed = True
        through = e.copy()
    assert_true(failed)
    assert_equal(through, IoError.os(20))


# Proves stat_follow says what a path leads to: a file, a directory and a link to each are the kind of what they lead to (the link's
# size is not the target's name length), a missing path and a link to nothing are none, a file nobody may read is described, and
# a name below a file is an error. Catches a stat that describes the link itself, a missing path raised as an error, and a file
# that cannot be read refused.
def test_stat_follow_describes_what_a_path_leads_to() raises:
    var dir = _scratch("stat_follow")
    _put(join(dir, "file"), "abc")
    mkdir(join(dir, "sub"))
    symlink("file", join(dir, "to_file"))
    symlink("sub", join(dir, "to_dir"))
    symlink("nothing", join(dir, "dangling"))
    var file = stat_follow(join(dir, "file"))
    assert_true(file.value().kind == FileKind.REGULAR)
    assert_equal(file.value().size, 3)
    var via = stat_follow(join(dir, "to_file"))
    assert_true(via.value().kind == FileKind.REGULAR)
    assert_equal(via.value().size, 3)
    assert_true(stat_follow(join(dir, "sub")).value().kind == FileKind.DIRECTORY)
    assert_true(stat_follow(join(dir, "to_dir")).value().kind == FileKind.DIRECTORY)
    assert_false(Bool(stat_follow(join(dir, "nothing"))))
    assert_false(Bool(stat_follow(join(dir, "dangling"))))
    chmod(join(dir, "file"), 0o000)
    assert_true(stat_follow(join(dir, "file")).value().kind == FileKind.REGULAR)
    chmod(join(dir, "file"), 0o644)
    var failed = False
    try:
        _ = stat_follow(join(dir, "file/below"))
    except e:
        failed = True
        assert_equal(e, IoError.os(20))
    assert_true(failed)


# Proves stat_follow describes what a link leads to when nobody may read it: a link, and a link to a link, to a file of mode 000 are
# a regular file of its size, as `fs::metadata` says. Catches a follow that opens the target (which a Mac needs a right for) and so
# refuses it. Skipped, with its reason printed, for root, whom mode 000 does not refuse.
def test_stat_follow_describes_a_link_to_a_file_nobody_may_read() raises:
    if geteuid() == 0:
        print("skipped: a link to a file nobody may read: root may read a file of mode 000, so nothing is refused")
        return
    var dir = _scratch("stat_follow_unreadable")
    _put(join(dir, "file"), "abc")
    symlink("file", join(dir, "to_file"))
    symlink("to_file", join(dir, "to_link"))
    chmod(join(dir, "file"), 0o000)
    var via = stat_follow(join(dir, "to_file"))
    assert_true(via.value().kind == FileKind.REGULAR)
    assert_equal(via.value().size, 3)
    var twice = stat_follow(join(dir, "to_link"))
    assert_true(twice.value().kind == FileKind.REGULAR)
    assert_equal(twice.value().size, 3)
    chmod(join(dir, "file"), 0o644)


# Proves a link is made with the target as given and read back as stored (a
# target that is not there is fine), that a name that is taken is AlreadyExists,
# and that reading a file that is no link is InvalidInput and a missing one
# NotFound. Catches a target rewritten or resolved, and a read of a non-link that
# succeeds.
def test_a_link_is_made_and_read_as_stored() raises:
    var dir = _scratch("link")
    symlink("versions/1.0.0", join(dir, "current"))
    assert_equal(readlink(join(dir, "current")), "versions/1.0.0")
    var taken = IoError.other("not taken")
    var failed = False
    try:
        symlink("elsewhere", join(dir, "current"))
    except e:
        failed = True
        taken = e.copy()
    assert_true(failed)
    assert_equal(taken, IoError.os(17))
    _put(join(dir, "file"), "x")
    var plain = IoError.other("not taken")
    failed = False
    try:
        _ = readlink(join(dir, "file"))
    except e:
        failed = True
        plain = e.copy()
    assert_true(failed)
    assert_equal(plain, IoError.os(22))
    var absent = IoError.other("not taken")
    failed = False
    try:
        _ = readlink(join(dir, "nothing"))
    except e:
        failed = True
        absent = e.copy()
    assert_true(failed)
    assert_equal(absent, IoError.os(2))


# Proves rename moves a file over another (the target's bytes are gone, the
# source name too) and a missing source is NotFound. Catches a rename that
# refuses to replace.
def test_rename_replaces_the_target() raises:
    var dir = _scratch("rename")
    _put(join(dir, "a"), "from")
    _put(join(dir, "b"), "to")
    rename(join(dir, "a"), join(dir, "b"))
    assert_equal(_got(join(dir, "b")), "from")
    assert_false(Bool(lstat(join(dir, "a"))))
    var absent = IoError.other("not taken")
    var failed = False
    try:
        rename(join(dir, "a"), join(dir, "c"))
    except e:
        failed = True
        absent = e.copy()
    assert_true(failed)
    assert_equal(absent, IoError.os(2))


# Proves unlink removes a file and a link without following it, a missing name is
# NotFound, unlink_if_there says whether it removed anything and leaves a
# missing name alone, and both refuse a directory. Catches a link's target
# removed instead of the link, and a missing name that stops a cleanup.
def test_unlink_removes_the_name_and_unlink_if_there_forgives_a_missing_one() raises:
    var dir = _scratch("unlink")
    _put(join(dir, "file"), "x")
    symlink("file", join(dir, "link"))
    unlink(join(dir, "link"))
    assert_true(Bool(lstat(join(dir, "file"))))
    assert_false(Bool(lstat(join(dir, "link"))))
    assert_true(unlink_if_there(join(dir, "file")))
    assert_false(unlink_if_there(join(dir, "file")))
    var absent = IoError.other("not taken")
    var failed = False
    try:
        unlink(join(dir, "file"))
    except e:
        failed = True
        absent = e.copy()
    assert_true(failed)
    assert_equal(absent, IoError.os(2))
    mkdir(join(dir, "sub"))
    var directory = IoError.other("not taken")
    failed = False
    try:
        _ = unlink_if_there(join(dir, "sub"))
    except e:
        failed = True
        directory = e.copy()
    assert_true(failed)
    assert_equal(directory, IoError.os(_os(21, 1)))


# Proves mkdir makes a directory whose parent is there and refuses one that
# exists (AlreadyExists, a file there as well) or whose parent is not
# (NotFound). Catches a mkdir that takes an existing name as made.
def test_mkdir_makes_one_directory_and_refuses_what_is_there() raises:
    var dir = _scratch("mkdir")
    mkdir(join(dir, "one"))
    assert_true(lstat(join(dir, "one")).value().kind == FileKind.DIRECTORY)
    var again = IoError.other("not taken")
    var failed = False
    try:
        mkdir(join(dir, "one"))
    except e:
        failed = True
        again = e.copy()
    assert_true(failed)
    assert_equal(again, IoError.os(17))
    var orphan = IoError.other("not taken")
    failed = False
    try:
        mkdir(join(dir, "no/parent"))
    except e:
        failed = True
        orphan = e.copy()
    assert_true(failed)
    assert_equal(orphan, IoError.os(2))


# Proves mkdir_p makes a directory and the missing ones above it, takes one that
# is there (a link to a directory too) as done, and refuses a path through a
# file (AlreadyExists, as `create_dir_all` says it). Catches a create_dir_all that fails on what exists or goes through a file.
def test_mkdir_p_makes_the_missing_parents() raises:
    var dir = _scratch("mkdir_p")
    mkdir_p(join(dir, "a/b/c"))
    assert_true(lstat(join(dir, "a/b/c")).value().kind == FileKind.DIRECTORY)
    mkdir_p(join(dir, "a/b/c"))
    symlink("a", join(dir, "alias"))
    mkdir_p(join(dir, "alias"))
    mkdir_p(join(dir, "alias/b/d"))
    assert_true(Bool(lstat(join(dir, "a/b/d"))))
    _put(join(dir, "file"), "x")
    var through = IoError.other("not taken")
    var failed = False
    try:
        mkdir_p(join(dir, "file/below"))
    except e:
        failed = True
        through = e.copy()
    assert_true(failed)
    assert_equal(through, IoError.os(17))
    var taken = IoError.other("not taken")
    failed = False
    try:
        mkdir_p(join(dir, "file"))
    except e:
        failed = True
        taken = e.copy()
    assert_true(failed)
    assert_equal(taken, IoError.os(17))


# Proves chmod sets exactly the bits given, whatever the umask, follows a link to
# the file, and says NotFound for a missing path. Catches a mode narrowed by the
# umask and a link changed instead of its target.
def test_chmod_sets_exactly_the_mode() raises:
    var dir = _scratch("chmod")
    _put(join(dir, "file"), "x")
    chmod(join(dir, "file"), 0o640)
    assert_equal(_mode(join(dir, "file")), 0o640)
    chmod(join(dir, "file"), 0o755)
    assert_equal(_mode(join(dir, "file")), 0o755)
    symlink("file", join(dir, "link"))
    chmod(join(dir, "link"), 0o600)
    assert_equal(_mode(join(dir, "file")), 0o600)
    var absent = IoError.other("not taken")
    var failed = False
    try:
        chmod(join(dir, "nothing"), 0o600)
    except e:
        failed = True
        absent = e.copy()
    assert_true(failed)
    assert_equal(absent, IoError.os(2))


# Proves list_names gives the names of a directory in byte order (so `B` before
# `a`, a name that is a prefix first), the dot entries left out, a link listed as
# itself, and fails with NotFound for a missing directory and NotADirectory for a
# file. Catches an order that is the directory's own.
def test_list_names_are_in_byte_order() raises:
    var dir = _scratch("list")
    for name in ["c", "a", "B", "ab", "a.tmp", ".hidden"]:
        _put(join(dir, name), "x")
    symlink("a", join(dir, "current"))
    var names = list_names(dir)
    var want: List[String] = [".hidden", "B", "a", "a.tmp", "ab", "c", "current"]
    assert_equal(len(names), len(want))
    for i in range(len(want)):
        assert_equal(names[i], want[i])
    var absent = IoError.other("not taken")
    var failed = False
    try:
        _ = list_names(join(dir, "nothing"))
    except e:
        failed = True
        absent = e.copy()
    assert_true(failed)
    assert_equal(absent, IoError.os(2))
    var file = IoError.other("not taken")
    failed = False
    try:
        _ = list_names(join(dir, "c"))
    except e:
        failed = True
        file = e.copy()
    assert_true(failed)
    assert_equal(file, IoError.os(20))


# Proves remove_tree removes a tree whatever is in it: files, links (the link is
# removed, its target outside the tree is not), a directory made read-only
# (0555) and its contents, and nothing there is fine. Catches a tree that
# cannot be emptied because a directory is read-only, a link followed out of the
# tree, and a missing path reported.
def test_remove_tree_removes_everything_below_and_follows_no_link() raises:
    var dir = _scratch("remove")
    mkdir_p(join(dir, "outside"))
    _put(join(dir, "outside/keep"), "kept")
    mkdir_p(join(dir, "tree/a/b"))
    _put(join(dir, "tree/a/b/file"), "x")
    _put(join(dir, "tree/top"), "x")
    symlink("../../outside", join(dir, "tree/a/link"))
    symlink("nothing", join(dir, "tree/dangling"))
    chmod(join(dir, "tree/a/b"), 0o555)
    chmod(join(dir, "tree/a"), 0o555)
    remove_tree(join(dir, "tree"))
    assert_false(Bool(lstat(join(dir, "tree"))))
    assert_equal(_got(join(dir, "outside/keep")), "kept")
    remove_tree(join(dir, "tree"))
    remove_tree(join(dir, "outside/keep"))
    assert_false(Bool(lstat(join(dir, "outside/keep"))))
    remove_tree(join(dir, "no/such/path"))


# Proves fsync_dir flushes a directory and says NotFound for one that is not
# there. Catches a flush that opens the wrong thing.
def test_fsync_dir_flushes_a_directory() raises:
    var dir = _scratch("fsync")
    fsync_dir(dir)
    var absent = IoError.other("not taken")
    var failed = False
    try:
        fsync_dir(join(dir, "nothing"))
    except e:
        failed = True
        absent = e.copy()
    assert_true(failed)
    assert_equal(absent, IoError.os(2))


# Proves copy_new_file copies a file longer than one read to a new file with
# exactly the mode asked for (0755 whatever the umask), refuses a destination
# that exists (AlreadyExists, the old bytes kept), and says NotFound for a missing
# source and the Is-a-directory error for a source that is a directory. Catches a
# copy that stops after one chunk, takes the umask's mode, or replaces a file.
def test_copy_new_file_copies_at_the_mode() raises:
    var dir = _scratch("copy")
    var long = String()
    for i in range(20000):
        long += String(i) + "\n"
    _put(join(dir, "src"), long)
    copy_new_file(join(dir, "src"), join(dir, "dst"), 0o755)
    assert_equal(_got(join(dir, "dst")), long)
    assert_equal(_mode(join(dir, "dst")), 0o755)
    var taken = IoError.other("not taken")
    var failed = False
    try:
        copy_new_file(join(dir, "src"), join(dir, "dst"), 0o755)
    except e:
        failed = True
        taken = e.copy()
    assert_true(failed)
    assert_equal(taken, IoError.os(17))
    assert_equal(_got(join(dir, "dst")), long)
    var absent = IoError.other("not taken")
    failed = False
    try:
        copy_new_file(join(dir, "nothing"), join(dir, "dst2"), 0o644)
    except e:
        failed = True
        absent = e.copy()
    assert_true(failed)
    assert_equal(absent, IoError.os(2))
    var directory = IoError.other("not taken")
    failed = False
    try:
        copy_new_file(dir, join(dir, "dst3"), 0o644)
    except e:
        failed = True
        directory = e.copy()
    assert_true(failed)
    assert_equal(directory, IoError.os(21))


# Proves the effective user id is the owner of what this process makes. Catches
# an id read from the wrong call.
def test_geteuid_owns_what_the_process_makes() raises:
    var dir = _scratch("euid")
    _put(join(dir, "file"), "x")
    assert_equal(lstat(join(dir, "file")).value().uid, geteuid())


# Proves a sleep of no time and one of a microsecond return. Catches a sleep that
# does not end. (No elapsed time is asserted.)
def test_a_sleep_of_no_time_returns() raises:
    sleep_secs(0)
    sleep_micros(1)


def _failure_of_bad_descriptor_call(which: Int) raises -> IoError:
    """The error of call number `which` on the descriptor -1, which no process has open; raises when the call succeeds."""
    var bad = OwnedFd(Int32(-1))
    var data = List[UInt8]()
    data.append(UInt8(65))
    try:
        if which == 0:
            _fsync(bad)
        elif which == 1:
            _write_all(bad, Span(data), "/the/file")
        elif which == 2:
            _fchmod(bad, 0o600)
        else:
            _ = fstat_fd(bad)
    except e:
        return e.copy()
    raise Error("taken: the call " + String(which) + " on a bad descriptor succeeded")


# Proves a flush, a mode change and a metadata read of a descriptor that is not open fail with EBADF (os error 9), as the
# calls of `File` do. Catches a failed call that is taken for a success.
def test_calls_on_a_descriptor_that_is_not_open_say_ebadf() raises:
    assert_equal(_failure_of_bad_descriptor_call(0), IoError.os(9))
    assert_equal(_failure_of_bad_descriptor_call(2), IoError.os(9))
    assert_equal(_failure_of_bad_descriptor_call(3), IoError.os(9))


# Proves a write to a descriptor that is not open fails with an error of the package's own, of kind Other, that names the file
# written (komira's write names no errno). Catches a failed write that is taken for a success.
def test_a_write_that_fails_names_the_file() raises:
    var got = _failure_of_bad_descriptor_call(1)
    assert_true(got.kind == IoError.OTHER)
    assert_equal(got.errno, 0)
    assert_true(String(got).find("write /the/file").or_else(-1) >= 0)


# Proves removing a directory that is not there is NotFound (os error 2) and one that holds something is ENOTEMPTY (os error
# 39, 66 on a Mac), and the directory is kept. Catches a directory removal that reports success or empties what it was not asked to.
def test_rmdir_refuses_a_missing_or_a_full_directory() raises:
    var dir = _scratch("rmdir")
    var absent = IoError.other("not taken")
    var failed = False
    try:
        _rmdir(join(dir, "none"))
    except e:
        failed = True
        absent = e.copy()
    assert_true(failed)
    assert_equal(absent, IoError.os(2))
    mkdir(join(dir, "full"))
    _put(join(dir, "full/file"), "x")
    var full = IoError.other("not taken")
    failed = False
    try:
        _rmdir(join(dir, "full"))
    except e:
        failed = True
        full = e.copy()
    assert_true(failed)
    assert_equal(full, IoError.os(_os(39, 66)))
    assert_equal(_got(join(dir, "full/file")), "x")
    mkdir(join(dir, "empty"))
    _rmdir(join(dir, "empty"))
    assert_false(Bool(lstat(join(dir, "empty"))))


# Proves `mkdir_p` of a path below a file fails with AlreadyExists (os error 17) for the file standing where a directory is
# wanted, and of a path that is already a directory returns. Catches a path made over a file.
def test_mkdir_p_below_a_file_is_refused() raises:
    var dir = _scratch("mkdir_p_file")
    _put(join(dir, "file"), "x")
    var got = IoError.other("not taken")
    var failed = False
    try:
        mkdir_p(join(dir, "file/sub"))
    except e:
        failed = True
        got = e.copy()
    assert_true(failed)
    assert_equal(got, IoError.os(17))
    mkdir_p(dir)
    assert_equal(_got(join(dir, "file")), "x")


# Proves `remove_tree` of a path that cannot be looked at (a name below a file: ENOTDIR) leaves everything as it is and
# succeeds, as the Rust's `remove_tree` does. Catches a removal that fails on, or deletes around, a path it cannot read.
def test_remove_tree_leaves_alone_what_cannot_be_looked_at() raises:
    var dir = _scratch("remove_unreadable")
    _put(join(dir, "file"), "x")
    remove_tree(join(dir, "file/below"))
    assert_equal(_got(join(dir, "file")), "x")


# Proves a sleep of one second returns. Catches a sleep that does not end. (No elapsed time is asserted.)
def test_a_sleep_of_a_second_returns() raises:
    sleep_secs(1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
