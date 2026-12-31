# =============================================================================
# ports.mojo -- the two ports of the package and the data that crosses them: `Fetcher`, which downloads one URL into a
# `Sink`, and `Verifier`, which checks one attestation offline.
# =============================================================================
#
# The port of crates/hostkeeper-package/src/ports.rs. `net` and `gh` are the real adapters of the ports; the tests use the
# fakes of `fakes`.
#
# Deviations from the Rust: a trait object (`&mut dyn Sink`, `&dyn Clock`) is a type parameter (`get[S: Sink]`,
# `remaining_secs[C: StepClock]`); a sink ends a transfer by raising `Stop` (Rust returns `Err(Stop)`); a duration of
# seconds is a count of seconds (`Limit.connect_timeout_secs`); Rust's `Debug` of a `Request` is its `write_to`, which shows
# the credential as `<redacted>`; the borrowed fields of `Request` and `Attest` are owned copies, and `Attest.archive` and
# `Attest.bundle` are paths as text; `thiserror`'s messages are the `write_to` of `NetError` and `VerifyError`.
# =============================================================================

from hostkeeper_config import debug_str
from hostkeeper_config.daemon import Sha256Hex, TrustedSigners
from hostkeeper_steps.clock import StepClock, Stamp


struct Url(Copyable, Equatable, Movable, Writable):
    """A URL of a blob in one of the host's stores, made by the store (`Store` of the module `stores`) from its base and the blob's locator
    or digest. Nothing else makes one in production, so a fetch can only reach a store the host defines."""

    var _text: String

    def __init__(out self, *, _checked: String):
        self._text = _checked.copy()

    @staticmethod
    def new(text: String) -> Self:
        """The URL `text`: for the stores, and for the tests of an adapter."""
        return Self(_checked=text)

    def as_str(self) -> String:
        """The URL as text."""
        return self._text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: `Url("https://...")`."""
        writer.write("Url(", debug_str(self._text), ")")


struct Limit(Copyable, Equatable, Movable, Writable):
    """The bounds of one transfer."""

    var connect_timeout_secs: UInt64
    """The longest the adapter waits to connect, in seconds."""
    var deadline: Stamp
    """When the whole transfer must have ended, on the injected clock."""

    def __init__(out self, connect_timeout_secs: UInt64, var deadline: Stamp):
        self.connect_timeout_secs = connect_timeout_secs
        self.deadline = deadline^

    def __eq__(self, other: Self) -> Bool:
        return self.connect_timeout_secs == other.connect_timeout_secs and self.deadline == other.deadline

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Limit { connect_timeout_secs: ", self.connect_timeout_secs, ", deadline: ", self.deadline, " }")


def remaining_secs[C: StepClock](deadline: Stamp, clock: C) -> UInt64:
    """The seconds left until `deadline` on `clock`: `0` once it has passed, and `0` when the host may have booted since it
    was set, its boot id or the clock's being another or unknown (the time before a reboot is unknown)."""
    var now = Stamp.now(clock)
    if not deadline.same_boot(now):
        return 0
    if now.mono_secs >= deadline.mono_secs:
        return 0
    return deadline.mono_secs - now.mono_secs


def after(start: Stamp, secs: UInt64) -> Stamp:
    """`start` plus `secs`, on the same boot, saturating."""
    var sum = start.mono_secs + secs
    if sum < start.mono_secs:
        sum = 0xFFFFFFFFFFFFFFFF
    return Stamp(start.boot_id.copy(), sum)


struct Stop(Copyable, Equatable, Movable, Writable):
    """The sink's answer that ends a transfer: the adapter reads nothing more and answers `Got.stopped()`. The sink knows why
    it stopped; the adapter does not need to."""

    def __init__(out self):
        pass

    def __eq__(self, other: Self) -> Bool:
        return True

    def __ne__(self, other: Self) -> Bool:
        return False

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Stop")


trait Sink(Deinitable, Movable):
    """Where a transfer's bytes go, in order, as they arrive. Each method raises `Stop` to end the transfer."""

    def begin(mut self, content_length: Optional[UInt64]) raises Stop:
        """Called once, after the response head and before the first byte, with the length the server announced, if it
        announced one."""
        ...

    def chunk(mut self, bytes: List[UInt8]) raises Stop:
        """Called for each chunk of the body, in order."""
        ...


