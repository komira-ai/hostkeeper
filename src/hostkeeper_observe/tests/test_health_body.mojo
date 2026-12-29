# =============================================================================
# test_health_body.mojo -- the first bytes of the body of a health URL's answer that is not 2xx, from the probe to the
# observation: the HTTP probe reading them over the in-memory transport, and the observer keeping the body of the first
# failing instance as bounded text. No socket is opened.
# =============================================================================
#
# The port of crates/hostkeeper-observe/tests/health_body.rs. Every test of the Rust file is ported under the same name with
# `test_` before it, with the same values and texts; one test is new in the Mojo port,
# test_the_body_turns_delete_and_the_latin_1_controls_into_spaces. Where the Mojo API differs: a failure of the transport is
# an operating-system error number (`ErrorKind::TimedOut` is ETIMEDOUT, `ConnectionReset` is ECONNRESET, `Interrupted` is
# EINTR); a deadline is in milliseconds; the observer is the one of four type parameters (the Rust `Ports` of boxes), over
# the fakes of `hostkeeper_observe.fake`; the `Option<&str>` of the body is an `Optional[String]`.
#
# Every test is deterministic: the probe's transport plays scripted bytes, the observer's ports are fakes, and no test waits
# for a time.
# =============================================================================

from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_observe.fake import FakeExpectedExe, FakeHealthClient, FakeProcessProbe, FakeServiceManager
from hostkeeper_observe.fake_io import Chunk, FakeConnect
from hostkeeper_observe.health import HttpHealthClient, MAX_BODY_BYTES, MAX_REPLY_BYTES
from hostkeeper_observe.limits import MAX_HEALTH_BODY
from hostkeeper_observe.observe import (
    Current,
    HealthView,
    ServiceInput,
    ServiceState,
    UnhealthyReason,
    ObserveOptions,
)
from hostkeeper_observe.observer import Observer
from hostkeeper_observe.ports import ActiveState, Deadline, HealthReply
from hostkeeper_observe.url import HealthUrl

comptime A: String = "js-agent@9301.service"
"""The first instance of the job agent."""
comptime B: String = "js-agent@9302.service"
"""The second instance of the job agent."""
comptime URL_A: String = "http://127.0.0.1:9301/healthz"
"""The health URL of the first instance."""
comptime URL_B: String = "http://127.0.0.1:9302/healthz"
"""The health URL of the second instance."""


def _deadline() -> Deadline:
    """One second to connect and one to read."""
    return Deadline(UInt64(1000), UInt64(1000))


def _os(linux: Int, macos: Int) -> Int:
    """The operating-system error number on this platform: `linux` there, `macos` on a Mac."""
    comptime if CompilationTarget.is_macos():
        return macos
    else:
        return linux


def _etimedout() -> Int:
    return _os(110, 60)


def _econnreset() -> Int:
    return _os(104, 54)


def _eintr() -> Int:
    return 4


