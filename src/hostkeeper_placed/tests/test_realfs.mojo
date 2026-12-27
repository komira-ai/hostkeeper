# =============================================================================
# test_realfs.mojo -- `RealFs`, the filesystem port under a root, on every kind of file, and the directory accessors of
# `Roots` and `PackageDirs`.
# =============================================================================
#
# The port of crates/hostkeeper-placed/tests/store.rs (real_fs_kind_of_every_kind_of_file, real_fs_reads_under_its_root,
# real_fs_lists_sorted_names_and_fails_on_a_missing_directory, real_fs_write_truncates_and_never_follows_a_link,
# real_fs_write_operations, real_fs_host_path_keeps_every_spelling_under_the_root,
# create_dirs_makes_0755_whatever_the_mask_and_leaves_existing_directories, roots_and_package_dirs_name_the_design_paths),
# of crates/hostkeeper-placed/tests/tombstone.rs (an_empty_directory_is_removed_through_the_port, the `RealFs` half) and
# of crates/hostkeeper-placed/tests/errors.rs (linux_roots_have_the_standard_paths, roots_take_the_directories_given,
# package_dirs_name_the_service_links_and_versions).
#
# A path is a `String`, spelled as the host names it. An `Fs` error is an `IoError` of the package's `_sys`, whose `errno` is
# the operating system's number. The process umask is set through `_sys.umask`, which answers the mask it replaced.
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_placed._sys import IoError, chmod, join, list_names, lstat, mkdir, mkdir_p, read_text, readlink, symlink, umask
from hostkeeper_placed.fs import FileKind, Fs, RealFs
from hostkeeper_placed.rig import World, bytes_of, expect_list, fifo, lines, put, text_of, there
from hostkeeper_placed.roots import (
    LOCK_FILE,
    PACKAGES_DIR,
    PLACED_FILE,
    PackageDirs,
    Roots,
    STATE_DIR,
    SYSTEMD_UNIT_DIR,
)


struct _UmaskGuard:
    """Puts the process creation mask back to what it was when it ends, even on a failed assertion."""

    var old: Int

    def __init__(out self, mask: Int):
        self.old = umask(mask)

    def __deinit__(deinit self):
        _ = umask(self.old)


def _kind_err(real: RealFs, path: String) -> Optional[IoError]:
    try:
        _ = real.kind(path)
    except e:
        return Optional[IoError](e.copy())
    return None


def _read_err(real: RealFs, path: String) -> Optional[IoError]:
    try:
        _ = real.read(path)
    except e:
        return Optional[IoError](e.copy())
    return None


def _link_err(real: RealFs, path: String) -> Optional[IoError]:
    try:
        _ = real.read_link(path)
    except e:
        return Optional[IoError](e.copy())
    return None


def _list_err(real: RealFs, path: String) -> Optional[IoError]:
    try:
        _ = real.list(path)
    except e:
        return Optional[IoError](e.copy())
    return None


def _write_err(real: RealFs, path: String, text: String) -> Optional[IoError]:
    try:
        real.write(path, bytes_of(text))
    except e:
        return Optional[IoError](e.copy())
    return None


def _kind(real: RealFs, path: String) raises -> Optional[FileKind]:
    return real.kind(path)


def _is_kind(found: Optional[FileKind], want: FileKind) -> Bool:
    return Bool(found) and found.value() == want


def _mode_of(world: World, path: String) raises -> Int:
    """The permission bits of the host path `path` on disk."""
    return lstat(world.host(path)).value().mode & 0o777


