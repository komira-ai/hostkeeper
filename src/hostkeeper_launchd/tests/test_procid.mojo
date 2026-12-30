# =============================================================================
# test_procid.mojo -- the observer's process probe on a Mac: who a pid is, and the size, modification time and digest of the file
# it runs, over a scripted pid lookup and the real files of a scratch directory.
# =============================================================================
#
# The port of crates/hostkeeper-launchd/tests/procid.rs. The pid lookup is the fake of `testing`; the file identities are the
# real ones unless a test scripts them.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_launchd.procid import FileId, LaunchdProcessProbe, MacPidInfo, PidInfoError, StdFileIdentity
from hostkeeper_launchd.testing import FakeFileIdentity, FakePidInfo
from hostkeeper_observe.error import ObserveError, RunError
from hostkeeper_observe.fake_io import FakeCommandRunner
from hostkeeper_observe.limits import Digest, hex_digest
from hostkeeper_observe.ports import CommandOutput, ExeStat, ProcessIdentity
from hostkeeper_steps._sys import join, lstat, mkdir_p, rename, symlink, write_atomic
from hostkeeper_steps.fakes import scratch

# The SHA-256 of the three bytes `abc`.
comptime ABC = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"


def _file(dir: String, name: String, text: String) raises -> String:
    write_atomic(dir, name, text.as_bytes())
    return join(dir, name)


def _id_of(path: String) raises -> FileId:
    var found = StdFileIdentity().device_inode(path)
    return found


def _probe(
    pids: FakePidInfo, files: FakeFileIdentity
) -> LaunchdProcessProbe[FakePidInfo, FakeFileIdentity]:
    return LaunchdProcessProbe[FakePidInfo, FakeFileIdentity](pids.copy(), files.copy())


def _why(error: ObserveError) -> String:
    return error.why.copy()


# Proves the identity of a pid is the pid and the start time the lookup gives, and a pid the lookup does not know is a process
# error carrying the system's words. Catches a start time of another unit, or an error that loses its reason.
def test_identity_is_the_pid_and_its_start_time() raises:
    var pids = FakePidInfo()
    pids.set(UInt32(41), "/bin/x", UInt64(1_700_000_000_123_456), FileId(1, 2))
    var probe = _probe(pids, FakeFileIdentity())
    assert_equal(probe.identity(UInt32(41)), ProcessIdentity(UInt32(41), UInt64(1_700_000_000_123_456)))
    var refused = ObserveError.process(UInt32(0), "")
    try:
        _ = probe.identity(UInt32(42))
    except e:
        refused = e^
    assert_equal(refused, ObserveError.process(UInt32(42), "no such process"))
    assert_equal(String(refused), "process 42 cannot be read: no such process")
    assert_equal(String(PidInfoError(UInt32(42), "no such process")), "process 42: no such process")


# Proves the digest is the SHA-256 of the file the process runs, when the path names the image and is the same file after the
# read. Catches a digest of another file or of other bytes.
def test_the_digest_is_of_the_file_the_process_runs() raises:
    var dir = scratch(test_tmpdir(), "launchd_procid_digest")
    var path = _file(dir, "exe", "abc")
    var pids = FakePidInfo()
    pids.set(UInt32(7), path, UInt64(1), _id_of(path))
    var probe = _probe(pids, FakeFileIdentity())
    assert_equal(hex_digest(probe.exe_digest(UInt32(7))), ABC)


