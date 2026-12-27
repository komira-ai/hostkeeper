# =============================================================================
# test_ports.mojo -- the two ports of the package and the data that crosses them: `Fetcher` and `Sink`, `Verifier`, the
# request of a store, the deadline on the injected clock, and the origin of a URL.
# =============================================================================
#
# The port of `each_error_reads_as_what_happened` and `a_deadline_of_another_or_an_unknown_boot_has_no_time_left` of
# crates/hostkeeper-package/src/crate_tests.rs, with the same names, and of the part of
# `a_request_does_not_show_its_credential` (src/net_request_tests.rs) that is the request's own (its written form and the
# fields of `Request.plain`); the rest of that file is the network adapter's.
#
# Rust's `Debug` of a `Request` is its `write_to` here: it writes the URL and the settings, and the credential as
# `<redacted>`. A trait object (`&mut dyn Sink`) is a type parameter (`get[S: Sink]`), and the default method of the
# `Fetcher` trait (`get_request`) is the trait's own default.
#
# New in the Mojo port: `url_origin` (which Rust tests only through the stores), the default `get_request`, `after`, the
# sink's contract (`begin` once, then `chunk`, each ending the transfer by raising `Stop`), and a verifier through its port.
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.daemon import Sha256Hex
from hostkeeper_package.fakes import bytes_of, signers, stamp_at
from hostkeeper_package.ports import (
    Attest,
    Attested,
    CommitId,
    Fetcher,
    Got,
    Limit,
    NetError,
    Request,
    Sink,
    SourceRef,
    Stop,
    Url,
    Verifier,
    VerifyError,
    after,
    url_origin,
    remaining_secs,
)
from hostkeeper_steps.clock import Stamp
from hostkeeper_steps.fakes import FakeClock

comptime URL = "https://releases.example/svc/svc-1.tar.zst"
comptime COMMIT = "0123456789abcdef0123456789abcdef01234567"


struct _Collect(Sink, Movable):
    """A sink that keeps what it is given and refuses the chunk after `accept` chunks."""

    var length: Optional[UInt64]
    var began: Int
    var bytes: List[UInt8]
    var accept: Int

    def __init__(out self, accept: Int):
        self.length = None
        self.began = 0
        self.bytes = List[UInt8]()
        self.accept = accept

    def begin(mut self, content_length: Optional[UInt64]) raises Stop:
        self.began += 1
        self.length = content_length

    def chunk(mut self, bytes: List[UInt8]) raises Stop:
        if self.accept == 0:
            raise Stop()
        self.accept -= 1
        self.bytes.extend(bytes.copy())


struct _GetOnly(Fetcher, Copyable, Movable):
    """A fetcher that knows only `get`: it gives the first five bytes of the URL it is asked for, announced, in one chunk."""

    def __init__(out self):
        pass

    def get[S: Sink](self, url: Url, mut sink: S, limit: Limit) raises NetError -> Got:
        try:
            var text = url.as_str()
            sink.begin(Optional[UInt64](UInt64(5)))
            sink.chunk(bytes_of(String(text[byte=0:5])))
        except:
            return Got.stopped()
        return Got.complete()


struct _Verify(Verifier, Copyable, Movable):
    """A verifier that confirms what it is asked, unless the digest is of the archive `reject`."""

    var reject: String

    def __init__(out self, reject: String):
        self.reject = reject.copy()

    def verify(self, request: Attest) raises VerifyError -> Attested:
        if request.sha256.as_str() == self.reject:
            raise VerifyError.rejected("no match")
        return Attested(request.commit.copy(), request.source_ref.copy())


def _limit(clock: FakeClock) -> Limit:
    return Limit(UInt64(30), stamp_at(clock, clock.mono_secs() + 100))


# Proves each network error reads as what happened, with the status code, and each verifier answer reads as what happened,
# with the verifier's complaint. Catches an error that loses what failed in its text.
def test_each_error_reads_as_what_happened() raises:
    assert_equal(String(NetError.connect()), "could not connect, or the request was not answered")
    assert_equal(String(NetError.status(404)), "the server answered with status 404")
    assert_equal(String(NetError.truncated()), "the body ended before the length the server announced")
    assert_equal(String(NetError.deadline_exceeded()), "the transfer did not end before its deadline")
    assert_equal(String(NetError.io()), "reading the body failed")
    assert_equal(String(VerifyError.unavailable()), "the verifier is unavailable")
    assert_equal(String(VerifyError.timed_out()), "the verifier ran out of time")
    assert_equal(String(VerifyError.rejected("no match")), "not attested by the trusted signer: no match")


