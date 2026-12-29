# =============================================================================
# test_download.mojo -- one HTTPS GET into a writer, through the daemon's `Transport`.
#
# The port of the unit test of crates/hostkeeper-pxe/src/download.rs, with the same name:
# a_download_writes_only_a_2xx_body_within_its_cap. Every assertion of the Rust test is here.
#
# New in the Mojo port: a body that fails midway, and a write that fails, each told by the error that `download` raises.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_package.ports import NetError
from hostkeeper_steps._sys import IoError

from hostkeeper_pxe.copy import BytesSink
from hostkeeper_pxe.download import DownloadError, download
from hostkeeper_pxe.testing import FakeTransport, Failing, Serve, bytes_of, sha256_hex, timeouts


def _refusal(transport: FakeTransport, path: String, cap: UInt64, mut out: BytesSink) raises -> String:
    """The text `download` of `https://r.example/<path>` raises."""
    var text = String("not refused")
    try:
        _ = download(transport, "https://r.example/" + path, timeouts(), cap, out)
    except e:
        text = String(e)
    return text


def test_a_download_writes_only_a_2xx_body_within_its_cap() raises:
    """Proves a 200's body is written and measured; that a 404 and a 302 are refused by their status with nothing written; that
    no connection is the transport's error; and that a body over the cap is refused. Catches an error page saved as a boot
    file, and a redirect body taken for the asset."""
    var transport = FakeTransport()
    transport.route("https://r.example/ok", Serve.body(bytes_of("body")))
    transport.route("https://r.example/gone", Serve.of_status(404))
    transport.route("https://r.example/moved", Serve.of_status(302))
    transport.route("https://r.example/down", Serve.fail(NetError.connect()))
    var out = BytesSink()
    var got = download(transport, "https://r.example/ok", timeouts(), 10, out)
    assert_equal(got.bytes, UInt64(4))
    assert_equal(got.sha256, sha256_hex(bytes_of("body")))
    assert_true(out.data == bytes_of("body"))
    var cases = List[Tuple[String, String]]()
    cases.append(("gone", "the server answered with status 404"))
    cases.append(("moved", "the server answered with status 302"))
    cases.append(("down", "could not connect, or the request was not answered"))
    for scenario in cases:
        var nothing = BytesSink()
        assert_equal(_refusal(transport, scenario[0], 10, nothing), scenario[1])
        assert_equal(len(nothing.data), 0)
    var large = BytesSink()
    assert_equal(_refusal(transport, "ok", 3, large), "more than 3 bytes")


def test_a_body_that_fails_and_a_write_that_fails_are_told_by_their_own_error() raises:
    """Proves a body that breaks after some bytes is a body error carrying the transport's text, and a writer that fails is a
    body error carrying the disk's. Catches a failed transfer that is reported as a short, whole file."""
    var transport = FakeTransport()
    transport.route("https://r.example/broken", Serve.broken(bytes_of("abc")))
    transport.route("https://r.example/ok", Serve.body(bytes_of("body")))
    var out = BytesSink()
    assert_equal(_refusal(transport, "broken", 10, out), "connection reset")
    assert_equal(len(out.data), 3)
    var full = Failing.writes(IoError.os(28))
    var refused = Optional[DownloadError]()
    try:
        _ = download(transport, "https://r.example/ok", timeouts(), 10, full)
    except e:
        refused = Optional[DownloadError](e.copy())
    assert_true(Bool(refused))
    assert_equal(refused.value().kind, DownloadError.BODY)
    assert_equal(String(refused.value()), String(IoError.os(28)))
    assert_equal(len(transport.asked()), 2)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