# Proves the size and modification time are those of the file at the path and that a path that is not the image the process
# runs (renamed over after it started) is an error naming both, never the stat of the new file. Catches a stat of a replaced file.
def test_a_path_that_is_not_the_running_image_is_refused() raises:
    var dir = scratch(test_tmpdir(), "launchd_procid_image")
    var path = _file(dir, "exe", "abc")
    var pids = FakePidInfo()
    pids.set(UInt32(7), path, UInt64(1), _id_of(path))
    var probe = _probe(pids, FakeFileIdentity())
    var meta = lstat(path).value()
    assert_equal(
        probe.exe_stat(UInt32(7)),
        ExeStat(UInt64(3), Int64(meta.mtime_ns // 1_000_000_000), Int64(meta.mtime_ns % 1_000_000_000)),
    )
    var elsewhere = _file(dir, "other", "zzzz")
    pids.set(UInt32(8), path, UInt64(1), _id_of(elsewhere))
    var stat_error = ObserveError.process(UInt32(0), "")
    try:
        _ = probe.exe_stat(UInt32(8))
    except e:
        stat_error = e^
    var here = _id_of(path)
    var there = _id_of(elsewhere)
    var expected = (
        path
        + " is not the file the process runs: the path is device "
        + String(here.device)
        + " inode "
        + String(here.inode)
        + ", the process runs device "
        + String(there.device)
        + " inode "
        + String(there.inode)
    )
    assert_equal(_why(stat_error), expected)
    var digest_error = ObserveError.process(UInt32(0), "")
    try:
        _ = probe.exe_digest(UInt32(8))
    except e:
        digest_error = e^
    assert_equal(_why(digest_error), expected)


# Proves a file replaced between the lookup of its identity and the end of the read is an error naming the path. Catches a
# digest of a file that is not the one the identity was taken of.
def test_a_file_replaced_while_it_is_read_is_refused() raises:
    var dir = scratch(test_tmpdir(), "launchd_procid_replaced")
    var path = _file(dir, "exe", "abc")
    var pids = FakePidInfo()
    pids.set(UInt32(7), path, UInt64(1), _id_of(path))
    var files = FakeFileIdentity()
    files.then_path(_id_of(path))
    files.then_open(FileId(99, 100))
    var refused = ObserveError.process(UInt32(0), "")
    try:
        _ = _probe(pids, files).exe_digest(UInt32(7))
    except e:
        refused = e^
    assert_equal(_why(refused), path + " was replaced while it was read")


# Proves a missing file is an error of the process naming the path and the system's words, through a link too (a link is
# followed), and an unreadable path of the lookup is the lookup's own error. Catches an error that loses the path.
def test_a_missing_file_and_a_failing_lookup_are_errors() raises:
    var dir = scratch(test_tmpdir(), "launchd_procid_missing")
    var gone = join(dir, "gone")
    var pids = FakePidInfo()
    pids.set(UInt32(7), gone, UInt64(1), FileId(1, 1))
    var probe = _probe(pids, FakeFileIdentity())
    var refused = ObserveError.process(UInt32(0), "")
    try:
        _ = probe.exe_stat(UInt32(7))
    except e:
        refused = e^
    assert_true(_why(refused).startswith(gone + ": "))
    try:
        _ = probe.exe_digest(UInt32(7))
    except e:
        refused = e^
    assert_true(_why(refused).startswith(gone + ": "))
    for call in range(3):
        try:
            if call == 0:
                _ = probe.exe_stat(UInt32(9))
            elif call == 1:
                _ = probe.exe_digest(UInt32(9))
            else:
                _ = probe.identity(UInt32(9))
        except e:
            refused = e^
        assert_equal(refused, ObserveError.process(UInt32(9), "no such process"))
    var no_image = FakePidInfo()
    no_image.set_path_only(UInt32(5), join(dir, "x"))
    _ = _file(dir, "x", "abc")
    var lone = _probe(no_image, FakeFileIdentity())
    try:
        _ = lone.exe_stat(UInt32(5))
    except e:
        refused = e^
    assert_equal(refused, ObserveError.process(UInt32(5), "the fake has no image"))
    try:
        _ = lone.exe_digest(UInt32(5))
    except e:
        refused = e^
    assert_equal(refused, ObserveError.process(UInt32(5), "the fake has no image"))


# Proves a path that is a link is followed to the file it names: the stat, the identity and the digest are those of the target.
# Catches a stat of the link itself.
def test_a_link_at_the_path_is_followed() raises:
    var dir = scratch(test_tmpdir(), "launchd_procid_link")
    var target = _file(dir, "real", "abc")
    var link = join(dir, "link")
    symlink(target, link)
    var pids = FakePidInfo()
    pids.set(UInt32(7), link, UInt64(1), _id_of(target))
    var probe = _probe(pids, FakeFileIdentity())
    assert_equal(probe.exe_stat(UInt32(7)).size, UInt64(3))
    assert_equal(hex_digest(probe.exe_digest(UInt32(7))), ABC)
    assert_equal(_id_of(link), _id_of(target))


def _ps_says(code: Int32, text: String) -> CommandOutput:
    return CommandOutput(Optional[Int32](code), List[UInt8](text.as_bytes()), False)


def _path_error(pids: MacPidInfo[FakeCommandRunner], pid: UInt32) -> PidInfoError:
    try:
        _ = pids.path(pid)
    except e:
        return e^
    return PidInfoError(UInt32(0), "no error")


# Proves the path of a pid on a Mac is what `ps -ww -o comm= -p <pid>` prints, trimmed, and that a `ps` that fails to run, exits
# with a code or prints nothing is "no such process" or the runner's own words. Catches a path with a line feed, or a failed `ps`
# taken for a path.
def test_the_mac_path_of_a_pid_is_what_ps_prints() raises:
    var runner = FakeCommandRunner()
    runner.then(_ps_says(0, "/usr/bin/true\n"))
    var pids = MacPidInfo[FakeCommandRunner](runner.copy())
    assert_equal(pids.path(UInt32(41)), "/usr/bin/true")
    assert_equal(" ".join(runner.calls()[0].argv), "/bin/ps -ww -o comm= -p 41")
    runner.then(_ps_says(1, ""))
    assert_equal(_path_error(pids, UInt32(42)), PidInfoError(UInt32(42), "no such process"))
    runner.then(_ps_says(0, "  \n"))
    assert_equal(_path_error(pids, UInt32(43)), PidInfoError(UInt32(43), "no such process"))
    runner.then(CommandOutput(Optional[Int32](), List[UInt8](), False))
    assert_equal(_path_error(pids, UInt32(44)), PidInfoError(UInt32(44), "no such process"))
    runner.then_error(RunError.empty())
    assert_equal(_path_error(pids, UInt32(45)), PidInfoError(UInt32(45), String(RunError.empty())))


# Proves the image of a pid on a Mac is the device and inode of the file at its path, and a path that cannot be looked at is an
# error naming the path. Catches an image taken from another file, or a failed lookup passed on as an image.
def test_the_mac_image_of_a_pid_is_the_identity_of_the_file_at_its_path() raises:
    var dir = scratch(test_tmpdir(), "launchd_procid_mac_image")
    var path = _file(dir, "exe", "abc")
    var runner = FakeCommandRunner()
    runner.then(_ps_says(0, path + "\n"))
    var pids = MacPidInfo[FakeCommandRunner](runner.copy())
    assert_equal(pids.image(UInt32(7)), _id_of(path))
    var gone = join(dir, "gone")
    runner.then(_ps_says(0, gone + "\n"))
    var refused = String()
    try:
        _ = pids.image(UInt32(8))
    except e:
        refused = String(e)
    assert_true(refused.startswith("process 8: " + gone + ": "))
    runner.then(_ps_says(1, ""))
    refused = String()
    try:
        _ = pids.image(UInt32(9))
    except e:
        refused = String(e)
    assert_equal(refused, "process 9: no such process")


# Proves a pid the system has no start time for is an error of that pid, never a time. Catches a missing process given a start
# time of zero.
def test_the_mac_start_time_of_a_pid_nothing_runs_is_an_error() raises:
    var pids = MacPidInfo[FakeCommandRunner](FakeCommandRunner())
    var refused = PidInfoError(UInt32(0), "no error")
    try:
        _ = pids.start_time(UInt32(4_000_000_000))
    except e:
        refused = e^
    assert_equal(refused.pid, UInt32(4_000_000_000))


# Proves a file identity is written as `(device, inode)`. Catches a message that swaps them.
def test_a_file_identity_is_written_as_device_and_inode() raises:
    assert_equal(String(FileId(3, 9)), "(3, 9)")


# Proves a digest of something that cannot be read as a file is an error naming the path and the system's words, after the
# identity checks passed. Catches a read error reported as a replaced file.
def test_a_digest_of_a_directory_is_an_error_naming_the_path() raises:
    var dir = scratch(test_tmpdir(), "launchd_procid_directory")
    var pids = FakePidInfo()
    pids.set(UInt32(7), dir, UInt64(1), _id_of(dir))
    var probe = _probe(pids, FakeFileIdentity())
    var refused = ObserveError.process(UInt32(0), "")
    try:
        _ = probe.exe_digest(UInt32(7))
    except e:
        refused = e^
    assert_true(_why(refused).startswith(dir + ": "))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