def test_real_fs_kind_of_every_kind_of_file() raises:
    """Proves `kind` says file, directory, link (a dangling one too, never what it points at), other for a pipe and none for
    a missing path or one below a missing directory, and that a file used as a directory is the error ENOTDIR, not none.
    Catches a link named by its target, a missing path as an error, a pipe as a file, and an error other than not-found as
    `None`."""
    var world = World.new(test_tmpdir(), "realfs_kind")
    var real = RealFs(world.root())
    put(world.host("/a-file"), "x")
    mkdir(world.host("/a-dir"))
    symlink("/a-dir", world.host("/a-link"))
    symlink("/nothing", world.host("/dangling"))
    fifo(world.host("/a-pipe"))

    assert_true(_is_kind(_kind(real, "/a-file"), FileKind.FILE))
    assert_true(_is_kind(_kind(real, "/a-dir"), FileKind.DIR))
    assert_true(_is_kind(_kind(real, "/a-link"), FileKind.SYMLINK))
    assert_true(_is_kind(_kind(real, "/dangling"), FileKind.SYMLINK))
    assert_true(_is_kind(_kind(real, "/a-pipe"), FileKind.OTHER))
    assert_false(Bool(_kind(real, "/missing")))
    assert_false(Bool(_kind(real, "/a-dir/missing")))

    var failed = _kind_err(real, "/a-file/child")
    assert_true(Bool(failed))
    assert_equal(failed.value().errno, 20)
    assert_equal(failed.value().kind, IoError.NOT_A_DIRECTORY)


def test_real_fs_reads_under_its_root() raises:
    """Proves `host_path` puts an absolute or a relative path under the root, `read` reads the file there, a missing file is
    NotFound, `read_link` gives the target as written and fails on a file and on a missing path. Catches a read outside the
    root and a `host_path` that mishandles an absolute or a relative path."""
    var world = World.new(test_tmpdir(), "realfs_read")
    var real = RealFs(world.root())
    assert_equal(real.host_path("/etc/x"), join(world.root(), "etc/x"))
    assert_equal(real.host_path("etc/x"), join(world.root(), "etc/x"))

    put(world.host("/f"), "hello")
    assert_equal(text_of(real.read("/f")), "hello")
    var missing = _read_err(real, "/missing")
    assert_true(Bool(missing))
    assert_equal(missing.value().kind, IoError.NOT_FOUND)

    symlink("target-name", world.host("/l"))
    assert_equal(real.read_link("/l"), "target-name")
    assert_true(Bool(_link_err(real, "/f")), "not a link")
    assert_true(Bool(_link_err(real, "/missing")))


def test_real_fs_lists_sorted_names_and_fails_on_a_missing_directory() raises:
    """Proves `list` gives every name of a directory in byte order (files and subdirectories alike), an empty directory
    gives none, and a missing directory is NotFound and a file is an error. Catches names unsorted, or a missing directory or
    a file reported as an empty listing."""
    var world = World.new(test_tmpdir(), "realfs_list")
    var real = RealFs(world.root())
    mkdir(world.host("/d"))
    for name in lines("c", "a", "b"):
        put(join(world.host("/d"), name), "")
    mkdir(world.host("/d/sub"))
    expect_list(real.list("/d"), lines("a", "b", "c", "sub"))
    mkdir(world.host("/empty"))
    expect_list(real.list("/empty"), List[String]())

    var missing = _list_err(real, "/missing")
    assert_true(Bool(missing))
    assert_equal(missing.value().kind, IoError.NOT_FOUND)
    assert_true(Bool(_list_err(real, "/d/a")), "a file is not a directory")


def test_real_fs_write_truncates_and_never_follows_a_link() raises:
    """Proves `write` replaces the bytes of a file (a shorter text leaves no tail), refuses a path that is a link and leaves
    the link's target as it was, and fails below a missing directory. Catches a write that appends instead of truncating, or
    follows a link at the path and overwrites its target."""
    var world = World.new(test_tmpdir(), "realfs_write")
    var real = RealFs(world.root())
    real.write("/f", bytes_of("a longer first text"))
    real.write("/f", bytes_of("short"))
    assert_equal(read_text(world.host("/f")), "short")

    put(world.host("/victim"), "untouched")
    symlink("/victim", world.host("/trap"))
    assert_true(Bool(_write_err(real, "/trap", "overwritten")))
    assert_equal(read_text(world.host("/victim")), "untouched")
    assert_true(Bool(_write_err(real, "/no/dir/f", "x")))