# Proves two network errors are equal in their kind and their status, and two verifier answers in their kind and their
# complaint. Catches a status that is not compared.
def test_errors_are_equal_by_kind_and_detail() raises:
    assert_true(NetError.status(404) == NetError.status(404))
    assert_true(NetError.status(404) != NetError.status(500))
    assert_true(NetError.connect() != NetError.io())
    assert_true(NetError.truncated() != NetError.deadline_exceeded())
    assert_true(NetError.connect().kind == NetError.CONNECT)
    assert_equal(NetError.status(503).code, UInt16(503))
    assert_true(VerifyError.rejected("a") == VerifyError.rejected("a"))
    assert_true(VerifyError.rejected("a") != VerifyError.rejected("b"))
    assert_true(VerifyError.unavailable() != VerifyError.timed_out())
    assert_true(Got.complete() == Got.complete())
    assert_true(Got.complete() != Got.stopped())


# Proves a deadline of this boot has its seconds left; one of an unknown boot, one read on a clock whose boot id cannot be
# read, and one of another boot have none; and one that has passed has none, however long ago. Catches a deadline compared
# across an unknown boot.
def test_a_deadline_of_another_or_an_unknown_boot_has_no_time_left() raises:
    var clock = FakeClock()
    var deadline = stamp_at(clock, clock.mono_secs() + 90)
    assert_equal(remaining_secs(deadline, clock), UInt64(90))
    var unknown = Stamp(None, clock.mono_secs() + 90)
    assert_equal(remaining_secs(unknown, clock), UInt64(0))
    clock.advance(30)
    assert_equal(remaining_secs(deadline, clock), UInt64(60))
    clock.advance(60)
    assert_equal(remaining_secs(deadline, clock), UInt64(0))
    clock.advance(1000)
    assert_equal(remaining_secs(deadline, clock), UInt64(0))
    var fresh = FakeClock()
    var later = stamp_at(fresh, fresh.mono_secs() + 100)
    fresh.reboot("")
    assert_false(Bool(Stamp.now(fresh).boot_id))
    assert_equal(remaining_secs(later, fresh), UInt64(0))
    fresh.reboot("boot-b")
    assert_equal(remaining_secs(later, fresh), UInt64(0))


# Proves `after` is the start plus the seconds on the same boot, and saturates instead of wrapping. Catches a deadline that
# wraps to the past.
def test_after_adds_seconds_on_the_same_boot() raises:
    var clock = FakeClock()
    var start = stamp_at(clock, 1000)
    var later = after(start, 50)
    assert_equal(later.mono_secs, UInt64(1050))
    assert_true(later.same_boot(start))
    assert_equal(after(start, UInt64(0xFFFFFFFFFFFFFFFF)).mono_secs, UInt64(0xFFFFFFFFFFFFFFFF))
    var unknown = after(Stamp(None, 7), 3)
    assert_equal(unknown.mono_secs, UInt64(10))
    assert_false(Bool(unknown.boot_id))


# Proves a request written out shows its URL and settings and never its credential, and `Request.plain` carries nothing: no
# credential, no origin, no redirect, no challenge. Catches a credential shown in debug output.
def test_a_request_does_not_show_its_credential() raises:
    var at = Url.new(URL)
    var request = Request(at.copy(), Optional[String]("Basic c2VjcmV0"), "https://releases.example:443", UInt32(2), True)
    var shown = String(request)
    assert_true("<redacted>" in shown, shown)
    assert_false("c2VjcmV0" in shown, shown)
    assert_true(URL in shown, shown)
    var plain = Request.plain(at.copy())
    assert_false(Bool(plain.authorization))
    assert_equal(plain.origin, "")
    assert_equal(plain.redirects, UInt32(0))
    assert_false(plain.answer_challenge)
    assert_equal(plain.url.as_str(), URL)
    assert_false("<redacted>" in String(plain), String(plain))


