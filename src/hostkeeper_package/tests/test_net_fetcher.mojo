# =============================================================================
# test_net_fetcher.mojo -- the network adapter `NetFetcher` over an in-memory transport: status, announced length, short bodies,
# read errors, the deadline on the injected clock, the sink that stops, chunks, and the cap on the transport's total timeout.
# =============================================================================
#
# The port of crates/hostkeeper-package/src/net_tests.rs (the tests that run `NetFetcher` over its `FakeTransport`), with the
# same names where a Rust test has one (the `ureq_*` tests of that file are the transport's: test_net_transport.mojo and
# test_net_tls.mojo).
#
# A Rust `Box<dyn Read>` body is the `BodyReader` trait; `Transport` has an associated `Body` type and `Response[B]` carries a
# body of it. `BodyReader.read(max)` gives at most `max` bytes and an empty list at the end; the adapter asks for
# `min(CHUNK_BYTES, bytes still announced)`, so a body announced as 4 bytes is read once and never asked again (Rust's
# `Read::take`). A body hook that moves the clock (Rust's `hook`) is the clock a body holds. A closure of the Rust tests is
# data here. `io::ErrorKind` is `ReadError`'s kind: `read_error` is the adapter's reading of it.
#
# New in the Mojo port: `read_error` is tested on its own (the Rust test of it feeds `ureq`'s wrapped errors, which have no
# counterpart: the transport maps its client's failures itself, in test_net_transport.mojo), and a body announced as empty.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_package.fakes import stamp_at
from hostkeeper_package.net import (
    CHUNK_BYTES,
    MAX_TRANSPORT_SECS,
    BodyReader,
    NetFetcher,
    ReadError,
    Response,
    Timeouts,
    Transport,
    read_error,
)
from hostkeeper_package.ports import Got, Limit, NetError, Sink, Stop, Url
from hostkeeper_steps.fakes import FakeClock

comptime URL = "https://releases.example/pkg/1.tar"
comptime MAX_U64 = UInt64(0xFFFFFFFFFFFFFFFF)


struct _Net(Movable):
    """What the transport and its bodies saw: the reads of every body, and each request's URL and timeouts."""

    var reads: Int
    var urls: List[String]
    var timeouts: List[Timeouts]

    def __init__(out self):
        self.reads = 0
        self.urls = List[String]()
        self.timeouts = List[Timeouts]()


struct _Script(Copyable, Movable):
    """What the transport answers: a status, the announced length, the bytes, the error the body gives at its end, the seconds
    each read moves the clock by (Rust's `hook`), and the error `open` itself is refused with."""

    var status: UInt16
    var length: Optional[UInt64]
    var body: List[UInt8]
    var error: Optional[ReadError]
    var tick: UInt64
    var fail: Optional[NetError]

    def __init__(out self, status: UInt16, length: Optional[UInt64], body: String):
        self.status = status
        self.length = length.copy()
        self.body = _bytes(body)
        self.error = None
        self.tick = 0
        self.fail = None


struct _Body(BodyReader, Movable):
    """Gives its bytes, then the error if there is one, else the end; counts every read, and moves the clock on each."""

    var data: List[UInt8]
    var at: Int
    var error: Optional[ReadError]
    var net: ArcPointer[_Net]
    var clock: FakeClock
    var tick: UInt64

    def __init__(
        out self,
        var data: List[UInt8],
        error: Optional[ReadError],
        net: ArcPointer[_Net],
        clock: FakeClock,
        tick: UInt64,
    ):
        self.data = data^
        self.at = 0
        self.error = error.copy()
        self.net = net.copy()
        self.clock = clock.copy()
        self.tick = tick

    def read(mut self, max: Int) raises ReadError -> List[UInt8]:
        self.net[].reads += 1
        if self.tick > 0:
            self.clock.advance(self.tick)
        var count = len(self.data) - self.at
        if count > max:
            count = max
        var out = List[UInt8]()
        for i in range(count):
            out.append(self.data[self.at + i])
        self.at += count
        if count == 0 and self.error:
            raise self.error.value().copy()
        return out^


