# =============================================================================
# test_grpc_status.mojo -- how a failed gRPC call is read, and the order the link says it did not run.
# =============================================================================
#
# The port of the four tests of crates/hostkeeper-link/src/grpc.rs. `refusal` is pure over the text komira raises: a
# `[grpc:<code>] <message>` is a status, any other text is a transport failure (komira raises the I/O failure of a call as plain
# text, where tonic carried it as the cause of a status). The three tests of grpc_reply.rs that read a reply of 1 MiB are ported
# in test_grpc_reply, over the testkit's gRPC stand-in on loopback: the bound is the HTTP client's `max_response_body_bytes`, set
# by grpc_call from `GRPC_REPLY_MAX`.
# =============================================================================

from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_config.daemon import DaemonConfig

from hostkeeper_steps.fakes import FakeClock

from hostkeeper_link._errors import ErrorKind
from hostkeeper_link.fakes import FakeLookup, RecordingLog
from hostkeeper_link.grpc import GrpcMtlsLink
from hostkeeper_link.grpc_call import refusal
from hostkeeper_link.names import Reason
from hostkeeper_link.ports import LinkError, ReplyFault, TrustFault
from hostkeeper_link.proto_map import Dropped
from hostkeeper_link.reach import Reach


def _status(code: Int, message: String) -> String:
    return "[grpc:" + String(code) + "] " + message


# Proves a status whose message is one token is the coordinator's refusal by that token whatever its code, and a message that is
# not a token is not one. Catches a refusal read by its code, or a sentence taken for a token.
def test_a_status_whose_message_is_one_token_is_the_coordinators_refusal() raises:
    for code in [7, 3, 13]:
        assert_equal(refusal(_status(code, "forbidden")), LinkError.refused(Reason.new("forbidden")))
    assert_equal(refusal(_status(7, "Forbidden: no")), LinkError.transport(ErrorKind.OTHER))


def _by_platform(linux: Int, macos: Int) -> Int:
    """`linux` on Linux, `macos` on a Mac: an error number the two number differently."""
    comptime if CompilationTarget.is_macos():
        return macos
    else:
        return linux


# Proves a failure with no status is a transport error of the kind its text names: a refused connect, a reset, a timeout, a
# response over the bound, and a certificate the handshake refused. Catches a transport failure read as a status or as one kind.
def test_a_failure_with_no_status_is_a_transport_error_of_its_kind() raises:
    var refused = String(_by_platform(111, 61))
    var reset = String(_by_platform(104, 54))
    assert_equal(
        refusal("TcpStream.connect: connect failed (errno=" + refused + ")"),
        LinkError.transport(ErrorKind.CONNECTION_REFUSED),
    )
    assert_equal(refusal("HttpError[IO_ERROR]: errno=" + reset), LinkError.transport(ErrorKind.CONNECTION_RESET))
    assert_equal(refusal("HttpError[TIMEOUT]: request timed out"), LinkError.transport(ErrorKind.TIMED_OUT))
    assert_equal(refusal("HttpError[BODY_TOO_LARGE]: response"), LinkError.bad_reply(ReplyFault.OVER_BOUND))
    assert_equal(
        refusal("TlsConnector.connect: handshake failed (s2n_errno=1, msg='Certificate is untrusted')"),
        LinkError.untrusted(TrustFault.SERVER_CERTIFICATE),
    )
    assert_equal(refusal("something else"), LinkError.transport(ErrorKind.OTHER))


# Proves a status with no token is read by its code: a reply that is no reply, one too large to read, a coordinator that does not
# serve gRPC, a time-out, and anything else a transport failure. Catches a code mapped to another error.
def test_a_status_with_no_token_is_read_by_its_code() raises:
    assert_equal(refusal(_status(13, "")), LinkError.bad_reply(ReplyFault.MALFORMED))
    assert_equal(refusal(_status(11, "")), LinkError.bad_reply(ReplyFault.OVER_BOUND))
    assert_equal(refusal(_status(12, "")), LinkError.transport(ErrorKind.UNSUPPORTED))
    assert_equal(refusal(_status(4, "")), LinkError.transport(ErrorKind.TIMED_OUT))
    assert_equal(refusal(_status(14, "")), LinkError.transport(ErrorKind.OTHER))
    assert_equal(refusal(_status(2, "")), LinkError.transport(ErrorKind.OTHER))


def _link(log: RecordingLog) raises -> GrpcMtlsLink[FakeLookup, RecordingLog, FakeClock]:
    var config = DaemonConfig.parse(
        "coordinator = \"https://coordinator.example.com:8443\"\nca_sha256 = \"" + String("ab") * 32 + "\"\n"
        "release_channel = \"https://releases.example.com\"\n\n[trusted_signers]\norganisation = \"komira-ai\"\n"
        "workflow = \".github/workflows/release.yml\"\nrefs = [\"refs/tags/*\"]\nhosted_runner = true\n"
    )
    var reach = Reach[FakeLookup, RecordingLog].new(config, FakeLookup(), log.copy())
    return GrpcMtlsLink[FakeLookup, RecordingLog, FakeClock](config, "pki", reach^, FakeClock(), log.copy())


def _line(what: String, why: String) -> String:
    return "error: the coordinator's " + what + " is not run: " + why


# Proves an order the daemon does not run is logged once, again when it changes, and again after a response that has none (the
# same order coming back is then new); a response with none logs nothing. Catches a line at every heartbeat or a change unseen.
def test_an_order_not_run_is_logged_once_and_again_when_it_changes() raises:
    var log = RecordingLog()
    var link = _link(log)
    link.note(None)
    assert_equal(len(log.lines()), 0)
    link.note(Optional[Dropped](Dropped("order \"o-1\"", "a reason")))
    link.note(Optional[Dropped](Dropped("order \"o-1\"", "a reason")))
    link.note(Optional[Dropped](Dropped("order \"o-2\"", "a reason")))
    link.note(None)
    link.note(Optional[Dropped](Dropped("order \"o-2\"", "a reason")))
    var lines = log.lines()
    assert_equal(len(lines), 3)
    assert_equal(lines[0], _line("order \"o-1\"", "a reason"))
    assert_equal(lines[1], _line("order \"o-2\"", "a reason"))
    assert_equal(lines[2], _line("order \"o-2\"", "a reason"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
