# =============================================================================
# testing.mojo -- the test doubles of this package's tests: the port of crates/hostkeeper-pxe/src/testing/mod.rs. The
# network (`FakeTransport`), a reader that breaks (`BrokenReader`), a writer that fails (`Failing`), a scratch directory for
# one test, the timeouts the tests pass, and the SHA-256 of bytes. The clock is hostkeeper_steps' `FakeClock`, and `gh` is
# `testing_bundle.FakeGh`; the files a release holds are `testing_iso`, `testing_deb`, `testing_release`.
#
# Deviation from the Rust: the fake's body fails with `ReadError.connection_reset()`, whose text is `connection reset`
# (hostkeeper_package's `ReadError` has a kind and no message; Rust's fake says `the connection was reset`).
# =============================================================================

from runtime_paths import test_tmpdir
from std.memory import ArcPointer

from hostkeeper_package.net import BodyReader, ReadError, Response, Timeouts, Transport
from hostkeeper_package.ports import NetError
from hostkeeper_steps._sys import IoError
from hostkeeper_steps.fakes import scratch as steps_scratch

from hostkeeper_pxe.copy import BytesSource, ByteSink, Source, sha256_hex as digest_hex


def sha256_hex(bytes: List[UInt8]) -> String:
    """The SHA-256 of `bytes`, as 64 lowercase hex digits."""
    return digest_hex(Span(bytes))


def bytes_of(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    out.extend(text.as_bytes())
    return out^


def scratch(name: String) raises -> String:
    """A new empty directory for the test `name`, below the test's scratch directory: what an earlier run left is removed."""
    return steps_scratch(test_tmpdir(), "pxe_" + name)


def timeouts() -> Timeouts:
    """The timeouts the tests pass; the fakes ignore them."""
    return Timeouts(30, 60)


struct BrokenReader(Source, Movable):
    """A reader that yields its bytes, then fails with `message`."""

    var bytes: BytesSource
    var message: String

    def __init__(out self, var bytes: List[UInt8], message: String):
        self.bytes = BytesSource(bytes^)
        self.message = message.copy()

    def read(mut self, max: Int) raises IoError -> List[UInt8]:
        var got = self.bytes.read(max)
        if len(got) == 0:
            raise IoError.other(self.message)
        return got^


struct Failing(ByteSink, Movable):
    """A writer whose writes, or whose flushes, fail with an error."""

    var write_error: Optional[IoError]
    var flush_error: Optional[IoError]

    def __init__(out self, var write_error: Optional[IoError], var flush_error: Optional[IoError]):
        self.write_error = write_error^
        self.flush_error = flush_error^

    @staticmethod
    def writes(var error: IoError) -> Self:
        return Self(Optional[IoError](error^), None)

    @staticmethod
    def flushes(var error: IoError) -> Self:
        return Self(None, Optional[IoError](error^))

    def write_all(mut self, data: List[UInt8]) raises IoError:
        if self.write_error:
            raise self.write_error.value().copy()

    def flush(mut self) raises IoError:
        if self.flush_error:
            raise self.flush_error.value().copy()


struct Serve(Copyable, Movable):
    """What the fake network answers for a URL."""

    comptime BODY: Int = 0
    """A 200 with this body."""
    comptime STATUS: Int = 1
    """This status and an empty body."""
    comptime FAIL: Int = 2
    """No response."""
    comptime BROKEN: Int = 3
    """A 200 whose body yields these bytes, then fails."""
    var kind: Int
    var bytes: List[UInt8]
    var status: UInt16
    var error: NetError

    def __init__(out self, kind: Int, var bytes: List[UInt8], status: UInt16, var error: NetError):
        self.kind = kind
        self.bytes = bytes^
        self.status = status
        self.error = error^

    @staticmethod
    def body(var bytes: List[UInt8]) -> Self:
        return Self(Self.BODY, bytes^, 200, NetError.connect())

    @staticmethod
    def of_status(status: UInt16) -> Self:
        return Self(Self.STATUS, List[UInt8](), status, NetError.connect())

    @staticmethod
    def fail(var error: NetError) -> Self:
        return Self(Self.FAIL, List[UInt8](), 0, error^)

    @staticmethod
    def broken(var bytes: List[UInt8]) -> Self:
        return Self(Self.BROKEN, bytes^, 200, NetError.connect())


struct FakeBody(BodyReader, Movable):
    """The body of a fake response: its bytes, then the end, or then a connection that resets."""

    var bytes: List[UInt8]
    var at: Int
    var broken: Bool

    def __init__(out self, var bytes: List[UInt8], broken: Bool):
        self.bytes = bytes^
        self.at = 0
        self.broken = broken

    def read(mut self, max: Int) raises ReadError -> List[UInt8]:
        if self.at >= len(self.bytes):
            if self.broken:
                raise ReadError.connection_reset()
            return List[UInt8]()
        var end = min(len(self.bytes), self.at + max)
        var out = List[UInt8]()
        out.extend(Span(self.bytes)[self.at : end])
        self.at = end
        return out^


struct _Routes(Movable):
    var urls: List[String]
    var serves: List[Serve]
    var asked: List[String]

    def __init__(out self):
        self.urls = List[String]()
        self.serves = List[Serve]()
        self.asked = List[String]()


struct FakeTransport(Transport, Copyable, Movable):
    """The network of the tests: an answer per URL (404 for any other), and the URLs asked for, in order. Its copies share
    its routes and its log."""

    comptime Body = FakeBody
    var _state: ArcPointer[_Routes]

    def __init__(out self):
        self._state = ArcPointer[_Routes](_Routes())

    def route(self, url: String, var serve: Serve):
        """Answers `url` with `serve`; a URL that had an answer has this one instead."""
        for i in range(len(self._state[].urls)):
            if self._state[].urls[i] == url:
                self._state[].serves[i] = serve^
                return
        self._state[].urls.append(url.copy())
        self._state[].serves.append(serve^)

    def asked(self) -> List[String]:
        """The URL of every request seen, in order."""
        return self._state[].asked.copy()

    def open(self, url: String, timeouts: Timeouts) raises NetError -> Response[FakeBody]:
        self._state[].asked.append(url.copy())
        var found = -1
        for i in range(len(self._state[].urls)):
            if self._state[].urls[i] == url:
                found = i
        if found < 0:
            return Response[FakeBody](404, None, None, None, FakeBody(List[UInt8](), False))
        var serve = self._state[].serves[found].copy()
        if serve.kind == Serve.BODY:
            return Response[FakeBody](200, None, None, None, FakeBody(serve.bytes.copy(), False))
        if serve.kind == Serve.STATUS:
            return Response[FakeBody](serve.status, None, None, None, FakeBody(List[UInt8](), False))
        if serve.kind == Serve.FAIL:
            raise serve.error.copy()
        return Response[FakeBody](200, None, None, None, FakeBody(serve.bytes.copy(), True))
