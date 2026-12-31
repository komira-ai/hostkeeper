# =============================================================================
# kernel_dumps.mojo -- the kernel's files read from a host's root: the ext4 error counters and the pstore dumps.
# =============================================================================
#
# The port of `ext4_errors`, `Found`, `dumps` and their helpers of crates/hostkeeper-daemon/src/kernel_sources.rs (docs/design/
# host-health-alerts.md sections 3.1, 4.2 and 4.5). A pstore dump is listed at every read and read only when it is new
# (`kernel_sources.new_dumps`). Nothing is ever written, removed or cleared: a pstore dump stays where it is.
#
#   - `ext4_errors`: the error counters of the ext4 filesystems of a directory that are read (`kernel_files.ext4_device_read`),
#     sorted by name; none when it is not there. A filesystem whose `errors_count` cannot be read or parsed is passed over.
#   - `dumps`: the pstore dumps under a root, listed and not read: in `PSTORE_DIR`, the `dmesg-*` files written in one second
#     are one dump; in `SYSTEMD_PSTORE_DIR`, each directory is one, of its `dmesg.txt` or else its `dmesg-*` files. A directory
#     that is not there holds none.
#
# Deviations from the Rust:
#   * A path is a `String`. `Found.paths` are the paths of its files, in name order.
#   * `tail` reads the whole file in chunks and keeps the last `PSTORE_FILE_MAX` bytes (komira's `libc` has no seek); memory
#     stays within twice that, and the result is the same bytes Rust reads after its seek.
#   * A dump file is read without following a link: `tail` opens it with `O_NOFOLLOW`, so the read of a link fails, where Rust's
#     `File::open` follows it. The listing still follows links, as Rust's does: `kernel_fs.is_file` reads the file a link names
#     (`Path::is_file`), so a link to a regular file is listed, and then its read fails.
# =============================================================================

from hostkeeper_steps._sys import IoError, join, open_nofollow, read_some, read_text
from hostkeeper_steps._text import trim, utf8_lossy

from hostkeeper_daemon_health.kernel_files import Dump, Ext4Errors, dump_id, ext4_device_read
from hostkeeper_daemon_health.kernel_fs import is_dir, is_file, listed, mtime_secs
from hostkeeper_daemon_health.kernel_text import parse_u64, rfind_byte, tail_from

comptime EXT4_DIR = "sys/fs/ext4"
"""The ext4 filesystems, under the host's root."""

comptime PSTORE_DIR = "sys/fs/pstore"
"""pstore's own filesystem, under the host's root."""

comptime SYSTEMD_PSTORE_DIR = "var/lib/systemd/pstore"
"""Where `systemd-pstore` archives the dumps it moves out of pstore, one directory each, under the host's root."""

comptime PSTORE_FILE_MAX: Int = 256 * 1024
"""The most bytes read of one file of a dump: its end, where the panic is."""

comptime _CHUNK: Int = 64 * 1024


def _number(path: String) -> Optional[UInt64]:
    """The number the file `path` holds; none when it cannot be read or is not a number."""
    try:
        return parse_u64(trim(read_text(path)))
    except:
        return Optional[UInt64]()


def ext4_errors(dir: String) raises IoError -> List[Ext4Errors]:
    """The error counters of the ext4 filesystems of `dir` that are read, sorted by name. Raises when `dir` could not be listed."""
    var out = List[Ext4Errors]()
    var names = listed(dir)
    for i in range(len(names)):
        if not ext4_device_read(names[i]):
            continue
        var base = join(dir, names[i])
        var count = _number(join(base, "errors_count"))
        if not count:
            continue
        var last = _number(join(base, "last_error_time"))
        var last_unix: UInt64 = 0
        if last:
            last_unix = last.value()
        out.append(Ext4Errors(names[i].copy(), count.value(), last_unix))
    return out^


def tail(path: String) raises IoError -> String:
    """The last `PSTORE_FILE_MAX` bytes of `path`, as text."""
    var fd = open_nofollow(path, True)
    var kept = List[UInt8]()
    var chunk = List[UInt8]()
    while True:
        var n = read_some(fd, chunk, _CHUNK)
        if n == 0:
            break
        kept.extend(Span(chunk))
        if len(kept) > 2 * PSTORE_FILE_MAX:
            var tail = List[UInt8](Span(kept)[len(kept) - PSTORE_FILE_MAX : len(kept)])
            kept = tail^
    if len(kept) > PSTORE_FILE_MAX:
        var tail = List[UInt8](Span(kept)[len(kept) - PSTORE_FILE_MAX : len(kept)])
        kept = tail^
    return utf8_lossy(Span(kept))


struct Found(Copyable, Movable):
    """One pstore dump as listed, not yet read: its name, when it was written and its files."""

    var name: String
    """The first of its files, or the directory `systemd-pstore` archived it in."""
    var mtime: UInt64
    """When it was written, Unix seconds; 0 when not known."""
    var paths: List[String]
    """Its files, sorted."""

    def __init__(out self, var name: String, mtime: UInt64, var paths: List[String]):
        self.name = name^
        self.mtime = mtime
        self.paths = paths^

    def id(self) -> String:
        """The id of its record, as `kernel_files.dump_id` gives it once read."""
        return dump_id(Dump(self.name.copy(), self.mtime, String()))

    def read(self) -> Dump:
        """The dump, its files read: the last `PSTORE_FILE_MAX` bytes of each, joined by a newline; a file that cannot be read is
        left out."""
        var text = String()
        var first = True
        for i in range(len(self.paths)):
            try:
                var one = tail(self.paths[i])
                if not first:
                    text += "\n"
                text += one
                first = False
            except:
                continue
        return Dump(self.name.copy(), self.mtime, text^)


def _dmesg_files(dir: String) raises IoError -> List[String]:
    """The `dmesg-*` files of `dir` (their paths), sorted; none when it is not there."""
    var out = List[String]()
    var names = listed(dir)
    for i in range(len(names)):
        if names[i].startswith("dmesg-") and is_file(join(dir, names[i])):
            out.append(join(dir, names[i]))
    return out^


def _name_of(path: String) -> String:
    """The last part of `path`."""
    return tail_from(path, rfind_byte(path, UInt8(ord("/"))) + 1)


def dumps(root: String) raises IoError -> List[Found]:
    """The pstore dumps under `root`, listed and not read. Raises when a directory that is there could not be listed."""
    var out = List[Found]()
    var files = _dmesg_files(join(root, PSTORE_DIR))
    var stamps = List[UInt64]()
    var seconds = List[UInt64]()
    for i in range(len(files)):
        var second = mtime_secs(files[i])
        stamps.append(second)
        var at = 0
        while at < len(seconds) and seconds[at] < second:
            at += 1
        if at == len(seconds) or seconds[at] != second:
            seconds.insert(at, second)
    for s in range(len(seconds)):
        var paths = List[String]()
        for i in range(len(files)):
            if stamps[i] == seconds[s]:
                paths.append(files[i].copy())
        out.append(Found(_name_of(paths[0]), seconds[s], paths^))
    var archive = join(root, SYSTEMD_PSTORE_DIR)
    var names = listed(archive)
    for i in range(len(names)):
        var dir = join(archive, names[i])
        if not is_dir(dir):
            continue
        var assembled = join(dir, "dmesg.txt")
        var paths = List[String]()
        if is_file(assembled):
            paths.append(assembled^)
        else:
            paths = _dmesg_files(dir)
        if len(paths) > 0:
            var second = mtime_secs(paths[0])
            out.append(Found(names[i].copy(), second, paths^))
    return out^
