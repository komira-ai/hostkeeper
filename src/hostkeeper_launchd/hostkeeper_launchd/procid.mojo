# =============================================================================
# procid.mojo -- the observer's process probe on a Mac: who a pid is (pid and start time), and the size, modification time and
# digest of the file it runs.
# =============================================================================
#
# The port of crates/hostkeeper-launchd/src/procid.rs. The pid lookups sit behind `PidInfo` and the device and inode reads behind
# `FileIdentity`, so the logic is measured on Linux.
#
# A path of a running process can be renamed over while the process runs: the file at the path is then not the one the process
# runs. So the probe also asks `PidInfo.image` for the device and inode of the process's executable itself, and a path whose
# (device, inode) differs from it is an error (the observer's `unobserved`), never a stat or a digest of the new file; the digest is
# taken from an open descriptor, and the descriptor's identity must be the path's after the read.
#
# Deviations from the Rust:
# - `MacPidInfo`, the real `PidInfo`, is over what komira and the commands give. The start time is `macos_sys.start_time_usec`
#   (`proc_pidinfo`, BSD info). komira's `macos_sys` has neither `proc_pidpath` nor the region walk (`PROC_PIDREGIONPATHINFO`) at
#   its pin, and this package writes no FFI of its own: the path of a pid is that of `ps -ww -o comm= -p <pid>`, which prints the
#   path of the executable, and `image` is the identity of the file at that path. The probe therefore detects a file replaced
#   between its two reads (`was replaced while it was read`) but cannot tell, on a Mac, a path renamed over since the process
#   started (`is not the file the process runs`): that check is made on the fakes of the tests, and waits for komira's
#   `proc_pidpath` and region calls.
# - `FileIdentity` follows links with `real_path` and then `lstat`; the identity of an open file is `fstat`.
# =============================================================================

from macos_sys import MacSysError, start_time_usec

from hostkeeper_observe.command import ProcessRunner
from hostkeeper_observe.error import ObserveError
from hostkeeper_observe.limits import Digest
from hostkeeper_observe.ports import CommandOutput, CommandRunner, ExeStat, ProcessIdentity, ProcessProbe
from hostkeeper_observe.proc import digest_open_file
from hostkeeper_steps._sys import IoError, fstat_fd, lstat, open_nofollow, real_path
from hostkeeper_steps._text import trim, utf8_lossy
from libc.owned_fd import OwnedFd


