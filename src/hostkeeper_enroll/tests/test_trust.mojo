# =============================================================================
# test_trust.mojo -- reading a file the host trusts.
# =============================================================================
#
# The tests of crates/hostkeeper-config/tests/trust.rs, for the port of that
# module in this package (trust.mojo): a file of the trusted account that only it
# can write is read; another owner, a mode the group or others can write, a link,
# a directory, a named pipe and a missing file are not, each with the Rust text.
# The trusted account of every test is the one running it; "another account" is
# the next uid, which no file here belongs to.
# =============================================================================

from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_steps._sys import IoError, chmod, geteuid, join, mkdir_p, mkfifo, symlink
from hostkeeper_steps.fakes import scratch

from hostkeeper_enroll.fakes import write_text
from hostkeeper_enroll.trust import TrustError, check_dir, read_trusted


def _refused_read(path: String, uid: UInt32) raises -> TrustError:
    """The refusal of `read_trusted`; an error here when the file is read."""
    try:
        _ = read_trusted(path, uid)
    except e:
        return e.copy()
    raise Error("the file was read: " + path)


def _refused_dir(path: String, uid: UInt32) raises -> TrustError:
    """The refusal of `check_dir`; an error here when the directory is trusted."""
    try:
        check_dir(path, uid)
    except e:
        return e.copy()
    raise Error("the directory was trusted: " + path)


def _text_of(bytes: List[UInt8]) -> String:
    return String(unsafe_from_utf8=Span(bytes))


def _dir(parent: String, name: String, mode: Int) raises -> String:
    var path = join(parent, name)
    mkdir_p(path)
    chmod(path, mode)
    return path^


# Proves a file the trusted account owns and nobody else can write is read, whatever its read and execute bits. Catches a
# file of the trusted account not being read.
def test_a_file_of_the_trusted_account_closed_to_others_is_read() raises:
    var dir = scratch(test_tmpdir(), "trust_ok")
    var me = geteuid()
    for mode in [0o644, 0o600, 0o444, 0o755]:
        var path = join(dir, "f")
        write_text(path, "contents", 0o600)
        chmod(path, mode)
        assert_equal(_text_of(read_trusted(path, me)), "contents", msg=String(mode))
        chmod(path, 0o600)


# Proves a file of another owner is refused, naming the uid it has and the one that was trusted. Catches a file of another
# account being read, and a refusal that does not say whose the file is.
def test_a_file_of_another_account_is_refused_with_both_uids() raises:
    var dir = scratch(test_tmpdir(), "trust_owner")
    var path = join(dir, "f")
    write_text(path, "x", 0o644)
    var me = geteuid()
    var refused = _refused_read(path, me + 1)
    assert_true(refused.kind == TrustError.OWNER)
    assert_true(refused.found == me and refused.wanted == me + 1)
    assert_equal(String(refused), "owned by uid " + String(me) + ", not the trusted uid " + String(me + 1))


# Proves a file the group or others can write is refused, by group, by others and by both, with its mode in octal. Catches a
# writable file being read.
def test_a_file_the_group_can_write_is_refused_with_its_mode() raises:
    var dir = scratch(test_tmpdir(), "trust_mode")
    var me = geteuid()
    for mode in [0o620, 0o602, 0o666, 0o775]:
        var path = join(dir, "f")
        write_text(path, "x", 0o600)
        chmod(path, mode)
        var refused = _refused_read(path, me)
        assert_true(refused.kind == TrustError.WRITABLE, msg=String(mode))
        assert_equal(refused.mode, mode)
        chmod(path, 0o600)
    var path = join(dir, "g")
    write_text(path, "x", 0o600)
    chmod(path, 0o666)
    assert_equal(String(_refused_read(path, me)), "mode 666 lets the group or others write it")
    assert_equal(String(TrustError.writable(0o620)), "mode 620 lets the group or others write it")


# Proves a link at the end of the path is not followed: the open is refused as a link loop. Catches a link to a trusted file
# being read through, which lets another account point the daemon at a file of its choosing.
def test_a_link_is_not_followed() raises:
    var dir = scratch(test_tmpdir(), "trust_link")
    var file = join(dir, "f")
    write_text(file, "x", 0o644)
    var link = join(dir, "link")
    symlink(file, link)
    var refused = _refused_read(link, geteuid())
    assert_true(refused.kind == TrustError.IO)
    # ELOOP is 40 on Linux and 62 on a Mac.
    comptime if CompilationTarget.is_macos():
        assert_equal(String(refused), "Too many levels of symbolic links (os error 62)")
    else:
        assert_equal(String(refused), "Too many levels of symbolic links (os error 40)")
    assert_true(refused.cause.is_link_loop())


# Proves a directory, which opens for reading, is not a regular file, and a named pipe is refused without being waited for.
# Catches a directory read as a file, and the daemon blocking on a pipe nobody writes.
def test_a_directory_and_a_named_pipe_are_not_regular_files() raises:
    var dir = scratch(test_tmpdir(), "trust_kind")
    var me = geteuid()
    var refused = _refused_read(dir, me)
    assert_true(refused.kind == TrustError.NOT_REGULAR)
    assert_equal(String(refused), "not a regular file")
    var pipe = join(dir, "pipe")
    mkfifo(pipe, 0o600)
    assert_true(_refused_read(pipe, me).kind == TrustError.NOT_REGULAR)


# Proves a directory is trusted when its account alone can write it, and not when another account owns it, when others can
# write it, when it is a file or a link to a directory, or when it is not there. Catches each of those being trusted.
def test_a_directory_of_the_trusted_account_passes_check_dir() raises:
    var dir = scratch(test_tmpdir(), "trust_dir")
    var me = geteuid()
    var trusted = _dir(dir, "d", 0o755)
    check_dir(trusted, me)
    var other = _refused_dir(trusted, me + 1)
    assert_true(other.kind == TrustError.OWNER)
    for mode in [0o775, 0o757, 0o777]:
        var loose = _dir(dir, "loose", mode)
        assert_true(_refused_dir(loose, me).kind == TrustError.WRITABLE, msg=String(mode))
        chmod(loose, 0o700)
    var file = join(dir, "f")
    write_text(file, "x", 0o644)
    var not_dir = _refused_dir(file, me)
    assert_true(not_dir.kind == TrustError.NOT_DIRECTORY)
    assert_equal(String(not_dir), "not a directory")
    var link = join(dir, "link")
    symlink(trusted, link)
    assert_true(_refused_dir(link, me).kind == TrustError.NOT_DIRECTORY)
    assert_true(_refused_dir(join(dir, "missing"), me).kind == TrustError.IO)


# Proves a missing file is an I/O error of the kind NotFound with the operating system's text. Catches a missing file
# reported as anything but an error that says so.
def test_a_missing_file_is_an_io_error_with_its_text() raises:
    var dir = scratch(test_tmpdir(), "trust_missing")
    var refused = _refused_read(join(dir, "missing"), geteuid())
    assert_true(refused.kind == TrustError.IO)
    assert_true(refused.cause.kind == IoError.NOT_FOUND)
    assert_equal(String(refused), "No such file or directory (os error 2)")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
