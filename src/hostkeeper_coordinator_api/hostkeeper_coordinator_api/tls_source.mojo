# =============================================================================
# tls_source.mojo -- the TLS files of a listener, and what a look at them does.
# =============================================================================
#
# The port of crates/hostkeeper-tls/src/source.rs. A `TlsSource` is a listener's certificate, key and (for mutual TLS) client CA: read from three files at
# start, or made of PEM text and never read again. `reload` is one look at the files: the digest of what is there is compared with the last look's, and a
# difference is built (certificate and key go together, the leaf is X.509 and not expired, the client CA holds a certificate s2n takes as an anchor); what
# builds is remembered as the pair to serve and handed to the listener once (`take_pending`), what does not is counted and the pair in use stays. A bad state
# is counted once: a second look at the same bad files does no work. The TLS engine is komira's `ServerTls`; this module decides, and the listener swaps the
# pair a look applied into its `ServerTls` at the top of its next round (`ServerTls.swap` reads the client CA file again itself).
#
# A copy of a `TlsSource` is another handle to the same source, so the program that looks at the files (the file lane's `reload_all`) and the listener that
# takes the pair hold one source.
#
# Differences from the Rust, stated:
#   * The Rust source hands out a `rustls::ServerConfig`; here the result of a look is the pair of PEM texts (`PemPair`), which the listener's `ServerTls.swap`
#     takes. The ALPN list and `ClientAuth` (required, optional, extra roots) are the listener's: komira has optional client auth only, and the listener's
#     own check makes it required; the enrollment's CA is not an extra root of this source (step H14 writes the merged bundle to the client CA file).
#   * `replace` (a fixed source takes a new pair in memory) and `render_metrics` (no caller outside its own tests) are not ported; a replacement is a new source.
#   * A file may hold the certificates and the key together (the coordinator's server certificate file: the certificate, the CA's and the key), as the
#     Rust reads it with rustls-pemfile: the key is the file's first `... PRIVATE KEY` block and the chain its other blocks (`key_pem_of`, `chain_pem_of`).
#     A file of one kind is taken as it is.
#   * The text of a refusal that comes from the TLS engine is s2n's and komira's where the Rust's was rustls's; the kind of the refusal and the texts of the
#     Rust's own (`read <path>: <source>`, `<path>: <reason>`, the configuration and the expiry) are the Rust's.
# =============================================================================

from std.memory import ArcPointer
from std.os import stat

from clock import now_unix_ms
from crypto.cert import DerTime, x509_parse_certificate
from encoding import pem_decode, pem_label
from http_core.tls import TlsConfig
from log import ArgStr, Field, info, warn
from sync import SpinMutex

from hostkeeper_coordinator_api.tls_digest import pair_digest

comptime MAX_PEM_BYTES: Int = 1024 * 1024
"""The most a certificate, key or client CA file may hold."""

comptime _MODULE = "hostkeeper_coordinator_api.tls_source"


struct TlsError(Copyable, Equatable, Movable, Writable):
    """Why files or text make no TLS configuration; `text` is the refusal."""

    comptime READ: UInt8 = 0
    """A file could not be read: `read <path>: <source>`."""
    comptime PEM: UInt8 = 1
    """A part is no PEM of what it should be: `<path>: <reason>`."""
    comptime CONFIG: UInt8 = 2
    """The parts are each well formed but make no configuration (a key that is not the certificate's): `the files do not make a TLS configuration: <why>`."""
    comptime EXPIRED: UInt8 = 3
    """The leaf's validity has ended: `the certificate expired at <seconds> (seconds since the epoch)`."""

    var kind: UInt8
    var text: String

    def __init__(out self, kind: UInt8, text: String):
        self.kind = kind
        self.text = text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


struct Outcome(Copyable, Equatable, Movable, Writable):
    """What one look at the files did."""

    comptime APPLIED: UInt8 = 0
    """The files changed and make a configuration: it is the one to serve from now."""
    comptime UNCHANGED: UInt8 = 1
    """The files are as they were at the last look, or the source is not watched."""
    comptime REJECTED: UInt8 = 2
    """The files changed and make no configuration: the one in use stays."""

    var kind: UInt8

    def __init__(out self, kind: UInt8):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.APPLIED:
            writer.write("applied")
        elif self.kind == Self.UNCHANGED:
            writer.write("unchanged")
        else:
            writer.write("rejected")