def _b(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    for byte in text.as_bytes():
        out.append(byte)
    return out^


def _bytes(text: String) -> Chunk:
    """A chunk of the peer's reply: the bytes of `text`."""
    return Chunk.bytes(_b(text))


def _raw(data: List[UInt8]) -> Chunk:
    """A chunk of the peer's reply: `data`."""
    return Chunk.bytes(data.copy())


def _rep(byte: String, count: Int) -> String:
    """`byte` written `count` times."""
    var out = String()
    for _ in range(count):
        out += byte
    return out^


def _same_bytes(got: List[UInt8], want: List[UInt8], label: String = "") raises:
    """Both lists hold the same bytes."""
    assert_equal(len(got), len(want), label)
    for i in range(len(want)):
        assert_equal(Int(got[i]), Int(want[i]), label + " at byte " + String(i))


def _is_some(got: Optional[String], want: String, label: String = "") raises:
    """`got` holds the text `want`."""
    assert_true(Bool(got), label + ": no text, wanted " + want)
    assert_equal(got.value(), want, label)


def _is_none(got: Optional[String], label: String = "") raises:
    """`got` holds no text."""
    if got:
        raise Error(label + ": taken: a text, " + got.value())


def _probed(var chunks: List[Chunk]) raises -> Tuple[HealthReply, Int]:
    """What the probe answers for a peer that plays `chunks`, and how many bytes of them it took."""
    var peer = FakeConnect()
    peer.reply(chunks^)
    var url = HealthUrl.parse(URL_A)
    var reply = HttpHealthClient(peer.copy()).get(url, _deadline())
    return (reply^, peer.served())


def _chunks3(var a: Chunk, var b: Chunk, var c: Chunk) -> List[Chunk]:
    var out = List[Chunk]()
    out.append(a^)
    out.append(b^)
    out.append(c^)
    return out^


def _chunks2(var a: Chunk, var b: Chunk) -> List[Chunk]:
    var out = List[Chunk]()
    out.append(a^)
    out.append(b^)
    return out^


def _chunks1(var a: Chunk) -> List[Chunk]:
    var out = List[Chunk]()
    out.append(a^)
    return out^


# Proves the probe keeps the body of an answer that is not 2xx, read past the header block even when it comes in pieces,
# until the peer closes: a job agent's `503 not placeable`. Catches the body left unread because the probe stops at the end
# of the header block, which keeps the reason of an unhealthy service from the coordinator.
def test_the_probe_keeps_the_body_of_a_503() raises:
    var head = "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 31\r\n\r\n"
    var got = _probed(
        _chunks3(_bytes(head), _bytes("503 not placeable: "), _bytes("memory short"))
    )
    assert_equal(Int(got[0].status), 503)
    assert_equal(got[0].body_bytes_read, 31)
    _same_bytes(got[0].body, _b("503 not placeable: memory short"))
    assert_equal(got[1], head.byte_length() + 31)


# Proves the probe reads a body that is not 2xx to the heartbeat's bound (160) and no further, keeps those bytes only, and
# reads a 2xx answer's body not at all; a 3xx's body is kept like any other that is not 2xx. Catches a body read without
# bound, or one past the heartbeat's bound kept.
def test_the_probe_reads_at_most_160_bytes_of_a_body_and_none_of_a_2xx() raises:
    assert_equal(MAX_BODY_BYTES, 160)
    assert_equal(MAX_BODY_BYTES, MAX_HEALTH_BODY)
    var head = "HTTP/1.1 500 Internal Server Error\r\n\r\n"
    var chunks = List[Chunk]()
    chunks.append(_bytes(head))
    chunks.append(_bytes(_rep("a", 100)))
    chunks.append(_bytes(_rep("b", 100)))
    chunks.append(_bytes("never read"))
    var got = _probed(chunks^)
    assert_equal(Int(got[0].status), 500)
    assert_equal(got[0].body_bytes_read, 200)
    _same_bytes(got[0].body, _b(_rep("a", 100) + _rep("b", 60)))
    assert_equal(got[1], head.byte_length() + 200)

    var ok = _probed(_chunks2(_bytes("HTTP/1.1 200 OK\r\n\r\n"), _bytes("ok, and more")))
    assert_equal(Int(ok[0].status), 200)
    assert_equal(ok[0].body_bytes_read, 0)
    assert_equal(len(ok[0].body), 0)
    assert_equal(ok[1], String("HTTP/1.1 200 OK\r\n\r\n").byte_length())

    var moved = _probed(
        _chunks1(_bytes("HTTP/1.1 302 Found\r\nLocation: /elsewhere\r\n\r\nmoved"))
    )
    _same_bytes(moved[0].body, _b("moved"))

    # One chunk that holds the header block and a long body: what is kept is still 160 bytes.
    var flood = _b("HTTP/1.1 503 Busy\r\n\r\n")
    while len(flood) < 64 * 1024:
        flood.append(UInt8(ord("x")))
    var long = _probed(_chunks1(_raw(flood)))
    _same_bytes(long[0].body, _b(_rep("x", MAX_BODY_BYTES)))
    assert_equal(long[1], MAX_REPLY_BYTES)


def _early(which: Int, head: String) -> List[Chunk]:
    """The chunks of the early-ending body numbered `which`, after the status line `head`."""
    if which == 0:
        return _chunks2(_bytes(head), _bytes("not placea"))
    if which == 1:
        return _chunks3(_bytes(head), _bytes("not"), Chunk.fail(_etimedout()))
    if which == 2:
        return _chunks2(_bytes(head), Chunk.fail(_econnreset()))
    if which == 3:
        return _chunks1(_bytes(head))
    if which == 4:
        return _chunks3(_bytes(head), Chunk.fail(_eintr()), _bytes("again"))
    return _chunks2(_bytes("HTTP/1.1 503 Busy\r\nRetry-After: 5\r\n"), _bytes("body?"))


# Proves a body that ends early is kept as far as it came: a peer that closes, or a read that fails, after part of the body
# leaves the answer and the part; one that fails before any body keeps none; and a header block that never ends keeps none.
# Catches a failed read after the status line turned into a failed probe, which would make a service that answered 503 read
# as not answering at all.
def test_a_body_that_ends_early_is_kept_as_far_as_it_came() raises:
    var head = "HTTP/1.1 503 Service Unavailable\r\n\r\n"
    var bodies = List[String]()
    bodies.append("not placea")
    bodies.append("not")
    bodies.append("")
    bodies.append("")
    bodies.append("again")
    bodies.append("")
    for n in range(len(bodies)):
        var got = _probed(_early(n, head))
        assert_equal(Int(got[0].status), 503, "case " + String(n))
        _same_bytes(got[0].body, _b(bodies[n]), "case " + String(n))


def _observer(
    manager: FakeServiceManager, health: FakeHealthClient
) -> Observer[FakeServiceManager, FakeProcessProbe, FakeHealthClient, FakeExpectedExe]:
    """An observer over fakes whose health client is `health`."""
    return Observer(manager.copy(), FakeProcessProbe(), health.copy(), FakeExpectedExe(), ObserveOptions())


def _js_agent(run: List[String]) -> ServiceInput:
    """The job agent, running `run`, whose health URL names the port of its unit."""
    return ServiceInput(
        "js-agent",
        Optional[Current](Current(run.copy(), Optional[String]("http://127.0.0.1:{port}/healthz"))),
        Optional[String]("3.2.0"),
    )


def _units(a: String) -> List[String]:
    var out = List[String]()
    out.append(a.copy())
    return out^


def _units2(a: String, b: String) -> List[String]:
    var out = List[String]()
    out.append(a.copy())
    out.append(b.copy())
    return out^


def _pid(pid: Int) -> Optional[UInt32]:
    """A main process of the number `pid`."""
    return Optional[UInt32](UInt32(pid))


# Proves a live service whose health URL answered 503 carries the body of that answer as text, with its trailing newline
# trimmed, beside `status_non_2xx`; with two instances failing, the first one's in run order; a service healthy again
# carries none. Catches the body dropped between the probe and the observation, or the second instance's body standing for
# the service.
def test_a_live_service_answering_503_carries_its_body() raises:
    var manager = FakeServiceManager()
    var health = FakeHealthClient()
    manager.set(A, ActiveState.ACTIVE, _pid(11))
    manager.set(B, ActiveState.ACTIVE, _pid(12))
    health.answer_body(URL_B, UInt16(500), _b("second"))
    health.answer_body(URL_A, UInt16(503), _b("503 not placeable: memory short\n"))
    var observer = _observer(manager, health)
    var seen = observer.observe(_js_agent(_units2(A, B)), _deadline())
    assert_true(seen.state == ServiceState.live())
    assert_true(seen.health == HealthView.unhealthy(UnhealthyReason.STATUS_NON_2XX))
    _is_some(seen.reason_token(), "status_non_2xx")
    _is_some(seen.health_body, "503 not placeable: memory short")

    health.answer_body(URL_A, UInt16(200), _b("ok"))
    var second = observer.observe(_js_agent(_units2(A, B)), _deadline())
    _is_some(second.health_body, "second")

    health.answer_body(URL_B, UInt16(204), _b(""))
    var healed = observer.observe(_js_agent(_units2(A, B)), _deadline())
    assert_true(healed.health == HealthView.healthy())
    _is_none(healed.health_body)


def _body_of(body: List[UInt8]) raises -> Optional[String]:
    """The body the observation of the job agent's one live instance carries, when its health URL answers 503 with `body`."""
    var manager = FakeServiceManager()
    var health = FakeHealthClient()
    manager.set(A, ActiveState.ACTIVE, _pid(11))
    health.answer_body(URL_A, UInt16(503), body.copy())
    var seen = _observer(manager, health).observe(_js_agent(_units(A)), _deadline())
    return seen.health_body.copy()


def _bounded(body: List[UInt8], want: Optional[String], label: String) raises:
    """The body `body` is carried as `want`, never over the heartbeat's bound."""
    var got = _body_of(body)
    if want:
        _is_some(got, want.value(), label)
        assert_true(got.value().byte_length() <= MAX_HEALTH_BODY, label)
    else:
        _is_none(got, label)


# Proves the body is text the heartbeat can carry: invalid UTF-8 replaced, every control character a space, white space
# trimmed, cut to 160 bytes at a character's boundary (a two-byte character that would end at byte 161 is left out whole); an
# empty or blank body is none, and so is the body of a failure that was not an answer (no URL could be made, no answer).
# Catches a body over the heartbeat's 160 bytes (which the coordinator would refuse), a cut inside a character, or control
# characters sent on.
def test_the_body_is_bounded_text() raises:
    var long = _rep("x", 200)
    var accent = _b(_rep("a", 159))
    accent.append(UInt8(0xC3))
    accent.append(UInt8(0xA9))
    var control = _b("a\tb")
    control.append(UInt8(0))
    control.extend(_b("c"))
    control.append(UInt8(0x1B))
    control.extend(_b("d"))
    var invalid = _b("bad ")
    invalid.append(UInt8(0xFF))
    invalid.extend(_b(" byte"))
    _bounded(_b("  503 busy\r\n"), Optional[String]("503 busy"), "trimmed")
    _bounded(control, Optional[String]("a b c d"), "control characters")
    _bounded(invalid, Optional[String]("bad � byte"), "invalid UTF-8")
    _bounded(_b(long), Optional[String](_rep("x", 160)), "long")
    _bounded(accent, Optional[String](_rep("a", 159)), "a character that straddles the bound")
    _bounded(_b(""), Optional[String](), "empty")
    _bounded(_b(" \r\n\t "), Optional[String](), "blank")

    var manager = FakeServiceManager()
    var health = FakeHealthClient()
    manager.set(A, ActiveState.ACTIVE, _pid(11))
    var seen = _observer(manager, health).observe(_js_agent(_units(A)), _deadline())
    assert_true(seen.health == HealthView.unhealthy(UnhealthyReason.UNREACHABLE))
    _is_none(seen.health_body)
    var unnumbered = "js-agent.service"
    manager.set(unnumbered, ActiveState.ACTIVE, _pid(13))
    var invalid_url = _observer(manager, health).observe(_js_agent(_units(unnumbered)), _deadline())
    assert_true(invalid_url.health == HealthView.unhealthy(UnhealthyReason.URL_INVALID))
    _is_none(invalid_url.health_body)


# Proves a service with no run units whose health URL answers 503 carries the body as a live one does. Catches the body kept
# only for a service observed through its units.
def test_an_unmonitored_service_answering_503_carries_its_body() raises:
    var manager = FakeServiceManager()
    var health = FakeHealthClient()
    health.answer_body(URL_A, UInt16(503), _b("draining"))
    var svc = ServiceInput(
        "js-agent",
        Optional[Current](Current(List[String](), Optional[String](URL_A))),
        Optional[String]("3.2.0"),
    )
    var seen = _observer(manager, health).observe(svc, _deadline())
    assert_true(seen.state == ServiceState.unmonitored())
    _is_some(seen.health_body, "draining")


# Proves the delete character (7F) and the controls of the second block of Latin-1 (U+0080 to U+009F, two bytes each) are
# each one space in a body, as Rust's `char::is_control` has them, and that the characters around that block (U+00A1, and a
# C2 that begins nothing in it) stay. Catches a control character sent to the coordinator, and a character next to the block
# taken for one of it.
def test_the_body_turns_delete_and_the_latin_1_controls_into_spaces() raises:
    var body = _b("a")
    body.append(UInt8(0x7F))
    body.extend(_b("b"))
    body.append(UInt8(0xC2))
    body.append(UInt8(0x80))
    body.extend(_b("c"))
    body.append(UInt8(0xC2))
    body.append(UInt8(0x9F))
    body.extend(_b("d"))
    body.append(UInt8(0xC2))
    body.append(UInt8(0xA1))
    body.extend(_b("e"))
    _bounded(body, Optional[String]("a b c d¡e"), "delete and the controls of Latin-1")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
