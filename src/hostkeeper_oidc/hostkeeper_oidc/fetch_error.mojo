# =============================================================================
# fetch_error.mojo -- why the issuer's keys could not be fetched.
# =============================================================================
#
# The port of `FetchCause`, `DiscoveryError` and `FetchError` of crates/hostkeeper-oidc/src/https.rs. Each is one struct
# with a `kind` (the Rust variant) and the payload its kinds use; the text is the Rust `#[error(...)]` text. Where the
# Rust cause was another crate's error (hyper, rustls, serde_json, std), the cause here keeps that crate's text as the
# `detail` its getter gives it. `FetchCause.TIMED_OUT` is a getter's way of saying a request was not answered in time:
# `HttpsKeys` turns it into `FetchError.TIMED_OUT`, so it is never printed.
# =============================================================================


struct FetchCause(Copyable, ImplicitlyCopyable, Movable, Writable):
    """Why one HTTPS request for a document failed."""

    comptime URI: Int = 0
    """The URL is not a URI; `detail` is why."""
    comptime NOT_HTTPS: Int = 1
    """The URL is not `https://`."""
    comptime SERVER_NAME: Int = 2
    """The URL's host is not a name or address TLS can verify."""
    comptime CONNECT: Int = 3
    """The connection could not be made."""
    comptime TLS: Int = 4
    """The TLS handshake failed."""
    comptime HTTP: Int = 5
    """HTTP failed after the handshake."""
    comptime REQUEST: Int = 6
    """The request could not be built."""
    comptime STATUS: Int = 7
    """The server answered with a status that is not a success; `detail` is `status <code> <reason>`."""
    comptime BODY: Int = 8
    """The body could not be read, or is longer than `MAX_DOCUMENT_BYTES` (`length limit exceeded`)."""
    comptime TIMED_OUT: Int = 9
    """The request was not answered in time."""

    var kind: Int
    """One of the constants above."""
    var detail: String
    """The text of the cause, as its source wrote it (empty for `NOT_HTTPS`)."""

    def __init__(out self, kind: Int, detail: String = ""):
        """A cause of `kind` whose text is `detail`."""
        self.kind = kind
        self.detail = detail

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `#[error(...)]` text of this cause."""
        if self.kind == Self.NOT_HTTPS:
            writer.write("not https")
        else:
            writer.write(self.detail)


struct DiscoveryError(Copyable, ImplicitlyCopyable, Movable, Writable):
    """Why a discovery document is refused."""

    comptime NOT_JSON: Int = 0
    """The document is not JSON; `detail` is the parser's text."""
    comptime OTHER_ISSUER: Int = 1
    """The document is another issuer's; `detail` is the issuer asked."""
    comptime OFF_ORIGIN: Int = 2
    """`jwks_uri` is not on the issuer's origin."""
    comptime NO_JWKS_URI: Int = 3
    """The document has no `jwks_uri`."""

    var kind: Int
    """One of the constants above."""
    var detail: String
    """The parser's text (NOT_JSON) or the issuer asked (OTHER_ISSUER)."""

    def __init__(out self, kind: Int, detail: String = ""):
        """An error of `kind`."""
        self.kind = kind
        self.detail = detail

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `#[error(...)]` text of this kind."""
        if self.kind == Self.NOT_JSON:
            writer.write(self.detail)
        elif self.kind == Self.OTHER_ISSUER:
            writer.write("its issuer is not ", self.detail)
        elif self.kind == Self.OFF_ORIGIN:
            writer.write("jwks_uri is not on the issuer's origin")
        else:
            writer.write("no jwks_uri")


def _no_cause() -> FetchCause:
    """The cause of a `FetchError` that has none."""
    return FetchCause(FetchCause.NOT_HTTPS)


def _no_reason() -> DiscoveryError:
    """The reason of a `FetchError` that has none."""
    return DiscoveryError(DiscoveryError.NO_JWKS_URI)


struct FetchError(Copyable, ImplicitlyCopyable, Movable, Writable):
    """Why the issuer's keys could not be fetched; every kind names the URL asked."""

    comptime FAILED: Int = 0
    """A request failed; `cause` says why."""
    comptime TIMED_OUT: Int = 1
    """A request was not answered in time."""
    comptime DISCOVERY: Int = 2
    """The discovery document is not the issuer's, or lacks a usable `jwks_uri`; `reason` says why."""
    comptime NOT_UTF8: Int = 3
    """The JWKS is not UTF-8; `detail` says where the text stops being UTF-8."""

    var kind: Int
    """One of the constants above."""
    var url: String
    """The URL requested."""
    var cause: FetchCause
    """What went wrong (FAILED)."""
    var reason: DiscoveryError
    """What is wrong with the document (DISCOVERY)."""
    var detail: String
    """Where the text stops being UTF-8 (NOT_UTF8)."""

    def __init__(
        out self,
        kind: Int,
        url: String,
        cause: FetchCause,
        reason: DiscoveryError,
        detail: String,
    ):
        """An error of `kind` for `url`, with the payload its kind uses (the others are any value)."""
        self.kind = kind
        self.url = url
        self.cause = cause
        self.reason = reason
        self.detail = detail

    @staticmethod
    def failed(url: String, cause: FetchCause) -> Self:
        """The request for `url` failed for `cause`."""
        return Self(Self.FAILED, url, cause, _no_reason(), "")

    @staticmethod
    def timed_out(url: String) -> Self:
        """The request for `url` was not answered in time."""
        return Self(Self.TIMED_OUT, url, _no_cause(), _no_reason(), "")

    @staticmethod
    def discovery(url: String, reason: DiscoveryError) -> Self:
        """The discovery document at `url` is refused for `reason`."""
        return Self(Self.DISCOVERY, url, _no_cause(), reason, "")

    @staticmethod
    def not_utf8(url: String, detail: String) -> Self:
        """The JWKS at `url` is not UTF-8: `detail` says where it stops being."""
        return Self(Self.NOT_UTF8, url, _no_cause(), _no_reason(), detail)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `#[error(...)]` text of this kind."""
        writer.write(self.url, ": ")
        if self.kind == Self.FAILED:
            writer.write(self.cause)
        elif self.kind == Self.TIMED_OUT:
            writer.write("timed out")
        elif self.kind == Self.DISCOVERY:
            writer.write(self.reason)
        else:
            writer.write(self.detail)