struct Got(Copyable, Equatable, Movable, Writable):
    """How a transfer ended when the network did not fail it."""

    comptime COMPLETE: Int = 0
    """Every byte of the body went to the sink."""
    comptime STOPPED: Int = 1
    """The sink stopped the transfer."""
    var kind: Int
    """`COMPLETE` or `STOPPED`."""

    def __init__(out self, kind: Int):
        self.kind = kind

    @staticmethod
    def complete() -> Self:
        """Every byte of the body went to the sink."""
        return Self(Self.COMPLETE)

    @staticmethod
    def stopped() -> Self:
        """The sink stopped the transfer."""
        return Self(Self.STOPPED)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.COMPLETE:
            writer.write("Complete")
        else:
            writer.write("Stopped")


struct NetError(Copyable, Equatable, Movable, Writable):
    """Why the network did not deliver a body."""

    comptime CONNECT: Int = 0
    """Could not connect, or the request was not answered."""
    comptime STATUS: Int = 1
    """A status other than 2xx, a redirect included."""
    comptime TRUNCATED: Int = 2
    """The body ended before the length the server announced."""
    comptime DEADLINE_EXCEEDED: Int = 3
    """The transfer did not end before its deadline."""
    comptime IO: Int = 4
    """Reading the body failed."""
    var kind: Int
    """Which failure this is."""
    var code: UInt16
    """For `STATUS`: the status the server answered with."""

    def __init__(out self, kind: Int, code: UInt16):
        self.kind = kind
        self.code = code

    @staticmethod
    def connect() -> Self:
        return Self(Self.CONNECT, 0)

    @staticmethod
    def status(code: UInt16) -> Self:
        return Self(Self.STATUS, code)

    @staticmethod
    def truncated() -> Self:
        return Self(Self.TRUNCATED, 0)

    @staticmethod
    def deadline_exceeded() -> Self:
        return Self(Self.DEADLINE_EXCEEDED, 0)

    @staticmethod
    def io() -> Self:
        return Self(Self.IO, 0)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.code == other.code

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.CONNECT:
            writer.write("could not connect, or the request was not answered")
        elif self.kind == Self.STATUS:
            writer.write("the server answered with status ", self.code)
        elif self.kind == Self.TRUNCATED:
            writer.write("the body ended before the length the server announced")
        elif self.kind == Self.DEADLINE_EXCEEDED:
            writer.write("the transfer did not end before its deadline")
        else:
            writer.write("reading the body failed")


def _is_authority_byte(b: Int) -> Bool:
    """Whether `b` may be in the authority of a URL: letters, digits and `-._~!$&'()*+,;=:%[]@`."""
    if b >= 0x30 and b <= 0x39:
        return True
    if (b >= 0x41 and b <= 0x5A) or (b >= 0x61 and b <= 0x7A):
        return True
    var punct = String("-._~!$&'()*+,;=:%[]@").as_bytes()
    for i in range(len(punct)):
        if Int(punct[i]) == b:
            return True
    return False


def url_origin(url: String) -> Optional[String]:
    """The origin of an `https://` URL: `https://<host>:<port>`, the host in lower case and the port written out (443 when
    the URL names none), so two spellings of one origin are equal. None for any other scheme, a URL with a user name, or
    text that is not a URL."""
    var bytes = url.as_bytes()
    var n = len(bytes)
    var at = url.find("://").or_else(-1)
    if at <= 0:
        return None
    var scheme = String(url[byte=0:at]).lower()
    if scheme != "https":
        return None
    var start = at + 3
    var end = start
    while end < n and bytes[end] != UInt8(ord("/")) and bytes[end] != UInt8(ord("?")) and bytes[end] != UInt8(ord("#")):
        end += 1
    if end == start:
        return None
    for i in range(start, end):
        if not _is_authority_byte(Int(bytes[i])):
            return None
        if bytes[i] == UInt8(ord("@")):
            return None
    var authority = String(url[byte=start:end])
    var host = authority.copy()
    var port = String("")
    if authority.startswith("["):
        var close = authority.find("]").or_else(-1)
        if close < 0:
            return None
        host = String(authority[byte=0 : close + 1])
        var tail = String(authority[byte = close + 1 :])
        if tail.byte_length() > 0:
            if not tail.startswith(":"):
                return None
            port = String(tail[byte=1:])
    else:
        var cut = authority.rfind(":").or_else(-1)
        if cut >= 0:
            host = String(authority[byte=0:cut])
            port = String(authority[byte = cut + 1 :])
    if host.byte_length() == 0:
        return None
    var number = 443
    if port.byte_length() > 0:
        var value = 0
        for b in port.as_bytes():
            if b < UInt8(ord("0")) or b > UInt8(ord("9")):
                return None
            value = value * 10 + (Int(b) - ord("0"))
            if value > 0xFFFFFFFF:
                value = 0xFFFFFFFF
        if value <= 65535:
            number = value
    return Optional[String]("https://" + host.lower() + ":" + String(number))


