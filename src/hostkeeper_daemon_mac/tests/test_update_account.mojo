# =============================================================================
# test_update_account.mojo -- the update-account file in a scratch directory, owned by the test's own user (the owner the reader
# is told to want, or told not to).
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/update_account_tests.rs, the tests of the reader: a_good_file_reads_back,
# the_lines_may_come_in_either_order_with_blank_lines_and_no_last_newline, a_debug_print_of_the_account_withholds_the_password,
# a_file_of_another_owner_is_refused, a_file_of_another_mode_is_refused, a_symbolic_link_is_refused,
# a_directory_or_a_pipe_is_refused, a_missing_or_unopenable_file_is_named_so, a_file_of_the_cap_reads_and_one_byte_more_is_refused
# and a_malformed_file_is_refused_by_line_number_alone. The three tests of the update call (`run`) are not ported with it.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_mac.update_account import MAX_BYTES, Problem, UpdateAccount, UpdateAccountError
from hostkeeper_install._sys import mkfifo
from hostkeeper_steps._sys import chmod, geteuid, join, mkdir, symlink, write_atomic
from hostkeeper_steps.fakes import keeps_mode_bits, scratch

comptime NAME = "update-account"


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _password() -> List[UInt8]:
    """A password with bytes an argument list, a shell or a log line would treat specially, and an `=`."""
    var out = _bytes('Pa ss=w"rd$1\\')
    out.append(UInt8(1))
    return out^


def _good() -> List[UInt8]:
    var text = _bytes("name=hkupdate\npassword=")
    text.extend(_password())
    text.append(UInt8(ord("\n")))
    return text^


def _file(dir: String, bytes: List[UInt8], mode: Int) raises -> String:
    write_atomic(dir, NAME, Span(bytes))
    chmod(join(dir, NAME), mode)
    return join(dir, NAME)


def _same(left: List[UInt8], right: List[UInt8]) -> Bool:
    if len(left) != len(right):
        return False
    for i in range(len(left)):
        if left[i] != right[i]:
            return False
    return True


def _refusal(path: String, owner: UInt32) raises -> UpdateAccountError:
    try:
        _ = UpdateAccount.read(path, owner)
    except e:
        return e^
    raise Error("the file was read")


def _refused(bytes: List[UInt8]) raises -> String:
    """What reading `bytes` (mode 0600, the test's own user) is refused with, without the path."""
    var dir = scratch(test_tmpdir(), "update_account_refused")
    var path = _file(dir, bytes, 0o600)
    var text = String(_refusal(path, geteuid()))
    var prefix = "the update-account file " + path + " "
    assert_true(text.startswith(prefix))
    return String(text[byte=prefix.byte_length() : text.byte_length()])


# Proves a good file reads back exactly: the name, and the password byte for byte (an `=` in it kept, nothing trimmed). Catches a
# value cut at its first `=` or trimmed.
def test_a_good_file_reads_back() raises:
    var dir = scratch(test_tmpdir(), "update_account_good")
    var account = UpdateAccount.read(_file(dir, _good(), 0o600), geteuid())
    assert_equal(account.name(), "hkupdate")
    assert_true(_same(account.password(), _password()))


# Proves the order of the lines, a blank line or a missing last newline do not matter. Catches a reader that needs the name first.
def test_the_lines_may_come_in_either_order_with_blank_lines_and_no_last_newline() raises:
    var dir = scratch(test_tmpdir(), "update_account_order")
    var path = _file(dir, _bytes("\npassword=pw\n\nname=up.date_1-x"), 0o600)
    var account = UpdateAccount.read(path, geteuid())
    assert_equal(account.name(), "up.date_1-x")
    assert_true(_same(account.password(), _bytes("pw")))


# Proves a debug print of the account holds no byte of the password. Catches a print of the account that shows it.
def test_a_debug_print_of_the_account_withholds_the_password() raises:
    var dir = scratch(test_tmpdir(), "update_account_debug")
    var account = UpdateAccount.read(_file(dir, _good(), 0o600), geteuid())
    assert_equal(String(account), 'UpdateAccount { name: "hkupdate", password: Password(withheld) }')


# Proves a file of another owner is not read: the error names the owner found and the one wanted, and holds nothing of the file.
# Catches a file of another owner being read.
def test_a_file_of_another_owner_is_refused() raises:
    var dir = scratch(test_tmpdir(), "update_account_owner")
    var path = _file(dir, _good(), 0o600)
    var other = geteuid() + 1
    var error = _refusal(path, other)
    assert_equal(error.problem.kind, Problem.OWNER)
    assert_equal(error.problem.found, geteuid())
    assert_equal(error.problem.wanted, other)
    assert_equal(
        String(error),
        "the update-account file " + path + " is owned by uid " + String(geteuid()) + ", not uid " + String(other),
    )


# Proves a mode other than 0600 is not read: one others or the group may read, one its owner may not write, one with more bits for
# its owner, and 0600 with the setuid bit. Catches a mode other than 0600 being read.
def test_a_file_of_another_mode_is_refused() raises:
    var modes = List[Int]()
    modes.append(0o644)
    modes.append(0o640)
    modes.append(0o400)
    modes.append(0o700)
    modes.append(0o4600)
    var shown = List[String]()
    shown.append("0644")
    shown.append("0640")
    shown.append("0400")
    shown.append("0700")
    shown.append("4600")
    # A file system that drops the setuid bit (a farm Mac does) cannot show that mode.
    var kept = keeps_mode_bits(scratch(test_tmpdir(), "update_account_mode_probe"), 0o4600)
    for i in range(len(modes)):
        if modes[i] == 0o4600 and not kept:
            continue
        var dir = scratch(test_tmpdir(), "update_account_mode")
        var path = _file(dir, _good(), modes[i])
        assert_equal(
            String(_refusal(path, geteuid())),
            "the update-account file " + path + " has mode " + shown[i] + ", not 0600",
        )