struct _Memory(Transport, Copyable, Movable):
    """Answers its script to every request and records what it was opened with."""

    comptime Body = _Body

    var net: ArcPointer[_Net]
    var script: _Script
    var clock: FakeClock

    def __init__(out self, net: ArcPointer[_Net], var script: _Script, clock: FakeClock):
        self.net = net.copy()
        self.script = script^
        self.clock = clock.copy()

    def open(self, url: String, timeouts: Timeouts) raises NetError -> Response[_Body]:
        self.net[].urls.append(url.copy())
        self.net[].timeouts.append(timeouts.copy())
        if self.script.fail:
            raise self.script.fail.value().copy()
        return Response(
            self.script.status,
            self.script.length.copy(),
            Optional[String](),
            Optional[String](),
            _Body(self.script.body.copy(), self.script.error.copy(), self.net, self.clock, self.script.tick),
        )


struct _Recorder(Sink, Movable):
    """Records what the adapter gives it, as text (`begin(3)`, `begin(none)`, `chunk(abc)`, `chunk[65536]` for a long one) and
    as the bytes joined; refuses at `begin` or at one chunk (counted from 0, -1 for none)."""

    var events: List[String]
    var joined: List[UInt8]
    var chunks: Int
    var stop_at_begin: Bool
    var stop_at_chunk: Int

    def __init__(out self, stop_at_begin: Bool = False, stop_at_chunk: Int = -1):
        self.events = List[String]()
        self.joined = List[UInt8]()
        self.chunks = 0
        self.stop_at_begin = stop_at_begin
        self.stop_at_chunk = stop_at_chunk

    def begin(mut self, content_length: Optional[UInt64]) raises Stop:
        if content_length:
            self.events.append("begin(" + String(content_length.value()) + ")")
        else:
            self.events.append("begin(none)")
        if self.stop_at_begin:
            raise Stop()

    def chunk(mut self, bytes: List[UInt8]) raises Stop:
        var index = self.chunks
        self.chunks += 1
        if len(bytes) <= 16:
            self.events.append("chunk(" + _text(bytes) + ")")
        else:
            self.events.append("chunk[" + String(len(bytes)) + "]")
        self.joined.extend(bytes.copy())
        if self.stop_at_chunk == index:
            raise Stop()


struct _Run(Movable):
    """Everything one `get` did."""

    var got: Optional[Got]
    var error: Optional[NetError]
    var events: List[String]
    var joined: List[UInt8]
    var reads: Int
    var net: ArcPointer[_Net]

    def __init__(out self, net: ArcPointer[_Net]):
        self.got = None
        self.error = None
        self.events = List[String]()
        self.joined = List[UInt8]()
        self.reads = 0
        self.net = net.copy()


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    var raw = text.as_bytes()
    for i in range(len(raw)):
        out.append(raw[i])
    return out^


def _text(bytes: List[UInt8]) -> String:
    var out = String()
    for i in range(len(bytes)):
        out += chr(Int(bytes[i]))
    return out^


def _drive(clock: FakeClock, script: _Script, var sink: _Recorder, deadline: UInt64) raises -> _Run:
    """One `get` on `clock` against `script`, the connect timeout 7 and the deadline at `deadline` seconds."""
    var net = ArcPointer[_Net](_Net())
    var fetcher = NetFetcher(_Memory(net, script.copy(), clock), clock.copy())
    var limit = Limit(UInt64(7), stamp_at(clock, deadline))
    var run = _Run(net)
    try:
        run.got = Optional[Got](fetcher.get(Url.new(URL), sink, limit))
    except e:
        run.error = Optional[NetError](e.copy())
    run.events = sink.events.copy()
    run.joined = sink.joined.copy()
    run.reads = net[].reads
    return run^


def _standard(script: _Script, var sink: _Recorder) raises -> _Run:
    """`_drive` at the clock's start (1000 seconds) with the deadline at 1090: 90 seconds left."""
    var clock = FakeClock()
    return _drive(clock, script, sink^, 1090)


def _is(run: _Run, expected: NetError) -> Bool:
    return Bool(run.error) and run.error.value() == expected