struct Request(Copyable, Movable, Writable):
    """One request of a store: a URL, the credential it may carry, and what the fetcher may do on the way. A credential is for
    `origin` only."""

    var url: Url
    """The blob's URL."""
    var authorization: Optional[String]
    """The value of the `Authorization` header to send, if any. Dropped for good at the first redirect to an origin other than
    `origin`. Never shown by `write_to`."""
    var origin: String
    """The origin (see `url_origin`) the credential may be sent to and a token challenge may be answered for: the store's base
    origin."""
    var redirects: UInt32
    """How many redirects may be followed, each to an `https://` URL. One more is a status error."""
    var answer_challenge: Bool
    """Whether a `401` with a `Bearer` challenge whose realm is on `origin` may be answered with one token request (carrying
    the `Basic` credential if there is one) and a retry."""

    def __init__(
        out self,
        var url: Url,
        var authorization: Optional[String],
        origin: String,
        redirects: UInt32,
        answer_challenge: Bool,
    ):
        self.url = url^
        self.authorization = authorization^
        self.origin = origin.copy()
        self.redirects = redirects
        self.answer_challenge = answer_challenge

    @staticmethod
    def plain(var url: Url) -> Self:
        """A request for `url` with no credential, no redirect and no challenge answered: what `Fetcher.get` is."""
        return Self(url^, None, String(), 0, False)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it, the credential as `<redacted>`."""
        writer.write("Request { url: ", self.url, ", authorization: ")
        if self.authorization:
            writer.write('Some("<redacted>")')
        else:
            writer.write("None")
        writer.write(
            ", origin: ", debug_str(self.origin), ", redirects: ", self.redirects, ", answer_challenge: ", self.answer_challenge, " }"
        )


trait Fetcher(Copyable, Deinitable, Movable):
    """Downloads one URL."""

    def get[S: Sink](self, url: Url, mut sink: S, limit: Limit) raises NetError -> Got:
        """Sends one request for `url` and gives the body to `sink`: `Sink.begin` once, then `Sink.chunk` for each chunk,
        stopping at once when the sink raises `Stop`. Answers `Got.complete()` only when the whole body was delivered, and
        never waits past `limit.deadline`."""
        ...

    def get_request[S: Sink](self, request: Request, mut sink: S, limit: Limit) raises NetError -> Got:
        """`get` for a store's `request`. The default asks for the request's URL alone and ignores the rest, so a fetcher
        that knows no credential or redirect keeps working; `net.NetFetcher` follows the redirects, sends the credential
        and answers the challenge as the request allows."""
        return self.get(request.url, sink, limit)


struct CommitId(Copyable, Equatable, Movable, Writable):
    """A commit, as a source digest: 40 or 64 lower-case hex digits."""

    var _text: String

    def __init__(out self, *, _checked: String):
        self._text = _checked.copy()

    @staticmethod
    def new(text: String) -> Optional[Self]:
        """`text` as a commit, or none when it is not 40 or 64 lower-case hex digits."""
        var bytes = text.as_bytes()
        var count = len(bytes)
        if count != 40 and count != 64:
            return None
        for b in bytes:
            var digit = b >= UInt8(ord("0")) and b <= UInt8(ord("9"))
            var lower = b >= UInt8(ord("a")) and b <= UInt8(ord("f"))
            if not (digit or lower):
                return None
        return Optional[Self](Self(_checked=text))

    def as_str(self) -> String:
        """The commit as text."""
        return self._text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: `CommitId("...")`."""
        writer.write("CommitId(", debug_str(self._text), ")")


comptime MAX_SOURCE_REF: Int = 256
"""The most bytes of a `SourceRef`."""