struct Reloads(Copyable, Movable):
    """How many looks ended in each outcome."""

    var applied: UInt64
    var rejected: UInt64
    var unchanged: UInt64

    def __init__(out self, applied: UInt64, rejected: UInt64, unchanged: UInt64):
        self.applied = applied
        self.rejected = rejected
        self.unchanged = unchanged


struct PemPair(Copyable, Movable):
    """The certificate chain and the key, as PEM text."""

    var cert_pem: String
    var key_pem: String

    def __init__(out self, cert_pem: String, key_pem: String):
        self.cert_pem = cert_pem.copy()
        self.key_pem = key_pem.copy()


# ---- one build ------------------------------------------------------------------------------------------------------------------


def _unix(t: DerTime) -> Int64:
    """The unix seconds of a certificate's time (days from civil, after Howard Hinnant)."""
    var y = Int64(Int(t.year))
    var m = Int64(Int(t.month))
    var d = Int64(Int(t.day))
    if m <= 2:
        y -= 1
    var era = y // 400
    var yoe = y - era * 400
    var doy = (153 * ((m + 9) % 12) + 2) // 5 + d - 1
    var doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    var days = era * 146097 + doe - 719468
    return days * 86400 + Int64(Int(t.hour)) * 3600 + Int64(Int(t.minute)) * 60 + Int64(Int(t.second))


def _read_text(path: String) raises TlsError -> String:
    """The text of the file at `path`, at most `MAX_PEM_BYTES`."""
    var text = String()
    var failure = Optional[String]()
    try:
        var size = Int(stat(path).st_size)
        if size > MAX_PEM_BYTES:
            failure = Optional[String](String(size, " bytes, more than the ", MAX_PEM_BYTES, " the file may hold"))
        else:
            with open(path, "r") as file:
                text = file.read()
    except e:
        failure = Optional[String](String(e))
    if failure:
        raise TlsError(TlsError.READ, "read " + path + ": " + failure.value())
    return text^


def _anchor(ca_pem: String, name: String) raises TlsError:
    """Refuses a client CA text that holds no certificate s2n takes as a trust anchor."""
    try:
        var der = pem_decode(ca_pem, "CERTIFICATE")
        _ = x509_parse_certificate(Span(der))
        var trust = TlsConfig()
        trust.wipe_trust()
        trust.add_trust_pem(ca_pem)
    except e:
        raise TlsError(TlsError.PEM, name + ": no usable CA certificate: " + String(e))


def _begin_label(line: String) -> Optional[String]:
    """The label of a PEM `-----BEGIN <label>-----` line, or none."""
    var text = String(line.strip())
    if not text.startswith("-----BEGIN ") or not text.endswith("-----") or text.byte_length() < 16:
        return Optional[String]()
    return Optional[String](String(text[byte=11 : text.byte_length() - 5]))


def _split_key(text: String) -> Tuple[String, String]:
    """The first `... PRIVATE KEY` block of `text` (empty when it has none) and the text without it, line for line."""
    var key = String()
    var rest = String()
    var inside = False
    var taking = False
    var taken = False
    var lines = text.split("\n")
    for i in range(len(lines)):
        var line = String(lines[i])
        if i + 1 < len(lines):
            line += "\n"
        if not inside:
            var label = _begin_label(line)
            if label:
                inside = True
                taking = not taken and label.value().endswith("PRIVATE KEY")
        if taking:
            key += line
        else:
            rest += line
        if inside and String(line.strip()).startswith("-----END "):
            inside = False
            if taking:
                taken = True
            taking = False
    return (key^, rest^)


def key_pem_of(text: String) -> String:
    """The key of a key file: the text itself when its first block is a key (or it holds no key, which the check then refuses), else its first
    `... PRIVATE KEY` block."""
    try:
        if pem_label(text).endswith("PRIVATE KEY"):
            return text.copy()
    except:
        return text.copy()
    var parts = _split_key(text)
    if parts[0].byte_length() == 0:
        return text.copy()
    return parts[0].copy()


def chain_pem_of(text: String) -> String:
    """The certificates of a certificate file: the text itself when it holds no key, else the text without its first `... PRIVATE KEY` block."""
    var parts = _split_key(text)
    if parts[0].byte_length() == 0:
        return text.copy()
    return parts[1].copy()