@fieldwise_init
struct FileId(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The device and inode of a file."""

    var device: UInt64
    var inode: UInt64

    def __eq__(self, other: Self) -> Bool:
        return self.device == other.device and self.inode == other.inode

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("(", self.device, ", ", self.inode, ")")


struct PidInfoError(Copyable, Equatable, Movable, Writable):
    """A pid lookup that failed."""

    var pid: UInt32
    var why: String

    def __init__(out self, pid: UInt32, why: String):
        self.pid = pid
        self.why = why.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.pid == other.pid and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("process ", self.pid, ": ", self.why)


trait PidInfo(Copyable, Deinitable, Movable):
    """What the system can say about a pid."""

    def path(self, pid: UInt32) raises PidInfoError -> String:
        """The path of the executable `pid` runs."""
        ...

    def start_time(self, pid: UInt32) raises PidInfoError -> UInt64:
        """When `pid` started, in microseconds since the epoch."""
        ...

    def image(self, pid: UInt32) raises PidInfoError -> FileId:
        """The (device, inode) of the executable file `pid` runs, whatever its path names now."""
        ...


trait FileIdentity(Copyable, Deinitable, Movable):
    """The device and inode of a file, by path and by open descriptor."""

    def device_inode(self, path: String) raises IoError -> FileId:
        """The (device, inode) of `path`, following links."""
        ...

    def device_inode_of(self, fd: OwnedFd) raises IoError -> FileId:
        """The (device, inode) of an open file."""
        ...


def _metadata(path: String) raises IoError -> FileId:
    """The identity of what `path` names, following links."""
    var target = real_path(path)
    var found = lstat(target)
    if not found:
        raise IoError.os(2)
    return FileId(UInt64(found.value().device), UInt64(found.value().inode))


struct StdFileIdentity(FileIdentity, Copyable, Movable):
    """`FileIdentity` over the file system."""

    def __init__(out self):
        pass

    def device_inode(self, path: String) raises IoError -> FileId:
        return _metadata(path)

    def device_inode_of(self, fd: OwnedFd) raises IoError -> FileId:
        var found = fstat_fd(fd)
        return FileId(UInt64(found.device), UInt64(found.inode))


struct MacPidInfo[R: CommandRunner](PidInfo, Copyable, Movable):
    """`PidInfo` for a Mac, over `macos_sys` and `ps` (the module header says where it differs from the Rust)."""

    var _runner: Self.R
    var _files: StdFileIdentity

    def __init__(out self, runner: Self.R):
        self._runner = runner.copy()
        self._files = StdFileIdentity()

    def path(self, pid: UInt32) raises PidInfoError -> String:
        var argv = List[String]()
        argv.append("/bin/ps")
        argv.append("-ww")
        argv.append("-o")
        argv.append("comm=")
        argv.append("-p")
        argv.append(String(pid))
        var output: CommandOutput
        try:
            output = self._runner.run(argv, 30_000)
        except e:
            raise PidInfoError(pid, String(e))
        if not output.exit_code or output.exit_code.value() != 0:
            raise PidInfoError(pid, "no such process")
        var path = trim(utf8_lossy(Span(output.stdout)))
        if path.byte_length() == 0:
            raise PidInfoError(pid, "no such process")
        return path^

    def start_time(self, pid: UInt32) raises PidInfoError -> UInt64:
        var started: Optional[UInt64]
        try:
            started = start_time_usec(Int32(pid))
        except e:
            raise PidInfoError(pid, String(e))
        if not started:
            raise PidInfoError(pid, "no such process")
        return started.value()

    def image(self, pid: UInt32) raises PidInfoError -> FileId:
        var path = self.path(pid)
        try:
            return self._files.device_inode(path)
        except e:
            raise PidInfoError(pid, path + ": " + String(e))


struct LaunchdProcessProbe[P: PidInfo, F: FileIdentity](ProcessProbe, Copyable, Movable):
    """The process probe over `PidInfo` and `FileIdentity`."""

    var _pids: Self.P
    var _files: Self.F

    def __init__(out self, pids: Self.P, files: Self.F):
        self._pids = pids.copy()
        self._files = files.copy()

    def _exe_path(self, pid: UInt32) raises ObserveError -> String:
        try:
            return self._pids.path(pid)
        except e:
            raise ObserveError.process(pid, e.why)

    def _runs(self, pid: UInt32, path: String, at_path: FileId) raises ObserveError:
        """Nothing when `at_path`, the identity the path names, is the image the process runs."""
        var image: FileId
        try:
            image = self._pids.image(pid)
        except e:
            raise ObserveError.process(pid, e.why)
        _same_image(pid, path, at_path, image)

    def identity(self, pid: UInt32) raises ObserveError -> ProcessIdentity:
        try:
            return ProcessIdentity(pid, self._pids.start_time(pid))
        except e:
            raise ObserveError.process(pid, e.why)

    def exe_stat(self, pid: UInt32) raises ObserveError -> ExeStat:
        var path = self._exe_path(pid)
        var at_path: FileId
        var size: UInt64
        var mtime_ns: Int
        try:
            var target = real_path(path)
            var found = lstat(target)
            if not found:
                raise IoError.os(2)
            at_path = FileId(UInt64(found.value().device), UInt64(found.value().inode))
            size = UInt64(found.value().size)
            mtime_ns = found.value().mtime_ns
        except e:
            raise ObserveError.process(pid, path + ": " + String(e))
        self._runs(pid, path, at_path)
        return ExeStat(size, Int64(mtime_ns // 1_000_000_000), Int64(mtime_ns % 1_000_000_000))

    def exe_digest(self, pid: UInt32) raises ObserveError -> Digest:
        var path = self._exe_path(pid)
        var before: FileId
        try:
            before = self._files.device_inode(path)
        except e:
            raise ObserveError.process(pid, path + ": " + String(e))
        self._runs(pid, path, before)
        try:
            var fd = open_nofollow(real_path(path), False)
            var digest = digest_open_file(fd)
            var after = self._files.device_inode_of(fd)
            if before != after:
                raise IoError.other(path + " was replaced while it was read")
            return digest^
        except e:
            var text = String(e)
            if text.endswith("was replaced while it was read"):
                raise ObserveError.process(pid, text)
            raise ObserveError.process(pid, path + ": " + text)


def _same_image(pid: UInt32, path: String, at_path: FileId, image: FileId) raises ObserveError:
    """Nothing when the path names the image the process runs; otherwise the path was replaced after the process started."""
    if at_path != image:
        raise ObserveError.process(
            pid,
            path
            + " is not the file the process runs: the path is device "
            + String(at_path.device)
            + " inode "
            + String(at_path.inode)
            + ", the process runs device "
            + String(image.device)
            + " inode "
            + String(image.inode),
        )
