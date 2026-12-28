# =============================================================================
# test_sys.mojo -- the package's file layer (`_sys`): the Rust `io::Error` it raises, UTF-8 reading, the removal of trees,
# directories, FIFOs and the lock calls.
# =============================================================================
#
# New in the Mojo port: the Rust crate stands on `std::fs`, `libc` and `rustix`, which nothing tests there; this package
# writes the layer itself over komira's `libc`, so what it adds is held here. No fixture file is read.
# =============================================================================

from libc.owned_fd import OwnedFd
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_placed._sys import (
    IoError,
    _from_text,
    chmod,
    dup_fd,
    fsync_path,
    join,
    list_names,
    lstat,
    mkdir,
    mkdir_p,
    mkfifo,
    open_lock,
    read_file,
    read_text,
    readlink,
    remove_tree,
    rmdir,
    symlink,
    try_lock,
    umask,
    unlink,
    unlock,
    write_nofollow,
)
from hostkeeper_placed.rig import bytes_of, expect_list, lines, put, scratch, there


def _bytes(*values: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _text_err(path: String) -> Optional[IoError]:
    try:
        _ = read_text(path)
    except e:
        return Optional[IoError](e.copy())
    return None


def test_an_io_error_has_its_kind_errno_and_rust_text() raises:
    """Proves an operating-system error carries its number, the `ErrorKind` Rust gives it and its text ends `(os error <n>)`,
    an error of the package's own has no number and writes its message, and errors are equal when all three parts are. Catches
    a kind read from the wrong number, and a text without the number."""
    var kinds = lines("2", "13", "1", "17", "22", "20", "21", "5")
    var want = List[Int]()
    want.append(IoError.NOT_FOUND)
    want.append(IoError.PERMISSION_DENIED)
    want.append(IoError.PERMISSION_DENIED)
    want.append(IoError.ALREADY_EXISTS)
    want.append(IoError.INVALID_INPUT)
    want.append(IoError.NOT_A_DIRECTORY)
    want.append(IoError.IS_A_DIRECTORY)
    want.append(IoError.OTHER)
    var codes = List[Int]()
    codes.append(2)
    codes.append(13)
    codes.append(1)
    codes.append(17)
    codes.append(22)
    codes.append(20)
    codes.append(21)
    codes.append(5)
    for i in range(len(codes)):
        var error = IoError.os(codes[i])
        assert_equal(error.errno, codes[i], kinds[i])
        assert_equal(error.kind, want[i], kinds[i])
        assert_true(String(error).endswith("(os error " + String(codes[i]) + ")"), String(error))

    var own = IoError.own(IoError.INVALID_DATA, "stream did not contain valid UTF-8")
    assert_equal(own.errno, 0)
    assert_equal(String(own), "stream did not contain valid UTF-8")
    assert_equal(String(IoError.other("disk full")), "disk full")
    assert_equal(IoError.other("x").kind, IoError.OTHER)
    assert_true(IoError.other("x") == IoError.other("x"))
    assert_true(IoError.other("x") != IoError.other("y"))
    assert_true(IoError.os(2) != IoError.os(13))


def test_a_komira_error_text_is_read_back_into_its_errno() raises:
    """Proves the text komira's path calls raise (`... (errno <n>)`) is read back as the operating-system error of that number,
    and any other text is an error of the package's own. Catches an errno lost on its way from komira's `libc`."""
    assert_true(_from_text("lstat('/x'): ENOENT (errno 2)") == IoError.os(2))
    assert_true(_from_text("openat(fd 5, 'l'): ELOOP (errno 40)") == IoError.os(40))
    assert_true(_from_text("write /x: short write") == IoError.other("write /x: short write"))
    assert_true(_from_text("(errno )") == IoError.other("(errno )"))
    assert_true(_from_text("a (errno x)") == IoError.other("a (errno x)"))
    assert_true(_from_text("") == IoError.other(""))


def test_a_file_is_read_as_text_only_when_it_is_utf8() raises:
    """Proves `read_text` reads text of one-, two-, three- and four-byte characters, and refuses with `InvalidData` a lone
    continuation byte, an overlong lead, a truncated sequence, a surrogate and a character above U+10FFFF, while `read_file`
    reads the same bytes. Catches a text that is not UTF-8 accepted, or a good one refused."""
    var dir = scratch(test_tmpdir(), "sys_utf8")
    var good = join(dir, "good")
    put(good, "a\u00e9\u20ac\U0001F600")
    assert_equal(read_text(good), "a\u00e9\u20ac\U0001F600")
    assert_equal(len(read_file(good)), 1 + 2 + 3 + 4)
    assert_equal(len(read_file(join(dir, "good"))), 10)

    var bad = List[List[UInt8]]()
    bad.append(_bytes(0x61, 0x80))
    bad.append(_bytes(0xC0, 0x80))
    bad.append(_bytes(0xC3))
    bad.append(_bytes(0xE2, 0x82))
    bad.append(_bytes(0xE0, 0x80, 0x80))
    bad.append(_bytes(0xED, 0xA0, 0x80))
    bad.append(_bytes(0xF0, 0x80, 0x80, 0x80))
    bad.append(_bytes(0xF4, 0x90, 0x80, 0x80))
    bad.append(_bytes(0xF5, 0x80, 0x80, 0x80))
    bad.append(_bytes(0xC3, 0x28))
    for i in range(len(bad)):
        var path = join(dir, "bad" + String(i))
        write_nofollow(path, Span(bad[i]))
        var failed = _text_err(path)
        assert_true(Bool(failed), String(i))
        assert_equal(failed.value().kind, IoError.INVALID_DATA, String(i))
        assert_equal(String(failed.value()), "stream did not contain valid UTF-8")
        assert_equal(len(read_file(path)), len(bad[i]))


def test_a_tree_is_removed_without_following_a_link() raises:
    """Proves `remove_tree` removes a file, a link (not what it points at), a tree with a read-only directory in it, and
    nothing at a missing path, and that removing a directory that is not empty with `rmdir` is an error naming nothing
    removed. Catches a tree left behind, and a link followed out of the tree."""
    var dir = scratch(test_tmpdir(), "sys_remove")
    put(join(dir, "file"), "x")
    remove_tree(join(dir, "file"))
    assert_false(there(join(dir, "file")))
    remove_tree(join(dir, "missing"))

    put(join(dir, "keep"), "kept")
    mkdir(join(dir, "tree"))
    mkdir(join(dir, "tree/sub"))
    put(join(dir, "tree/sub/f"), "y")
    symlink(join(dir, "keep"), join(dir, "tree/link"))
    chmod(join(dir, "tree/sub"), 0o555)
    chmod(join(dir, "tree"), 0o555)
    remove_tree(join(dir, "tree"))
    assert_false(there(join(dir, "tree")))
    assert_equal(read_text(join(dir, "keep")), "kept")

    mkdir(join(dir, "full"))
    put(join(dir, "full/f"), "z")
    var failed = False
    try:
        rmdir(join(dir, "full"))
    except:
        failed = True
    assert_true(failed)
    assert_true(there(join(dir, "full/f")))


def test_directories_and_names_are_made_and_refused_as_std_does() raises:
    """Proves `mkdir` refuses a directory that exists with `AlreadyExists`, `mkdir_p` makes the missing parents, leaves a
    directory that exists and fails below a file, `unlink` and `readlink` and `list_names` fail where `std::fs` does, and a
    link to a directory is a directory for `mkdir_p`. Catches a directory made twice without an error, and an error
    swallowed."""
    var dir = scratch(test_tmpdir(), "sys_dirs")
    mkdir(join(dir, "a"))
    var again = Optional[IoError]()
    try:
        mkdir(join(dir, "a"))
    except e:
        again = Optional[IoError](e.copy())
    assert_true(Bool(again))
    assert_equal(again.value().kind, IoError.ALREADY_EXISTS)

    mkdir_p(join(dir, "p/q/r"))
    mkdir_p(join(dir, "p/q/r"))
    assert_true(there(join(dir, "p/q/r")))
    symlink(join(dir, "p"), join(dir, "to-p"))
    mkdir_p(join(dir, "to-p"))
    mkdir_p(join(dir, "to-p/s"))
    assert_true(there(join(dir, "p/s")))

    put(join(dir, "file"), "x")
    var below = False
    try:
        mkdir_p(join(dir, "file/child"))
    except:
        below = True
    assert_true(below)

    var missing_link = Optional[IoError]()
    try:
        _ = readlink(join(dir, "file"))
    except e:
        missing_link = Optional[IoError](e.copy())
    assert_true(Bool(missing_link))
    var gone = Optional[IoError]()
    try:
        unlink(join(dir, "nothing"))
    except e:
        gone = Optional[IoError](e.copy())
    assert_equal(gone.value().kind, IoError.NOT_FOUND)
    var listed = Optional[IoError]()
    try:
        _ = list_names(join(dir, "file"))
    except e:
        listed = Optional[IoError](e.copy())
    assert_true(Bool(listed))
    expect_list(list_names(join(dir, "p")), lines("q", "s"))
    var chmodded = False
    try:
        chmod(join(dir, "nothing"), 0o755)
    except:
        chmodded = True
    assert_true(chmodded)
    var stat_err = Optional[IoError]()
    try:
        _ = lstat(join(dir, "file/child"))
    except e:
        stat_err = Optional[IoError](e.copy())
    assert_equal(stat_err.value().kind, IoError.NOT_A_DIRECTORY)
    var synced = False
    try:
        fsync_path(join(dir, "nothing"))
    except:
        synced = True
    assert_true(synced)


def test_a_fifo_is_made_once_and_the_mask_is_the_one_set() raises:
    """Proves `mkfifo` makes a named pipe, refuses a path that is taken with `AlreadyExists`, and `umask` answers the mask
    it replaced. Catches a pipe made over a file, and a mask not given back."""
    var dir = scratch(test_tmpdir(), "sys_fifo")
    mkfifo(join(dir, "pipe"), 0o644)
    assert_true(there(join(dir, "pipe")))
    var again = Optional[IoError]()
    try:
        mkfifo(join(dir, "pipe"), 0o644)
    except e:
        again = Optional[IoError](e.copy())
    assert_true(Bool(again))
    assert_equal(again.value().kind, IoError.ALREADY_EXISTS)

    var old = umask(0o027)
    assert_equal(umask(old), 0o027)


def test_a_lock_file_is_held_by_one_open_file_at_a_time() raises:
    """Proves two opens of the lock file are two holders: the first takes the lock, the second does not until the first
    unlocks, a copy of the first's descriptor keeps nothing held once the lock is released, a path that is a directory cannot be
    opened as a lock, and a descriptor that is not open is an error for the lock and for the copy. Catches a lock the
    same process takes twice, and an unlock that closes."""
    var dir = scratch(test_tmpdir(), "sys_flock")
    var first = open_lock(join(dir, "lock"))
    var second = open_lock(join(dir, "lock"))
    assert_true(try_lock(first))
    assert_false(try_lock(second))
    var copy = dup_fd(first)
    unlock(first)
    assert_true(try_lock(second))
    unlock(second)
    assert_true(try_lock(first))
    _ = copy^

    var dir_open = Optional[IoError]()
    try:
        _ = open_lock(dir)
    except e:
        dir_open = Optional[IoError](e.copy())
    assert_true(Bool(dir_open))
    assert_equal(dir_open.value().kind, IoError.IS_A_DIRECTORY)

    var closed = OwnedFd(Int32(-1))
    var locked = Optional[IoError]()
    try:
        _ = try_lock(closed)
    except e:
        locked = Optional[IoError](e.copy())
    assert_true(Bool(locked))
    var dupped = Optional[IoError]()
    try:
        _ = dup_fd(closed)
    except e:
        dupped = Optional[IoError](e.copy())
    assert_true(Bool(dupped))
    unlock(closed)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
