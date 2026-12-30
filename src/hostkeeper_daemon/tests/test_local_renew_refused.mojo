# =============================================================================
# test_local_renew_refused.mojo -- `hostkeeper renew` in this build: it asks nothing of the daemon and says so.
# =============================================================================
#
# Not a port of a Rust test: the Rust `renew` asks the daemon through the enrollment's PKI directory (step H18's seam, see the
# header of local_renew.mojo), and crates/hostkeeper-daemon has no test of the refusal text. These tests state what the seam
# does today: the exit status, the text on the error stream by exact equality, and nothing on the output stream.
# Not ported: the renewal itself (step H18).
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_daemon.local_args import RenewArgs
from hostkeeper_daemon.local_renew import NOT_IMPLEMENTED, renew, renew_refused
from hostkeeper_daemon.settings import EXIT_FAILED
from hostkeeper_daemon.streams import Stream


# Proves `renew` writes the one refusal line to the error stream, nothing to the output stream, and exits with the refusal's
# status. Catches a renew that exits 0 as if it had renewed, or writes its refusal to the output stream.
def test_renew_says_it_is_not_implemented_and_exits_with_the_refusal_status() raises:
    var out = Stream.buffer()
    var err = Stream.buffer()
    var code = renew(RenewArgs(String("/pki")), out, err)
    assert_equal(Int(code), EXIT_FAILED)
    assert_equal(out.text(), String(""))
    assert_equal(
        err.text(),
        String("hostkeeper renew: refused: not_implemented: this build cannot ask the daemon to renew\n"),
    )


# Proves `renew_refused` names the token and the reason it is given, ends the line, and exits 1. Catches a refusal that drops the
# token or the reason, or that forgets the line end.
def test_renew_refused_names_the_token_and_the_reason() raises:
    var err = Stream.buffer()
    var code = renew_refused(err, String("no_such_token"), String("because"))
    assert_equal(Int(code), 1)
    assert_equal(err.text(), String("hostkeeper renew: refused: no_such_token: because\n"))
    assert_equal(String(NOT_IMPLEMENTED), String("not_implemented"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
