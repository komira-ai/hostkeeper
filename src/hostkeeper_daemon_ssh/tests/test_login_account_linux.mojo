# =============================================================================
# test_login_account_linux.mojo -- the account of a Linux host: the root line of a passwd file, and what an account error says.
# =============================================================================
#
# Ports the tests of crates/hostkeeper-daemon/src/login_account_tests.rs that run `LinuxRoot` over a passwd file in a scratch
# directory, and the one that reads an `AccountError` as its reason. No real passwd file is read.
#
# Ported: linux_takes_the_root_line_of_the_passwd_file, linux_refuses_a_passwd_file_with_no_usable_root_line,
# linux_fails_when_the_passwd_file_cannot_be_read, an_account_error_reads_as_its_reason.
# Not ported: nothing of this group. The other tests of login_account_tests.rs are in test_login_account_mac.mojo and
# test_login_account_dscl.mojo.
#
# Deviations from the Rust: the Rust compares `LinuxRoot::host().passwd` (a `PathBuf`) with `/etc/passwd`; this compares the field
# `passwd` (a `String`) with `PASSWD`. The Rust `io::Error` text of a file that is not there is read from `fs::read_to_string`; this
# reads it from `hostkeeper_steps._sys.read_text`, whose `IoError` has the same text (`No such file or directory (os error 2)`).
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import join, read_text, write_private
from hostkeeper_steps.fakes import scratch

from hostkeeper_daemon_ssh.login_account import PASSWD, Account, AccountError, LinuxRoot
from hostkeeper_daemon_ssh.testing_tools import account_error


def _linux(dir: String, text: String) raises -> LinuxRoot:
    """The source of a passwd file with `text`, written in `dir`."""
    var path = join(dir, "passwd")
    write_private(path, text.as_bytes())
    return LinuxRoot(path)


@fieldwise_init
struct _Case(Copyable, Movable):
    var text: String
    var reason: String


# Proves the root line of a passwd file gives root's group and home, whatever lines come before it, and the host's source reads
# `/etc/passwd`. Catches a source that takes the first line, or a line that is not root's, or one that reads another file.
def test_linux_takes_the_root_line_of_the_passwd_file() raises:
    var dir = scratch(test_tmpdir(), "la_root")
    var source = _linux(
        dir, "daemon:x:1:1:daemon:/usr/sbin:/usr/sbin/nologin\nroot:x:0:0:root:/root:/bin/bash\n"
    )
    assert_equal(source.login_account(), Account("root", 0, 0, "/root"))
    assert_equal(LinuxRoot.host().passwd, PASSWD)
    assert_equal(PASSWD, "/etc/passwd")


# Proves a passwd file with no root line, or whose root line is not a uid 0 account with an absolute home, is refused (the host has
# no account to take), each with its reason. Catches a root line taken with a uid that is not 0, a relative home, a short line or a
# uid or gid that is not a number, and a refusal that carries the wrong reason.
def test_linux_refuses_a_passwd_file_with_no_usable_root_line() raises:
    var dir = scratch(test_tmpdir(), "la_no_root")
    var missing = "the passwd file has no root account"
    var broken = "the root line of the passwd file is not name:password:uid:gid:gecos:home:shell with uid 0 and an absolute home"
    var cases = List[_Case]()
    cases.append(_Case("daemon:x:1:1::/:/bin/sh\n", missing.copy()))
    cases.append(_Case("", missing.copy()))
    cases.append(_Case("root:x:0\n", broken.copy()))
    cases.append(_Case("root:x:one:0:root:/root:/bin/sh\n", broken.copy()))
    cases.append(_Case("root:x:0:zero:root:/root:/bin/sh\n", broken.copy()))
    cases.append(_Case("root:x:1:0:root:/root:/bin/sh\n", broken.copy()))
    cases.append(_Case("root:x:0:0:root:root:/bin/sh\n", broken.copy()))
    for c in cases:
        var error = account_error(_linux(dir, c.text))
        assert_equal(error, AccountError.refused(c.reason), c.text)


# Proves a passwd file that cannot be read fails (the next set tries again) and says which file and why. Catches a missing file
# that is refused, or a reason that leaves out the path or the system's text.
def test_linux_fails_when_the_passwd_file_cannot_be_read() raises:
    var dir = scratch(test_tmpdir(), "la_unreadable")
    var path = join(dir, "missing")
    var why = String()
    try:
        _ = read_text(path)
    except e:
        why = String(e)
    assert_true(why.byte_length() > 0)
    var error = account_error(LinuxRoot(path))
    assert_equal(error, AccountError.failed("cannot read the passwd file " + path + ": " + why))


# Proves the two kinds of error are told apart and read as their reason. Catches an error whose text carries its kind, and a
# refusal that equals a failure with the same reason.
def test_an_account_error_reads_as_its_reason() raises:
    assert_equal(String(AccountError.refused("no")), "no")
    assert_equal(String(AccountError.failed("later")), "later")
    assert_true(AccountError.refused("x") != AccountError.failed("x"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