struct SourceRef(Copyable, Equatable, Movable, Writable):
    """A git ref an attestation was made on: `refs/` and 1 to `MAX_SOURCE_REF` bytes in all of letters, digits and `. _ - + /`,
    with no empty, `.` or `..` component. It is passed to the verifier as one argument, so what could not be a ref is refused
    here."""

    var _text: String

    def __init__(out self, *, _checked: String):
        self._text = _checked.copy()

    @staticmethod
    def new(text: String) -> Optional[Self]:
        """`text` as a ref, or none when it is not one."""
        var bytes = text.as_bytes()
        if len(bytes) > MAX_SOURCE_REF:
            return None
        for b in bytes:
            var alnum = (
                (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
                or (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
                or (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))
            )
            var punct = b == UInt8(ord(".")) or b == UInt8(ord("_")) or b == UInt8(ord("-"))
            var more = b == UInt8(ord("+")) or b == UInt8(ord("/"))
            if not (alnum or punct or more):
                return None
        if not text.startswith("refs/"):
            return None
        var rest = String(text[byte=5:])
        for component in rest.split("/"):
            var part = String(component)
            if part == "" or part == "." or part == "..":
                return None
        return Optional[Self](Self(_checked=text))

    def as_str(self) -> String:
        """The ref as text."""
        return self._text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: `SourceRef("...")`."""
        writer.write("SourceRef(", debug_str(self._text), ")")


struct Attest(Copyable, Movable):
    """What the verifier is asked: is `archive`, whose SHA-256 is `sha256`, attested by `bundle` for `commit` on `source_ref`,
    by `signers`? `commit` and `source_ref` are what the bundle itself names; the verifier checks them against the signed
    certificate, so a bundle that lies about either fails."""

    var archive: String
    """The path of the archive."""
    var bundle: String
    """The path of the bundle."""
    var sha256: Sha256Hex
    """The archive's SHA-256."""
    var commit: CommitId
    """The commit the bundle names."""
    var source_ref: SourceRef
    """The ref the bundle's certificate names."""
    var signers: TrustedSigners
    """Whose attestation is trusted."""
    var deadline: Stamp
    """When the verifier must have answered, on the injected clock."""

    def __init__(
        out self,
        archive: String,
        bundle: String,
        var sha256: Sha256Hex,
        var commit: CommitId,
        var source_ref: SourceRef,
        var signers: TrustedSigners,
        var deadline: Stamp,
    ):
        self.archive = archive.copy()
        self.bundle = bundle.copy()
        self.sha256 = sha256^
        self.commit = commit^
        self.source_ref = source_ref^
        self.signers = signers^
        self.deadline = deadline^


struct Attested(Copyable, Equatable, Movable, Writable):
    """What a verifier confirmed."""

    var commit: CommitId
    """The commit."""
    var source_ref: SourceRef
    """The ref."""

    def __init__(out self, var commit: CommitId, var source_ref: SourceRef):
        self.commit = commit^
        self.source_ref = source_ref^

    def __eq__(self, other: Self) -> Bool:
        return self.commit == other.commit and self.source_ref == other.source_ref

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Attested { commit: ", self.commit, ", source_ref: ", self.source_ref, " }")


struct VerifyError(Copyable, Equatable, Movable, Writable):
    """Why a verifier did not confirm an attestation."""

    comptime UNAVAILABLE: Int = 0
    """The verifier could not be run, or gave no verdict: nothing is known about the package."""
    comptime TIMED_OUT: Int = 1
    """The verifier did not answer before the deadline."""
    comptime REJECTED: Int = 2
    """The verifier's verdict: not attested by the trusted signer. The text is for the log."""
    var kind: Int
    """Which answer this is."""
    var text: String
    """For `REJECTED`: the verifier's complaint."""

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    @staticmethod
    def unavailable() -> Self:
        return Self(Self.UNAVAILABLE, String())

    @staticmethod
    def timed_out() -> Self:
        return Self(Self.TIMED_OUT, String())

    @staticmethod
    def rejected(text: String) -> Self:
        return Self(Self.REJECTED, text)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.UNAVAILABLE:
            writer.write("the verifier is unavailable")
        elif self.kind == Self.TIMED_OUT:
            writer.write("the verifier ran out of time")
        else:
            writer.write("not attested by the trusted signer: ", self.text)


trait Verifier(Copyable, Deinitable, Movable):
    """Checks one attestation offline."""

    def verify(self, request: Attest) raises VerifyError -> Attested:
        """What the attestation confirms, or why it does not."""
        ...