def _build(
    cert_pem: String,
    key_pem: String,
    ca_pem: Optional[String],
    cert_name: String,
    key_name: String,
    ca_name: String,
    reject_expired: Bool,
) raises TlsError -> Int64:
    """Checks that the parts make a configuration, and gives the end of the leaf's validity in unix seconds. `reject_expired` refuses a leaf whose validity has
    ended (a look does; the first load does not, so a server with a stale certificate can still start)."""
    var der = List[UInt8]()
    try:
        der = pem_decode(cert_pem, "CERTIFICATE")
    except e:
        raise TlsError(TlsError.PEM, cert_name + ": no certificate: " + String(e))
    var not_after = Int64(0)
    try:
        var leaf = x509_parse_certificate(Span(der))
        not_after = _unix(leaf.not_after)
    except e:
        raise TlsError(TlsError.PEM, cert_name + ": the leaf is not an X.509 certificate: " + String(e))
    var label = String()
    try:
        label = pem_label(key_pem)
    except e:
        raise TlsError(TlsError.PEM, key_name + ": no private key: " + String(e))
    if not label.endswith("PRIVATE KEY"):
        raise TlsError(TlsError.PEM, key_name + ": no private key")
    if ca_pem:
        _anchor(ca_pem.value(), ca_name)
    try:
        var config = TlsConfig()
        config.load_cert(cert_pem, key_pem)
    except e:
        raise TlsError(TlsError.CONFIG, "the files do not make a TLS configuration: " + String(e))
    if reject_expired and not_after < now_unix_ms() // 1000:
        raise TlsError(TlsError.EXPIRED, "the certificate expired at " + String(not_after) + " (seconds since the epoch)")
    return not_after


# ---- the source -------------------------------------------------------------------------------------------------------------------


struct _SourceCell(Movable):
    """What the copies of a `TlsSource` share."""

    var mutex: SpinMutex
    var listener: String
    var cert: String
    """The certificate file's path; empty for a source made of text."""
    var key: String
    var client_ca: Optional[String]
    var watch: Bool
    var seen: String
    """What the last look found: the digest of the files, or the reason they could not be read."""
    var applied: UInt64
    var rejected: UInt64
    var unchanged: UInt64
    var pending: Optional[PemPair]
    var not_after: Int64

    def __init__(
        out self,
        listener: String,
        cert: String,
        key: String,
        var client_ca: Optional[String],
        watch: Bool,
        seen: String,
        not_after: Int64,
    ):
        self.mutex = SpinMutex()
        self.listener = listener.copy()
        self.cert = cert.copy()
        self.key = key.copy()
        self.client_ca = client_ca^
        self.watch = watch
        self.seen = seen.copy()
        self.applied = 0
        self.rejected = 0
        self.unchanged = 0
        self.pending = Optional[PemPair]()
        self.not_after = not_after


def _bytes_of(text: String) -> List[UInt8]:
    return List[UInt8](text.as_bytes())


def _digest_of(cert: String, key: String, client_ca: Optional[String]) -> String:
    var c = _bytes_of(cert)
    var k = _bytes_of(key)
    if client_ca:
        return pair_digest(Span(c), Span(k), Optional[List[UInt8]](_bytes_of(client_ca.value())))
    return pair_digest(Span(c), Span(k), Optional[List[UInt8]]())


struct _Look(Movable):
    """What a look read: the files' texts, or why they could not be read."""

    var cert: String
    var key: String
    var client_ca: Optional[String]
    var unreadable: Optional[String]

    def __init__(out self, cert: String, key: String, var client_ca: Optional[String], var unreadable: Optional[String]):
        self.cert = cert.copy()
        self.key = key.copy()
        self.client_ca = client_ca^
        self.unreadable = unreadable^


def _read_files(cert: String, key: String, client_ca: Optional[String]) -> _Look:
    """The texts of the files of a source, or the first reason one cannot be read."""
    try:
        var cert_pem = chain_pem_of(_read_text(cert))
        var key_pem = key_pem_of(_read_text(key))
        var ca_pem = Optional[String]()
        if client_ca:
            ca_pem = Optional[String](_read_text(client_ca.value()))
        return _Look(cert_pem, key_pem, ca_pem^, Optional[String]())
    except e:
        return _Look(String(), String(), Optional[String](), Optional[String](e.text))


