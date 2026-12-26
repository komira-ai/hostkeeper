# =============================================================================
# home.mojo -- `$HOME/.hostkeeper`, where `hk` keeps the files that are its own.
# =============================================================================
#
# The port of crates/hostkeeper-hk/src/home.rs, as far as the settings file
# needs it: the checks of `~/.hostkeeper` and of a file in it, the making of
# `~/.hostkeeper` and `~/.hostkeeper/xcode`, and the making of a new file.
#
# Everything `hk` reads from there steers a call, so it must be the user's own
# and nobody else's to change: a link, a path of another owner and one that
# group or others may write are refused, naming the path. The user is
# `World.uid`, so a test can have another owner without root.
#
#   * `ensure` makes `~/.hostkeeper` and `~/.hostkeeper/xcode` with mode 0700
#     when they are missing, whatever the umask (the mode is set after the
#     directory is made), and checks each that exists.
#   * `create_file` makes a new file with mode 0600, whatever the umask, and
#     refuses to replace one.
#
# A system call's error is said as the Rust `hk` says an `io::Error`:
# `<strerror text> (os error <n>)` (`os_error`).
# =============================================================================

from libc.at_calls import OpenFlags, at_cwd, fchmodat, mkdirat, openat, unlinkat
from libc.fd_calls import fdatasync
from libc.fd_write_all import write_all_fd
from libc.file_calls import fchmod
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind, FileStat, lstat
from libc.sys_error import Errno, SysError
from std.ffi import ErrNo

from hostkeeper_hk.text import is_digit, slice_text
from hostkeeper_hk.world import Stop, World


comptime _DIR = ".hostkeeper"
comptime _SETTINGS = "hk.toml"
comptime _XCODE = "xcode"
comptime _DIR_MODE = 0o700
comptime _FILE_MODE = 0o600
comptime _OTHERS_WRITE = 0o022
"""The bits of a mode that let group or others change what it is the mode
of."""



def os_error(error: String) -> String:
    """The text of a failed system call as Rust writes an `io::Error`,
    `<strerror text> (os error <n>)`, from komira's `... (errno <n>)`; any
    other text as it is."""
    var b = error.as_bytes()
    var marker = "(errno ".as_bytes()
    if len(b) < len(marker) + 2 or b[len(b) - 1] != UInt8(ord(")")):
        return error
    var digits = len(b) - 1
    var start = digits
    while start > 0 and is_digit(b[start - 1]):
        start -= 1
    if start == digits or start < len(marker):
        return error
    for k in range(len(marker)):
        if b[start - len(marker) + k] != marker[k]:
            return error
    var code = 0
    for k in range(start, digits):
        code = code * 10 + (Int(b[k]) - ord("0"))
    return String(ErrNo(code)) + " (os error " + slice_text(error, start, digits) + ")"

struct Home(Copyable, Movable):
    """`$HOME/.hostkeeper` of the user running `hk`."""

    var dir: String
    var uid: UInt32

    def __init__(out self, var dir: String, uid: UInt32):
        self.dir = dir^
        self.uid = uid

    @staticmethod
    def of(w: World) -> Optional[Home]:
        """The directory under the world's home; `None` when it has no home
        or an empty one."""
        if w.home.byte_length() == 0:
            return None
        return Home(_join(w.home, _DIR), w.uid)

    def settings(self) -> String:
        """`~/.hostkeeper/hk.toml`."""
        return _join(self.dir, _SETTINGS)

    def _look(self, path: String, directory: Bool) raises Stop -> Bool:
        """Whether `path` is the directory `~/.hostkeeper` or a file in it
        that exists, after checking it is the user's own: `False` when it is
        missing."""
        var found: Optional[FileStat]
        try:
            found = lstat(path)
        except e:
            raise Stop.usage("cannot look at " + path + ": " + os_error(String(e)))
        if not found:
            return False
        var meta = found.value()
        if meta.kind == FileKind.SYMLINK:
            raise Stop.usage(path + " is a link; hk does not follow it")
        if directory and meta.kind != FileKind.DIRECTORY:
            raise Stop.usage(path + " is not a directory")
        if not directory and meta.kind != FileKind.REGULAR:
            raise Stop.usage(path + " is not a regular file")
        if UInt32(meta.uid) != self.uid:
            raise Stop.usage(
                path
                + " is not owned by the user running hk (user id "
                + String(self.uid)
                + "; its owner is "
                + String(meta.uid)
                + ")"
            )
        if meta.mode & _OTHERS_WRITE != 0:
            raise Stop.usage(
                path
                + " may be changed by its group or others; run chmod go-w on it"
            )
        return True

    def check_dir(self, path: String) raises Stop -> Bool:
        """Whether the directory `path` exists, after the checks."""
        return self._look(path, True)

    def check_file(self, path: String) raises Stop -> Bool:
        """Whether the file `path` exists, after the checks."""
        return self._look(path, False)

    def exists(self) raises Stop -> Bool:
        """Whether `~/.hostkeeper` exists, after checking it."""
        return self.check_dir(self.dir)

    def ensure(self) raises Stop -> String:
        """Makes `~/.hostkeeper` and `~/.hostkeeper/xcode` with mode 0700
        when they are missing, and checks each that exists; the `xcode`
        directory."""
        var xcode = _join(self.dir, _XCODE)
        for dir in [self.dir, xcode]:
            if self.check_dir(dir):
                continue
            try:
                _ = mkdirat(at_cwd(), dir, _DIR_MODE)
                # The umask only takes bits away; the mode is what it is said
                # to be.
                fchmodat(at_cwd(), dir, _DIR_MODE)
            except e:
                raise Stop.fail("cannot make " + dir + ": " + os_error(String(e)))
        return xcode^

    def create_file(self, path: String, bytes: Span[UInt8, _]) raises Stop:
        """Makes the new file `path` with mode 0600 holding `bytes`; a file
        that is there already, a link included, is never replaced."""
        var file: OwnedFd
        try:
            file = openat(
                at_cwd(),
                path,
                OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE,
                _FILE_MODE,
            )
        except e:
            if e.errno == Errno.EEXIST:
                raise Stop.usage(path + " exists; it is not replaced")
            raise Stop.fail("cannot make " + path + ": " + os_error(String(e)))
        var failed = String()
        try:
            fchmod(file.raw(), _FILE_MODE)
        except e:
            failed = os_error(String(e))
        if failed.byte_length() == 0:
            try:
                _ = write_all_fd(file.raw(), bytes, path)
                fdatasync(file.raw())
            except e:
                failed = os_error(String(e))
        _ = file^
        if failed.byte_length() > 0:
            # What was made is not left half written.
            try:
                unlinkat(at_cwd(), path, False)
            except:
                pass
            raise Stop.fail("cannot write " + path + ": " + failed)


def _join(dir: String, name: String) -> String:
    """`dir` and `name` as one path, as Rust's `Path::join` makes it for a
    relative `name`."""
    if dir.endswith("/"):
        return dir + name
    return dir + "/" + name