# Proves a link is not followed: a link to a good file is refused as a link. Catches a link being followed.
def test_a_symbolic_link_is_refused() raises:
    var dir = scratch(test_tmpdir(), "update_account_link")
    var target = _file(dir, _good(), 0o600)
    var link = join(dir, "link")
    symlink(target, link)
    assert_equal(String(_refusal(link, geteuid())), "the update-account file " + link + " is a symbolic link")


# Proves what is not a regular file is not read, and a pipe holds nothing up: a directory and a named pipe, each of the test's own
# user. Catches a pipe holding the read.
def test_a_directory_or_a_pipe_is_refused() raises:
    var dir = scratch(test_tmpdir(), "update_account_kinds")
    var directory = join(dir, "directory")
    mkdir(directory)
    var pipe = join(dir, "pipe")
    mkfifo(pipe, 0o600)
    for path in [directory, pipe]:
        var error = _refusal(path, geteuid())
        assert_equal(error.problem.kind, Problem.NOT_REGULAR)
        assert_equal(String(error), "the update-account file " + path + " is not a regular file")


# Proves a missing file is named so, and a path under a file says it could not be read. Catches a missing file taken for another
# problem.
def test_a_missing_or_unopenable_file_is_named_so() raises:
    var dir = scratch(test_tmpdir(), "update_account_missing")
    var missing = join(dir, NAME)
    var error = _refusal(missing, geteuid())
    assert_equal(error.problem.kind, Problem.MISSING)
    assert_equal(String(error), "the update-account file " + missing + " is missing")
    var under_a_file = join(_file(dir, List[UInt8](), 0o600), NAME)
    assert_equal(
        String(_refusal(under_a_file, geteuid())),
        "the update-account file " + under_a_file + " could not be read: not a directory",
    )


# Proves the size cap is not off by one: a good file of exactly MAX_BYTES reads, one byte more is refused. Catches a cap off by one.
def test_a_file_of_the_cap_reads_and_one_byte_more_is_refused() raises:
    var head = _bytes("name=hkupdate\npassword=")
    var text = head.copy()
    while len(text) < MAX_BYTES:
        text.append(UInt8(ord("p")))
    var dir = scratch(test_tmpdir(), "update_account_cap")
    var account = UpdateAccount.read(_file(dir, text, 0o600), geteuid())
    assert_equal(len(account.password()) + len(head), len(text))
    text.append(UInt8(ord("p")))
    assert_equal(_refused(text), "is larger than 4096 bytes")


# Proves a malformed file is refused with no byte of it in the error: each fault of a line is named by its number alone, and a file
# with no name or no password is refused. Catches a malformed file read, or an error holding a byte of it.
def test_a_malformed_file_is_refused_by_line_number_alone() raises:
    assert_equal(_refused(_bytes("")), "has no name line")
    assert_equal(_refused(_bytes("\n\n")), "has no name line")
    assert_equal(_refused(_bytes("name=hkupdate\n")), "has no password line")
    assert_equal(_refused(_bytes("password=Pa ss\n")), "has no name line")
    assert_equal(_refused(_bytes("name=hkupdate\nPa ss\n")), "line 2 is not key=value")
    assert_equal(_refused(_bytes("name=hkupdate\nPassword=Pa ss\n")), "line 2 has a key other than name and password")
    assert_equal(_refused(_bytes("name=a\nname=b\npassword=Pa ss\n")), "line 2 repeats a key")
    assert_equal(_refused(_bytes("password=Pa ss\nname=a\npassword=Pa ss\n")), "line 3 repeats a key")
    assert_equal(_refused(_bytes("name=-rf\npassword=Pa ss\n")), "line 1 has a name that is not an account name")
    assert_equal(_refused(_bytes("name=a b\npassword=Pa ss\n")), "line 1 has a name that is not an account name")
    assert_equal(_refused(_bytes("name=hkupdate\npassword=\n")), "line 2 has an empty password")
    assert_equal(_refused(_bytes("name=\npassword=Pa ss\n")), "line 1 has a name that is not an account name")


# Proves the other words a refusal reads in: the reasons an open or a read fails other than a missing file or a link, and a mode
# written with leading zeros. Catches a kind of error worded as another.
def test_the_words_of_the_other_problems() raises:
    var unreadable = Problem(Problem.UNREADABLE)
    unreadable.io_kind = 1
    assert_equal(String(unreadable), "could not be read: permission denied")
    unreadable.io_kind = 2
    assert_equal(String(unreadable), "could not be read: entity already exists")
    unreadable.io_kind = 3
    assert_equal(String(unreadable), "could not be read: invalid input parameter")
    unreadable.io_kind = 4
    assert_equal(String(unreadable), "could not be read: invalid data")
    unreadable.io_kind = 5
    assert_equal(String(unreadable), "could not be read: invalid filename")
    unreadable.io_kind = 6
    assert_equal(String(unreadable), "could not be read: is a directory")
    unreadable.io_kind = 0
    assert_equal(String(unreadable), "could not be read: entity not found")
    unreadable.io_kind = 8
    assert_equal(String(unreadable), "could not be read: other error")
    var mode = Problem(Problem.MODE_WRONG)
    assert_equal(String(mode), "has mode 0000, not 0600")
    mode.mode = 0o10
    assert_equal(String(mode), "has mode 0010, not 0600")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
