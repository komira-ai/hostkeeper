# =============================================================================
# test_trust.mojo -- reading a file the host trusts.
#
# The port of crates/hostkeeper-config/tests/trust.rs, with the same names: a_file_of_the_trusted_account_is_read,
# a_file_of_another_account_is_not, a_file_others_can_write_is_not_read,
# a_link_a_directory_and_a_missing_file_are_not_read, a_named_pipe_is_refused_and_not_waited_for and
# a_directory_is_trusted_when_its_account_alone_can_write_it. Every case of the Rust tests is here; the Rust `matches!` of a
# variant is the `kind` of the error.
#
# New in the Mojo port: the octal text of a mode, and a file of more than one read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import chmod, geteuid, join, mkdir, mkfifo, symlink

from hostkeeper_pxe._sys import write_bytes
from hostkeeper_pxe.testing import bytes_of, scratch
from hostkeeper_pxe.trust import TrustError, check_dir, read_trusted


def _file(dir: String, name: String, contents: String, mode: Int) raises -> String:
    var path = join(dir, name)
    write_bytes(path, bytes_of(contents))
    chmod(path, mode)
    return path^


def _dir(dir: String, name: String, mode: Int) raises -> String:
    var path = join(dir, name)
    mkdir(path)
    chmod(path, mode)
    return path^


def _read_refusal(path: String, uid: UInt32) raises -> TrustError:
    try:
        _ = read_trusted(path, uid)
    except e:
        return e^
    raise Error("the read was not refused")


def _dir_refusal(path: String, uid: UInt32) raises -> TrustError:
    try:
        check_dir(path, uid)
    except e:
        return e^
    raise Error("the check was not refused")


def test_a_file_of_the_trusted_account_is_read() raises:
    """Proves a file the trusted account owns and nobody else can write is read. Catches such a file not being read."""
    var dir = scratch("trust-ok")
    var me = geteuid()
    var modes = List[Int]()
    modes.append(0o644)
    modes.append(0o600)
    modes.append(0o444)
    modes.append(0o755)
    for mode in modes:
        var file = _file(dir, "f", "contents", mode)
        assert_true(read_trusted(file, me) == bytes_of("contents"))
        chmod(file, 0o600)


def test_a_file_of_another_account_is_not() raises:
    """Proves a file of another owner is not read, and the refusal says whose it is. Catches a file of another owner being
    read."""
    var dir = scratch("trust-owner")
    var file = _file(dir, "f", "x", 0o644)
    var me = geteuid()
    var error = _read_refusal(file, me + 1)
    assert_equal(error.kind, TrustError.OWNER)
    assert_equal(error.found, me)
    assert_equal(error.wanted, me + 1)
    assert_equal(
        String(error), "owned by uid " + String(me) + ", not the trusted uid " + String(me + 1)
    )


def test_a_file_others_can_write_is_not_read() raises:
    """Proves a file that the group or others can write is not read, by group, by others, and by both. Catches a file others
    can write being read."""
    var dir = scratch("trust-mode")
    var modes = List[Int]()
    modes.append(0o620)
    modes.append(0o602)
    modes.append(0o666)
    modes.append(0o775)
    for mode in modes:
        var file = _file(dir, "f", "x", mode)
        var error = _read_refusal(file, geteuid())
        assert_equal(error.kind, TrustError.WRITABLE)
        assert_equal(Int(error.mode), mode)
        chmod(file, 0o600)
    assert_true("666" in String(TrustError.writable(0o666)))
    assert_equal(String(TrustError.writable(0o666)), "mode 666 lets the group or others write it")
    assert_equal(String(TrustError.writable(0)), "mode 0 lets the group or others write it")


def test_a_link_a_directory_and_a_missing_file_are_not_read() raises:
    """Proves a link is not followed, a directory is not read as a file, and a missing file is an I/O error that says so.
    Catches a link being followed, a directory read as a file, and a missing file reported as anything but an I/O error."""
    var dir = scratch("trust-kind")
    var file = _file(dir, "f", "x", 0o644)
    var link = join(dir, "link")
    symlink(file, link)
    var me = geteuid()
    assert_equal(_read_refusal(link, me).kind, TrustError.IO)
    assert_equal(_read_refusal(dir, me).kind, TrustError.NOT_REGULAR)
    var missing = _read_refusal(join(dir, "missing"), me)
    assert_equal(missing.kind, TrustError.IO)
    assert_equal(missing.io.kind, 0)
    assert_equal(String(missing), "No such file or directory (os error 2)")
    assert_true("regular" in String(TrustError.not_regular()))


def test_a_named_pipe_is_refused_and_not_waited_for() raises:
    """Proves opening a named pipe nobody writes does not block, and it is refused as not a regular file. Catches a pipe being
    waited on."""
    var dir = scratch("trust-pipe")
    var pipe = join(dir, "pipe")
    mkfifo(pipe, 0o644)
    assert_equal(_read_refusal(pipe, geteuid()).kind, TrustError.NOT_REGULAR)


def test_a_directory_is_trusted_when_its_account_alone_can_write_it() raises:
    """Proves a directory is trusted when its account alone can write it, and a loose directory, a file, a link and a missing
    path are not. Catches a directory that others can write, a file, a link and a missing path being trusted."""
    var scratch_dir = scratch("trust-dir")
    var me = geteuid()
    var dir = _dir(scratch_dir, "d", 0o755)
    check_dir(dir, me)
    assert_equal(_dir_refusal(dir, me + 1).kind, TrustError.OWNER)
    var modes = List[Int]()
    modes.append(0o775)
    modes.append(0o757)
    modes.append(0o777)
    for mode in modes:
        var loose = _dir(scratch_dir, "loose-" + String(mode), mode)
        assert_equal(_dir_refusal(loose, me).kind, TrustError.WRITABLE)
    var file = _file(scratch_dir, "f", "x", 0o644)
    assert_equal(_dir_refusal(file, me).kind, TrustError.NOT_DIRECTORY)
    var link = join(scratch_dir, "link")
    symlink(dir, link)
    assert_equal(_dir_refusal(link, me).kind, TrustError.NOT_DIRECTORY)
    assert_equal(_dir_refusal(join(scratch_dir, "missing"), me).kind, TrustError.IO)
    assert_true("directory" in String(TrustError.not_directory()))


def test_a_file_of_many_reads_is_read_whole() raises:
    """Proves a file larger than one read is read whole. Catches a read that stops at its first chunk."""
    var dir = scratch("trust-big")
    var body = List[UInt8](length=200_000, fill=UInt8(9))
    var path = join(dir, "big")
    write_bytes(path, body)
    chmod(path, 0o644)
    assert_true(read_trusted(path, geteuid()) == body)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