# Proves a fetcher that knows only `get` is asked for a request through the default `get_request`: the request's URL alone
# is asked, the credential and the rest are ignored, and the body goes to the sink. Catches a default that drops the sink or
# asks for another URL.
def test_the_default_get_request_asks_for_the_urls_alone() raises:
    var clock = FakeClock()
    var fetcher = _GetOnly()
    var request = Request(Url.new(URL), Optional[String]("Basic x"), "https://releases.example:443", UInt32(3), True)
    var sink = _Collect(10)
    var got = fetcher.get_request(request, sink, _limit(clock))
    assert_true(got == Got.complete())
    assert_equal(sink.began, 1)
    assert_equal(sink.length.value(), UInt64(5))
    assert_equal(len(sink.bytes), 5)
    assert_equal(sink.bytes[0], UInt8(ord("h")))
    assert_equal(sink.bytes[4], UInt8(ord("s")))


# Proves a sink ends a transfer by raising `Stop`: it is given the length once and then each chunk, and the chunk it refuses
# stops the adapter, which then answers `Stopped`. Catches a stop that is lost on the way.
def test_a_sink_that_stops_ends_the_transfer() raises:
    var clock = FakeClock()
    var fetcher = _GetOnly()
    var sink = _Collect(0)
    var got = fetcher.get(Url.new(URL), sink, _limit(clock))
    assert_true(got == Got.stopped())
    assert_equal(sink.began, 1)
    assert_equal(len(sink.bytes), 0)
    assert_equal(String(Stop()), "Stop")


# Proves the origin of an https URL is `https://<host>:<port>`, the host in lower case and the port written out (443 when the
# URL names none), so two spellings of one origin are equal; any other scheme, a URL with a user name, and text that is not
# a URL have none. Catches a credential sent to an origin that only looks like the store's.
def test_the_origin_of_a_url_is_scheme_host_and_port() raises:
    assert_equal(url_origin("https://Example.COM/x/y?q=1").value(), "https://example.com:443")
    assert_equal(url_origin("https://example.com").value(), "https://example.com:443")
    assert_equal(url_origin("https://example.com:443/").value(), "https://example.com:443")
    assert_equal(url_origin("https://example.com:8443/a").value(), "https://example.com:8443")
    assert_equal(url_origin("https://[::1]:8443/a").value(), "https://[::1]:8443")
    var unlike = List[String]()
    unlike.append("http://example.com/")
    unlike.append("ftp://example.com/")
    unlike.append("https://user@example.com/")
    unlike.append("https://user:pass@example.com/")
    unlike.append("not a url")
    unlike.append("")
    unlike.append("/relative/path")
    for i in range(len(unlike)):
        assert_false(Bool(url_origin(unlike[i])), unlike[i])
    assert_true(url_origin("https://example.com/") == url_origin("https://EXAMPLE.com:443/other"))


# Proves a verifier is asked what the attestation says and answers what it confirmed, or why not, through its port: the
# request carries the paths, the digest, the commit, the ref, the signer and the deadline, as given. Catches a request that
# loses a field on the way to the verifier.
def test_a_verifier_is_asked_through_its_port() raises:
    var clock = FakeClock()
    var good = Sha256Hex.parse(String("a") * 64).value().copy()
    var bad = Sha256Hex.parse(String("b") * 64).value().copy()
    var commit = CommitId.new(COMMIT).value().copy()
    var source_ref = SourceRef.new("refs/heads/main").value().copy()
    var refs = List[String]()
    refs.append("refs/heads/main")
    var trusted = signers("example-org", ".github/workflows/artifacts.yml", refs)
    var deadline = stamp_at(clock, 1100)
    var ask = Attest("/a/archive", "/a/bundle.json", good.copy(), commit.copy(), source_ref.copy(), trusted.copy(), deadline.copy())
    assert_equal(ask.archive, "/a/archive")
    assert_equal(ask.bundle, "/a/bundle.json")
    assert_true(ask.deadline == deadline)
    var verifier = _Verify(String("b") * 64)
    var confirmed = verifier.verify(ask)
    assert_true(confirmed.commit == commit)
    assert_true(confirmed.source_ref == source_ref)
    assert_true(confirmed == Attested(commit.copy(), source_ref.copy()))

    var rejected = Attest("/a/archive", "/a/bundle.json", bad.copy(), commit.copy(), source_ref.copy(), trusted.copy(), deadline.copy())
    var refusal = String()
    try:
        _ = verifier.verify(rejected)
    except e:
        refusal = String(e)
    assert_equal(refusal, "not attested by the trusted signer: no match")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