struct TlsSource(Copyable, Movable):
    """A listener's TLS files, looked at again by `reload`, and the pair a look applied until the listener takes it."""

    var _cell: ArcPointer[_SourceCell]

    def __init__(out self, var cell: ArcPointer[_SourceCell]):
        self._cell = cell^

    @staticmethod
    def files(listener: String, cert: String, key: String, client_ca: Optional[String], watch: Bool) raises TlsError -> TlsSource:
        """A source of the files `cert`, `key` and (for mutual TLS) `client_ca`, read now: an expired leaf is accepted, any other failure is returned (a
        server that cannot make its configuration does not start). With `watch` false the files are never looked at again."""
        var cert_pem = chain_pem_of(_read_text(cert))
        var key_pem = key_pem_of(_read_text(key))
        var ca_pem = Optional[String]()
        if client_ca:
            ca_pem = Optional[String](_read_text(client_ca.value()))
        var ca_name = String("<client CA>")
        if client_ca:
            ca_name = client_ca.value()
        var not_after = _build(cert_pem, key_pem, ca_pem, cert, key, ca_name, False)
        var seen = "files:" + _digest_of(cert_pem, key_pem, ca_pem)
        return TlsSource(ArcPointer[_SourceCell](_SourceCell(listener, cert, key, client_ca.copy(), watch, seen, not_after)))

    @staticmethod
    def fixed(listener: String, cert_pem: String, key_pem: String, client_ca: Optional[String]) raises TlsError -> TlsSource:
        """A source of PEM text (the client CA, when there is one, too), never looked at again."""
        var not_after = _build(cert_pem, key_pem, client_ca, "<certificate>", "<key>", "<client CA>", False)
        var seen = "files:" + _digest_of(cert_pem, key_pem, client_ca)
        return TlsSource(ArcPointer[_SourceCell](_SourceCell(listener, String(), String(), Optional[String](), False, seen, not_after)))

    def reload(mut self) -> Outcome:
        """One look at the files. Unchanged when the source is not watched or the files are as at the last look; applied when they changed and make a
        configuration (the pair is then held for `take_pending`); rejected when they changed and do not (the pair in use stays). What a look finds is
        remembered whether or not it applies, so a bad state is counted once."""
        self._cell[].mutex.lock()
        var outcome = self._look()
        self._cell[].mutex.unlock()
        return outcome^

    def _look(self) -> Outcome:
        if not self._cell[].watch:
            self._cell[].unchanged += 1
            return Outcome(Outcome.UNCHANGED)
        var read = _read_files(self._cell[].cert, self._cell[].key, self._cell[].client_ca)
        var state = String()
        if read.unreadable:
            state = "unreadable:" + read.unreadable.value()
        else:
            state = "files:" + _digest_of(read.cert, read.key, read.client_ca)
        if state == self._cell[].seen:
            self._cell[].unchanged += 1
            return Outcome(Outcome.UNCHANGED)
        self._cell[].seen = state^
        var failure = Optional[TlsError]()
        if read.unreadable:
            failure = Optional[TlsError](TlsError(TlsError.READ, read.unreadable.value()))
        else:
            var cert_name = self._cell[].cert.copy()
            var key_name = self._cell[].key.copy()
            var ca_name = String("<client CA>")
            if self._cell[].client_ca:
                ca_name = self._cell[].client_ca.value()
            try:
                var not_after = _build(read.cert, read.key, read.client_ca, cert_name, key_name, ca_name, True)
                self._cell[].not_after = not_after
            except e:
                failure = Optional[TlsError](e.copy())
        if failure:
            self._cell[].rejected += 1
            warn["TLS files unusable; previous ones kept", _MODULE](
                Field("listener", ArgStr(self._cell[].listener)), Field("error", ArgStr(failure.value().text))
            )
            return Outcome(Outcome.REJECTED)
        self._cell[].pending = Optional[PemPair](PemPair(read.cert, read.key))
        self._cell[].applied += 1
        info["reloaded the TLS files", _MODULE](Field("listener", ArgStr(self._cell[].listener)))
        return Outcome(Outcome.APPLIED)

    def reloads(self) -> Reloads:
        """How many looks applied, rejected and found nothing new."""
        self._cell[].mutex.lock()
        var out = Reloads(self._cell[].applied, self._cell[].rejected, self._cell[].unchanged)
        self._cell[].mutex.unlock()
        return out^

    def take_pending(mut self) -> Optional[PemPair]:
        """The pair the last look applied, if the listener has not taken it yet; the listener swaps it into its `ServerTls`."""
        self._cell[].mutex.lock()
        var out = Optional[PemPair]()
        if self._cell[].pending:
            out = self._cell[].pending.take()
        self._cell[].mutex.unlock()
        return out^