def test_real_fs_write_operations() raises:
    """Proves fsync of a file and of a directory, rename, symlink, remove_file and create_dirs act on the path they are given,
    fail on a missing one, a symlink that exists, a file already gone and a directory below a file, and leave a link's target
    alone when the link is removed. Catches an operation on the wrong path, one that does not fail on a missing path, or a
    create_dirs that makes no parents or fails on a directory that exists."""
    var world = World.new(test_tmpdir(), "realfs_ops")
    var real = RealFs(world.root())
    put(world.host("/f"), "x")

    real.sync_file("/f")
    var failed = False
    try:
        real.sync_file("/missing")
    except:
        failed = True
    assert_true(failed)
    real.sync_dir("/")
    failed = False
    try:
        real.sync_dir("/missing")
    except:
        failed = True
    assert_true(failed)

    real.rename("/f", "/g")
    assert_false(there(world.host("/f")))
    assert_equal(read_text(world.host("/g")), "x")
    failed = False
    try:
        real.rename("/f", "/h")
    except:
        failed = True
    assert_true(failed)

    real.symlink("/g", "/l")
    assert_equal(readlink(world.host("/l")), "/g")
    failed = False
    try:
        real.symlink("/g", "/l")
    except:
        failed = True
    assert_true(failed, "exists")

    real.remove_file("/l")
    failed = False
    try:
        real.remove_file("/l")
    except:
        failed = True
    assert_true(failed, "already gone")
    assert_true(there(world.host("/g")), "the target stays")

    real.create_dirs("/p/q/r")
    assert_true(_is_kind(_kind(real, "/p/q/r"), FileKind.DIR))
    real.create_dirs("/p/q/r")
    failed = False
    try:
        real.create_dirs("/g/child")
    except:
        failed = True
    assert_true(failed, "under a file")


def test_an_empty_directory_is_removed_by_real_fs() raises:
    """Proves `remove_dir` removes an empty directory under the root and refuses one that is not empty, leaving what is in
    it. Catches a removal of a directory that is not empty, or of what is in it."""
    var world = World.new(test_tmpdir(), "realfs_remove_dir")
    var real = RealFs(world.root())
    var empty = "/var/lib/hostkeeper/packages/web/1.0.0"
    var full = "/var/lib/hostkeeper/packages/api/1.0.0"
    mkdir_p(world.host(empty))
    mkdir_p(world.host(full))
    put(join(world.host(full), "manifest.toml"), "x")

    var failed = False
    try:
        real.remove_dir(full)
    except:
        failed = True
    assert_true(failed, "not empty")
    assert_true(there(join(world.host(full), "manifest.toml")))
    real.remove_dir(empty)
    assert_false(there(world.host(empty)))


def test_real_fs_host_path_keeps_every_spelling_under_the_root() raises:
    """Proves a `..` cannot climb out of the root: a write to `/../outside/file` lands at `<root>/outside/file`, the
    directory beside the root is untouched, and `.` and `/` parts are dropped too. Catches a `host_path` that lets `..`
    climb out of the root."""
    var world = World.new(test_tmpdir(), "realfs_escape")
    mkdir(world.host("/jail"))
    mkdir(world.host("/outside"))
    put(world.host("/outside/sentinel"), "keep")
    var jail = world.host("/jail")
    var real = RealFs(jail)

    assert_equal(real.host_path("/../outside/file"), join(jail, "outside/file"))
    assert_equal(real.host_path("/../../.."), jail)
    assert_equal(real.host_path("/a/../b/./c"), join(jail, "a/b/c"))
    assert_equal(real.host_path(".."), jail)

    real.create_dirs("/../outside")
    real.write("/../outside/file", bytes_of("inside"))
    assert_equal(read_text(join(jail, "outside/file")), "inside")
    assert_equal(text_of(real.read("/../outside/file")), "inside")
    expect_list(list_names(world.host("/outside")), lines("sentinel"))
    assert_equal(read_text(world.host("/outside/sentinel")), "keep")