def _same(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def _one(a: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    return out^


def _two(a: String, b: String) -> List[String]:
    var out = _one(a)
    out.append(b)
    return out^


def _four(a: String, b: String, c: String, d: String) -> List[String]:
    var out = _two(a, b)
    out.append(c)
    out.append(d)
    return out^


# Proves every redirect status is an error whatever the body names, and nothing is followed: no event reaches the sink, the
# body is never read and the transport is asked once, for the URL given. Catches a transport or adapter that follows a
# redirect to another host or scheme, or that treats a 3xx as a body to deliver.
def test_net_adapter_refuses_a_cross_host_or_cross_scheme_redirect() raises:
    var bodies = List[String]()
    bodies.append("Location: https://other.example/pkg/1.tar")
    bodies.append("Location: http://releases.example/pkg/1.tar")
    bodies.append("Location: https://releases.example/pkg/2.tar")
    var codes = List[UInt16]()
    codes.append(301)
    codes.append(302)
    codes.append(303)
    codes.append(307)
    codes.append(308)
    for c in range(len(codes)):
        for b in range(len(bodies)):
            var script = _Script(codes[c], Optional[UInt64](UInt64(bodies[b].byte_length())), bodies[b])
            var run = _standard(script, _Recorder())
            assert_true(_is(run, NetError.status(codes[c])), String(codes[c]))
            assert_equal(len(run.events), 0)
            assert_equal(run.reads, 0)
            assert_equal(len(run.net[].urls), 1)
            assert_equal(run.net[].urls[0], URL)


# Proves the announced length reaches the sink before any byte, and no length is passed on as none. Catches an adapter that
# calls `begin` after the first chunk, or drops the length.
def test_net_adapter_reports_content_length_before_the_first_byte() raises:
    var run = _standard(_Script(200, Optional[UInt64](UInt64(3)), "abc"), _Recorder())
    assert_true(Bool(run.got) and run.got.value() == Got.complete())
    _same(run.events, _two("begin(3)", "chunk(abc)"))

    var unannounced = _standard(_Script(200, None, "abc"), _Recorder())
    assert_true(Bool(unannounced.got) and unannounced.got.value() == Got.complete())
    _same(unannounced.events, _two("begin(none)", "chunk(abc)"))


# Proves statuses, short bodies, read errors and transport errors each map to one `NetError`: 199 and 404 and 500 are their
# status, 200 and 299 are complete; a body that ends before its length is truncated, with its bytes delivered first; a read
# error of the kinds timed out, end of file, reset and other is the deadline, truncated, io and io; an error of the transport
# is not rewritten. Catches a 2xx range too wide or too narrow, a short body taken as complete, a read error of one kind
# reported as another, and a transport error that is rewritten.
def test_net_adapter_maps_status_and_short_reads_to_net_errors() raises:
    var statuses = List[UInt16]()
    statuses.append(404)
    statuses.append(500)
    statuses.append(199)
    statuses.append(200)
    statuses.append(299)
    for i in range(len(statuses)):
        var run = _standard(_Script(statuses[i], Optional[UInt64](UInt64(3)), "abc"), _Recorder())
        if statuses[i] == 200 or statuses[i] == 299:
            assert_true(Bool(run.got) and run.got.value() == Got.complete(), String(statuses[i]))
        else:
            assert_true(_is(run, NetError.status(statuses[i])), String(statuses[i]))
            assert_equal(len(run.events), 0)

    var short = _standard(_Script(200, Optional[UInt64](UInt64(10)), "abcd"), _Recorder())
    assert_true(_is(short, NetError.truncated()))
    _same(short.events, _two("begin(10)", "chunk(abcd)"))

    var kinds = List[ReadError]()
    kinds.append(ReadError.unexpected_eof())
    kinds.append(ReadError.timed_out())
    kinds.append(ReadError.connection_reset())
    kinds.append(ReadError.other())
    var expected = List[NetError]()
    expected.append(NetError.truncated())
    expected.append(NetError.deadline_exceeded())
    expected.append(NetError.io())
    expected.append(NetError.io())
    for i in range(len(kinds)):
        var script = _Script(200, Optional[UInt64](UInt64(10)), "abcd")
        script.error = Optional[ReadError](kinds[i].copy())
        var run = _standard(script, _Recorder())
        assert_true(_is(run, expected[i]), String(i))

    var down = _Script(200, None, "")
    down.fail = Optional[NetError](NetError.connect())
    var refused = _standard(down, _Recorder())
    assert_true(_is(refused, NetError.connect()))
    assert_equal(len(refused.events), 0)
    var down_status = _Script(200, None, "")
    down_status.fail = Optional[NetError](NetError.status(418))
    assert_true(_is(_standard(down_status, _Recorder()), NetError.status(418)))


# Proves a deadline that has passed (the clock at it, so no second is left), or one set on another boot, ends the call before
# any request: nothing is opened and nothing reaches the sink. Catches a request sent with a zero total timeout, and a
# deadline compared across a reboot.
def test_net_adapter_gives_up_before_the_request_when_the_deadline_has_passed() raises:
    var clock = FakeClock()
    var at_deadline = _drive(clock, _Script(200, None, "abc"), _Recorder(), clock.mono_secs())
    assert_true(_is(at_deadline, NetError.deadline_exceeded()))
    assert_equal(len(at_deadline.net[].urls), 0)
    assert_equal(len(at_deadline.events), 0)

    var past = _drive(clock, _Script(200, None, "abc"), _Recorder(), 10)
    assert_true(_is(past, NetError.deadline_exceeded()))
    assert_equal(len(past.net[].urls), 0)

    var moved = FakeClock()
    var net = ArcPointer[_Net](_Net())
    var limit = Limit(UInt64(7), stamp_at(moved, 2000))
    moved.reboot("boot-2")
    var fetcher = NetFetcher(_Memory(net, _Script(200, None, "abc"), moved), moved.copy())
    var sink = _Recorder()
    var refused = Optional[NetError]()
    try:
        _ = fetcher.get(Url.new(URL), sink, limit)
    except e:
        refused = Optional[NetError](e.copy())
    assert_true(Bool(refused) and refused.value() == NetError.deadline_exceeded())
    assert_equal(len(net[].urls), 0)


# Proves the transport is opened with the URL, the connect timeout of the limit and the seconds left as the total timeout,
# and that a body announced as empty is complete with no read. Catches a total timeout that is the whole window instead of
# what is left, a connect timeout that is replaced, and a read of a body that has no bytes.
def test_net_adapter_opens_the_transport_with_the_limit_and_the_time_left() raises:
    var run = _standard(_Script(200, Optional[UInt64](UInt64(0)), ""), _Recorder())
    assert_true(Bool(run.got) and run.got.value() == Got.complete())
    assert_equal(len(run.net[].urls), 1)
    assert_equal(run.net[].urls[0], URL)
    assert_equal(run.net[].timeouts[0].connect, UInt64(7))
    assert_equal(run.net[].timeouts[0].total, UInt64(90))
    _same(run.events, _one("begin(0)"))
    assert_equal(run.reads, 0)


# Proves a deadline that passes while the body is being read ends the transfer at the next read: the first read moves the clock
# to the deadline, its bytes are delivered, and no second read is made. Catches a deadline checked only before the request,
# which lets a stalled body run on.
def test_net_adapter_stops_when_the_deadline_passes_between_reads() raises:
    var clock = FakeClock()
    var script = _Script(200, None, "abc")
    script.tick = 100
    var run = _drive(clock, script, _Recorder(), 1100)
    assert_true(_is(run, NetError.deadline_exceeded()))
    _same(run.events, _two("begin(none)", "chunk(abc)"))
    assert_equal(run.reads, 1)


# Proves a sink that stops at `begin` reads nothing and the transfer is `Stopped`, and one that stops at a chunk gets no
# further read: a body of one chunk and ten bytes, refused at the first chunk, is read once. Catches an adapter that goes on
# reading after the sink said stop, or reports it as complete.
def test_net_adapter_stops_reading_when_the_sink_stops() raises:
    var at_begin = _standard(_Script(200, Optional[UInt64](UInt64(3)), "abc"), _Recorder(True))
    assert_true(Bool(at_begin.got) and at_begin.got.value() == Got.stopped())
    _same(at_begin.events, _one("begin(3)"))
    assert_equal(at_begin.reads, 0)

    var body = String()
    for _ in range(CHUNK_BYTES + 10):
        body += "x"
    var at_chunk = _standard(_Script(200, None, body), _Recorder(False, 0))
    assert_true(Bool(at_chunk.got) and at_chunk.got.value() == Got.stopped())
    _same(at_chunk.events, _two("begin(none)", "chunk[" + String(CHUNK_BYTES) + "]"))
    assert_equal(at_chunk.reads, 1)
    assert_equal(len(at_chunk.joined), CHUNK_BYTES)


# Proves bytes past the announced length are neither read nor delivered: ten bytes with 4 announced give 4, in one read, and
# the transfer is complete. Catches a body read to its end whatever the server announced.
def test_net_adapter_does_not_read_past_the_announced_length() raises:
    var run = _standard(_Script(200, Optional[UInt64](UInt64(4)), "abcdefghij"), _Recorder())
    assert_true(Bool(run.got) and run.got.value() == Got.complete())
    _same(run.events, _two("begin(4)", "chunk(abcd)"))
    assert_equal(run.reads, 1)


# Proves a body larger than one chunk arrives in chunks of at most `CHUNK_BYTES`, in order, and whole: two chunks of that size
# and one byte. Catches a buffer that grows with the body, and chunks delivered out of order or cut short.
def test_net_adapter_delivers_a_large_body_in_bounded_chunks() raises:
    var size = 2 * CHUNK_BYTES + 1
    var body = List[UInt8]()
    for i in range(size):
        body.append(UInt8(i % 251))
    var script = _Script(200, Optional[UInt64](UInt64(size)), "")
    script.body = body.copy()
    var run = _standard(script, _Recorder())
    assert_true(Bool(run.got) and run.got.value() == Got.complete())
    _same(
        run.events,
        _four("begin(" + String(size) + ")", "chunk[" + String(CHUNK_BYTES) + "]", "chunk[" + String(CHUNK_BYTES) + "]", "chunk(" + chr(Int(body[2 * CHUNK_BYTES])) + ")"),
    )
    assert_equal(len(run.joined), size)
    for i in range(size):
        assert_equal(run.joined[i], body[i])


# Proves a body with no announced length is delivered whole and is complete at its end. Catches an adapter that needs a length
# to call a transfer complete.
def test_net_adapter_completes_a_body_with_no_length() raises:
    var run = _standard(_Script(200, None, "hello"), _Recorder())
    assert_true(Bool(run.got) and run.got.value() == Got.complete())
    _same(run.events, _two("begin(none)", "chunk(hello)"))


# Proves a deadline further away than the cap gives the transport exactly the cap as its total timeout, and the connect
# timeout as it was. Catches a total timeout of 2^64 seconds handed to a transport whose clock arithmetic overflows on it, and
# a cap applied to the deadline checks instead of the transport.
def test_net_adapter_caps_the_total_timeout_handed_to_the_transport() raises:
    var clock = FakeClock()
    var run = _drive(clock, _Script(200, Optional[UInt64](UInt64(0)), ""), _Recorder(), MAX_U64)
    assert_true(Bool(run.got) and run.got.value() == Got.complete())
    assert_equal(len(run.net[].timeouts), 1)
    assert_equal(run.net[].timeouts[0].total, MAX_TRANSPORT_SECS)
    assert_equal(run.net[].timeouts[0].connect, UInt64(7))
    assert_equal(MAX_TRANSPORT_SECS, UInt64(7 * 24 * 60 * 60))


# Proves a time left just under the cap is handed over as it is, and one exactly at the cap is the cap. Catches a cap that
# replaces every total timeout instead of limiting the largest.
def test_net_adapter_hands_over_a_time_left_below_the_cap_unchanged() raises:
    var clock = FakeClock()
    var below = _drive(clock, _Script(200, Optional[UInt64](UInt64(0)), ""), _Recorder(), clock.mono_secs() + MAX_TRANSPORT_SECS - 1)
    assert_equal(len(below.net[].timeouts), 1)
    assert_equal(below.net[].timeouts[0].total, MAX_TRANSPORT_SECS - 1)
    var at = _drive(clock, _Script(200, Optional[UInt64](UInt64(0)), ""), _Recorder(), clock.mono_secs() + MAX_TRANSPORT_SECS)
    assert_equal(at.net[].timeouts[0].total, MAX_TRANSPORT_SECS)


# Proves a read error is the deadline for a timeout, truncated for an end of file, and an I/O failure for every other kind, and
# that two errors are equal in their kind. Catches a timeout of the body reported as an I/O failure instead of the missed
# deadline.
def test_net_adapter_reads_a_timeout_of_the_body_as_the_deadline() raises:
    assert_true(read_error(ReadError.timed_out()) == NetError.deadline_exceeded())
    assert_true(read_error(ReadError.unexpected_eof()) == NetError.truncated())
    assert_true(read_error(ReadError.connection_reset()) == NetError.io())
    assert_true(read_error(ReadError.other()) == NetError.io())
    assert_true(ReadError.timed_out() == ReadError.timed_out())
    assert_true(ReadError.timed_out() != ReadError.other())
    assert_false(ReadError.unexpected_eof() == ReadError.connection_reset())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
