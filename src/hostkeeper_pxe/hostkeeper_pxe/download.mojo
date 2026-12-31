# =============================================================================
# download.mojo -- one HTTPS GET into a writer, through the daemon's `Transport`. The port of
# crates/hostkeeper-pxe/src/download.rs: a status other than 2xx is refused before a byte is written, and the body goes
# through `copy`, so it is measured as it is written and stopped at its cap. The transport's own total timeout bounds the
# transfer.
# =============================================================================

from hostkeeper_package.net import BodyReader, Response, Timeouts, Transport
from hostkeeper_package.ports import NetError
from hostkeeper_steps._sys import IoError

from hostkeeper_pxe.copy import ByteSink, CopyError, Measured, Source, copy


struct DownloadError(Copyable, Movable, Writable):
    """Why a download did not deliver its body."""

    comptime NET: Int = 0
    """No response: no connection, a refused handshake, the transport's timeout."""
    comptime STATUS: Int = 1
    """A response whose status is not 2xx (after any redirect the transport follows)."""
    comptime BODY: Int = 2
    """The body: too large, a read that failed, or a write that failed."""
    var kind: Int
    var net: NetError
    var status: UInt16
    var body: CopyError

    def __init__(out self, kind: Int, var net: NetError, status: UInt16, var body: CopyError):
        self.kind = kind
        self.net = net^
        self.status = status
        self.body = body^

    @staticmethod
    def from_net(var net: NetError) -> Self:
        return Self(Self.NET, net^, 0, CopyError.too_large(0))

    @staticmethod
    def from_status(status: UInt16) -> Self:
        return Self(Self.STATUS, NetError.connect(), status, CopyError.too_large(0))

    @staticmethod
    def from_body(var body: CopyError) -> Self:
        return Self(Self.BODY, NetError.connect(), 0, body^)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NET:
            writer.write(self.net)
        elif self.kind == Self.STATUS:
            writer.write("the server answered with status ", self.status)
        else:
            writer.write(self.body)


struct ResponseSource[B: BodyReader](Source, Movable):
    """A response's body as a `Source`: a read of the transport's body that fails is an `IoError` with the transport's text
    (`timed out`, `unexpected end of file`, `connection reset`, `read failed`)."""

    var response: Response[Self.B]

    def __init__(out self, var response: Response[Self.B]):
        self.response = response^

    def read(mut self, max: Int) raises IoError -> List[UInt8]:
        try:
            return self.response.body.read(max)
        except e:
            raise IoError.other(String(e))


def download[
    T: Transport, W: ByteSink
](transport: T, url: String, timeouts: Timeouts, cap: UInt64, mut to: W) raises DownloadError -> Measured:
    """GETs `url` and copies its body into `to`, at most `cap` bytes."""
    var response: Response[T.Body]
    try:
        response = transport.open(url, timeouts)
    except e:
        raise DownloadError.from_net(e.copy())
    if response.status < 200 or response.status >= 300:
        raise DownloadError.from_status(response.status)
    var source = ResponseSource[T.Body](response^)
    try:
        return copy(source, to, cap)
    except e:
        raise DownloadError.from_body(e.copy())