def test_create_dirs_makes_0755_whatever_the_mask_and_leaves_existing_directories() raises:
    """Proves under umask 077 each directory `create_dirs` makes is 0755 and one that existed with 0700 stays 0700. Catches
    a directory the creation mask took bits from, or an existing directory changed."""
    var world = World.new(test_tmpdir(), "realfs_umask")
    var real = RealFs(world.root())
    mkdir(world.host("/old"))
    chmod(world.host("/old"), 0o700)

    var guard = _UmaskGuard(0o077)
    real.create_dirs("/old/new/deeper")
    real.create_dirs("/fresh/a/b")
    real.create_dirs("/old/new/deeper")
    _ = guard^

    assert_equal(_mode_of(world, "/old"), 0o700)
    for made in lines("/old/new", "/old/new/deeper", "/fresh", "/fresh/a", "/fresh/a/b"):
        assert_equal(_mode_of(world, made), 0o755, made)


def test_roots_and_package_dirs_name_the_design_paths() raises:
    """Proves the Linux roots and the accessors of `Roots` and `PackageDirs` name the design's paths, a custom root follows
    its three directories, and two different roots are not equal. Catches the directory accessors composing the wrong paths
    and the Linux constants drifting from the design."""
    var roots = Roots.linux()
    assert_equal(roots.state_dir(), "/var/lib/hostkeeper")
    assert_equal(roots.unit_dir(), "/etc/systemd/system")
    assert_equal(roots.packages().dir(), "/var/lib/hostkeeper/packages")
    assert_equal(roots.placed_file(), "/var/lib/hostkeeper/placed.json")
    assert_equal(roots.lock_file(), "/var/lib/hostkeeper/placed.lock")
    assert_equal(STATE_DIR, "/var/lib/hostkeeper")
    assert_equal(PACKAGES_DIR, "/var/lib/hostkeeper/packages")
    assert_equal(SYSTEMD_UNIT_DIR, "/etc/systemd/system")
    assert_equal(PLACED_FILE, "placed.json")
    assert_equal(LOCK_FILE, "placed.lock")

    var packages = roots.packages()
    assert_equal(packages.service("x"), "/var/lib/hostkeeper/packages/x")
    assert_equal(packages.current("x"), "/var/lib/hostkeeper/packages/x/current")
    assert_equal(packages.previous("x"), "/var/lib/hostkeeper/packages/x/previous")
    assert_equal(packages.version("x", "1.2.3"), "/var/lib/hostkeeper/packages/x/1.2.3")

    var custom = Roots.new("/s", "/u", "/p")
    assert_equal(custom.state_dir(), "/s")
    assert_equal(custom.unit_dir(), "/u")
    assert_true(custom.packages() == PackageDirs("/p"))
    assert_equal(custom.placed_file(), "/s/placed.json")
    assert_equal(custom.lock_file(), "/s/placed.lock")
    assert_true(custom != roots)
    assert_true(roots == Roots.linux())


def test_roots_take_the_directories_given() raises:
    """Proves a unit directory the caller gives (the launchd directory on a Mac) is the one the roots name, and the state
    files follow the state directory. Catches a unit directory that is hard-wired."""
    var roots = Roots.new("/state", "/Library/LaunchDaemons", "/state/pkgs")
    assert_equal(roots.state_dir(), "/state")
    assert_equal(roots.unit_dir(), "/Library/LaunchDaemons")
    assert_true(roots.packages() == PackageDirs("/state/pkgs"))
    assert_equal(roots.placed_file(), "/state/placed.json")
    assert_equal(roots.lock_file(), "/state/placed.lock")


def test_package_dirs_name_the_service_links_and_versions() raises:
    """Proves the package directories name the service, its current and previous links and a version directory. Catches a
    package path built wrongly."""
    var dirs = PackageDirs("/p")
    assert_equal(dirs.dir(), "/p")
    assert_equal(dirs.service("tierstore"), "/p/tierstore")
    assert_equal(dirs.current("tierstore"), "/p/tierstore/current")
    assert_equal(dirs.previous("tierstore"), "/p/tierstore/previous")
    assert_equal(dirs.version("tierstore", "1.2.0"), "/p/tierstore/1.2.0")
    assert_true(dirs == PackageDirs("/p"))
    assert_true(dirs != PackageDirs("/q"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
