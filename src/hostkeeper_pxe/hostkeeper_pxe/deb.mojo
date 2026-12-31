# =============================================================================
# deb.mojo -- a deb read for one file of its `data.tar`: the shim of `shim-signed` and the network GRUB of
# `grub-efi-<arch>-signed`, from the package pool of the ISO. The port of crates/hostkeeper-pxe/src/deb.rs.
#
# A deb is an `ar` archive (`!<arch>\n`, then members of a 60-byte header and a body padded to an even length). The first
# member whose name starts with `data.tar` is read; its compression is told by its name, as `dpkg-deb` tells it:
# `data.tar.zst` (zstd), `data.tar.xz` (xz), `data.tar.gz` (gzip) or `data.tar` (none). Ubuntu 26.04's `shim-signed` carries
# `data.tar.xz` and its `grub2-signed` debs `data.tar.zst`, so the reader takes any of them, and refuses another by its name.
# A decoded `data.tar` is held in memory, at most `MAX_XZ_TAR_BYTES`.
#
# The file is the tar entry whose path, with a leading `./` removed, is the pin's `deb_path`. It must be a regular file; it is
# copied out through `copy`, so it is measured as it is written and stopped at its cap.
#
# The deb comes out of an ISO whose SHA-256 matched its pin, so its bytes are the release's; the reader still refuses what is
# not of this form rather than guess.
#
# Deviations from the Rust: the codecs are komira's (`zlib` for gzip, `compression.zstd_frame`, `compression.xz_buffer`),
# which decode a buffer and not a stream, so the member's body is read whole (at most `MAX_MEMBER_BYTES`; a larger one is
# `Malformed`, with the text `the member <name> is larger than 256 MiB`) and a gzip or zstd `data.tar` is decoded whole, at
# most `MAX_XZ_TAR_BYTES` as the xz one is (Rust streams them). A zstd body that is not zstd, a frame that is cut short or
# corrupt, are all `Malformed` (Rust's `ruzstd` fails at the first bytes with `Malformed`, and later with a read error);
# a gzip failure is a read error, as in Rust. A tar the reader cannot read is `Copy(Read)` with the tar package's text.
# =============================================================================

from compression.xz_buffer import xz_decompress_into
from compression.zstd_frame import (
    ZSTD_ERROR_DST_SIZE_TOO_SMALL,
    zstd_decompress_once,
    zstd_frame_content_size,
)
from tar import TarEntry, TarReader
from zlib import ZLIB_WINDOW_BITS_GZIP, ZlibInflater

from hostkeeper_config import debug_str
from hostkeeper_steps._sys import IoError
from hostkeeper_steps._text import trim_end, utf8_lossy

from hostkeeper_pxe.copy import ByteSink, BytesSource, CopyError, Measured, Source, copy

comptime AR_HEADER: Int = 60
"""The size of an `ar` member header."""
comptime MAX_XZ_TAR_BYTES: UInt64 = 256 << 20
"""The most bytes a `data.tar` may decode to."""
comptime MAX_MEMBER_BYTES: UInt64 = 256 << 20
"""The most bytes of a `data.tar` member's body this reader holds."""
comptime _XZ_MEMLIMIT: UInt64 = 1 << 30
comptime _PIECE: Int = 65536


struct DebError(Copyable, Movable, Writable):
    """Why the file cannot be taken out of the deb."""

    comptime MALFORMED: Int = 0
    """The deb is not of the form above; the text says where."""
    comptime NOT_FOUND: Int = 1
    """No entry of `data.tar` has the path."""
    comptime NOT_A_FILE: Int = 2
    """The entry is not a regular file (a link, a directory)."""
    comptime COPY: Int = 3
    """Copying the file out: too large, a read that failed, a write that failed."""
    var kind: Int
    var text: String
    var inner: CopyError

    def __init__(out self, kind: Int, text: String, var inner: CopyError):
        self.kind = kind
        self.text = text.copy()
        self.inner = inner^

    @staticmethod
    def malformed(why: String) -> Self:
        return Self(Self.MALFORMED, why, CopyError.too_large(0))

    @staticmethod
    def not_found() -> Self:
        return Self(Self.NOT_FOUND, String(), CopyError.too_large(0))

    @staticmethod
    def not_a_file() -> Self:
        return Self(Self.NOT_A_FILE, String(), CopyError.too_large(0))

    @staticmethod
    def from_copy(var inner: CopyError) -> Self:
        return Self(Self.COPY, String(), inner^)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.MALFORMED:
            writer.write(self.text)
        elif self.kind == Self.NOT_FOUND:
            writer.write("not found")
        elif self.kind == Self.NOT_A_FILE:
            writer.write("not a regular file")
        else:
            writer.write(self.inner)


struct Bounded(ByteSink, Movable):
    """A writer into memory that refuses to hold more than `cap` bytes."""

    var bytes: List[UInt8]
    var cap: UInt64

    def __init__(out self, cap: UInt64):
        self.bytes = List[UInt8]()
        self.cap = cap

    def write_all(mut self, data: List[UInt8]) raises IoError:
        var total = UInt64(len(self.bytes) + len(data))
        if total > self.cap:
            raise IoError.other("decodes to more than " + String(self.cap) + " bytes")
        self.bytes.extend(Span(data))

    def flush(mut self) raises IoError:
        pass


def _read_exact[S: Source](mut deb: S, count: Int) -> Optional[List[UInt8]]:
    """Exactly `count` bytes of `deb`; none when it ends first or fails."""
    var out = List[UInt8]()
    try:
        while len(out) < count:
            var piece = deb.read(count - len(out))
            if len(piece) == 0:
                return None
            out.extend(Span(piece))
    except:
        return None
    return Optional[List[UInt8]](out^)


def _parse_u64(text: String) -> Optional[UInt64]:
    """Rust's `str::parse::<u64>`: an optional `+`, then decimal digits, and no overflow."""
    var bytes = text.as_bytes()
    var at = 0
    if len(bytes) > 0 and bytes[0] == UInt8(ord("+")):
        at = 1
    if at >= len(bytes):
        return None
    var value = UInt64(0)
    while at < len(bytes):
        var b = Int(bytes[at])
        if b < 48 or b > 57:
            return None
        var digit = UInt64(b - 48)
        if value > (0xFFFFFFFFFFFFFFFF - digit) // 10:
            return None
        value = value * 10 + digit
        at += 1
    return Optional[UInt64](value)


def member(header: List[UInt8]) raises DebError -> Tuple[String, UInt64]:
    """The name and the body size of the member header `header` (60 bytes)."""
    var full = trim_end(utf8_lossy(Span(header)[0:16]))
    var cut = full.byte_length()
    var bytes = full.as_bytes()
    while cut > 0 and bytes[cut - 1] == UInt8(ord("/")):
        cut -= 1
    var name = String(full[byte=:cut])
    var size = _parse_u64(trim_end(utf8_lossy(Span(header)[48:58])))
    if not size or header[58] != UInt8(ord("`")) or header[59] != UInt8(10):
        raise DebError.malformed("the header of the member " + debug_str(name) + " is not an ar header")
    return (name^, size.value())


def _read_error(text: String) -> DebError:
    return DebError.from_copy(CopyError.from_read(IoError.other(text)))


def _too_big() -> String:
    return "decodes to more than " + String(MAX_XZ_TAR_BYTES) + " bytes"


def _decode_gzip(body: List[UInt8]) raises DebError -> List[UInt8]:
    """The tar a gzip body holds (its first member)."""
    var inflater: ZlibInflater
    try:
        inflater = ZlibInflater(ZLIB_WINDOW_BITS_GZIP)
    except e:
        raise _read_error(String(e))
    var out = List[UInt8]()
    var chunk = List[UInt8](length=_PIECE, fill=UInt8(0))
    var at = 0
    while True:
        var consumed: Int
        var written: Int
        var ended: Bool
        try:
            var step = inflater.inflate(Span(chunk), Span(body)[at:])
            consumed = step.consumed
            written = step.written
            ended = step.ended
            if written == 0 and consumed == 0 and not ended:
                inflater.finish()
        except e:
            raise _read_error(String(e))
        at += consumed
        if UInt64(len(out) + written) > MAX_XZ_TAR_BYTES:
            raise _read_error(_too_big())
        out.extend(Span(chunk)[0:written])
        if ended or (consumed == 0 and written == 0):
            break
    return out^


def _decode_zstd(body: List[UInt8]) raises DebError -> List[UInt8]:
    """The tar a zstd body holds, in one or more frames."""
    var cap = Int(MAX_XZ_TAR_BYTES)
    var size = _PIECE
    try:
        var declared = zstd_frame_content_size(Span(body))
        if declared < UInt64(cap):
            size = Int(declared) + 1
    except:
        pass
    while True:
        var dst = List[UInt8](length=size, fill=UInt8(0))
        var code: Int
        var written: Int
        try:
            var outcome = zstd_decompress_once(Span(dst), Span(body))
            code = outcome.error_code
            written = outcome.written
        except e:
            raise DebError.malformed("data.tar.zst: " + String(e))
        if code == 0:
            dst.resize(written, UInt8(0))
            return dst^
        if code != ZSTD_ERROR_DST_SIZE_TOO_SMALL:
            raise DebError.malformed("data.tar.zst: zstd error code " + String(code))
        if size >= cap:
            raise DebError.malformed("data.tar.zst: " + _too_big())
        size = min(size * 2, cap)


def _decode_xz(body: List[UInt8]) raises DebError -> List[UInt8]:
    """The tar an xz body holds, decoded in memory, at most `MAX_XZ_TAR_BYTES`."""
    var cap = Int(MAX_XZ_TAR_BYTES)
    var size = max(_PIECE, len(body) * 8)
    if size > cap:
        size = cap
    while True:
        var dst = List[UInt8](length=size, fill=UInt8(0))
        var got: Optional[Int]
        try:
            got = xz_decompress_into(Span(dst), Span(body), _XZ_MEMLIMIT)
        except e:
            raise DebError.malformed("data.tar.xz: " + String(e))
        if got:
            dst.resize(got.value(), UInt8(0))
            return dst^
        if size >= cap:
            raise DebError.malformed("data.tar.xz: " + _too_big())
        size = min(size * 2, cap)


def decompress(name: String, body: List[UInt8]) raises DebError -> List[UInt8]:
    """The decompressed `data.tar` named `name`, whose body is `body`."""
    if name == "data.tar":
        return body.copy()
    if name == "data.tar.gz":
        return _decode_gzip(body)
    if name == "data.tar.zst":
        return _decode_zstd(body)
    if name == "data.tar.xz":
        return _decode_xz(body)
    raise DebError.malformed(name + " is not a data.tar this reader decodes (zst, xz, gz or none)")


def _is_file(typeflag: Int) -> Bool:
    """Whether a tar entry of this type is a regular file: `0`, or an old regular file's NUL (the `tar` crate's `is_file`)."""
    return typeflag == 0 or typeflag == 48


def find[W: ByteSink](var tar: List[UInt8], path: String, mut to: W, cap: UInt64) raises DebError -> Measured:
    """Copies the tar entry at `path` of `tar` into `to`."""
    var reader = TarReader(tar^)
    var wanted = List[UInt8]()
    wanted.extend(path.as_bytes())
    while True:
        var got: Optional[TarEntry]
        try:
            got = reader.next()
        except e:
            raise _read_error(String(e))
        if not got:
            break
        var entry = got.take()
        var name = entry.path.copy()
        if len(name) >= 2 and name[0] == UInt8(ord(".")) and name[1] == UInt8(ord("/")):
            var stripped = List[UInt8](Span(name)[2:])
            name = stripped^
        if name != wanted:
            continue
        if not _is_file(entry.kind.typeflag):
            raise DebError.not_a_file()
        var data = List[UInt8]()
        data.extend(reader.data(entry))
        var source = BytesSource(data^)
        try:
            return copy(source, to, cap)
        except c:
            raise DebError.from_copy(c.copy())
    raise DebError.not_found()


def extract[S: Source, W: ByteSink](mut deb: S, path: String, mut to: W, cap: UInt64) raises DebError -> Measured:
    """Takes the file `path` out of the deb `deb` into `to`, at most `cap` bytes."""
    var ar_magic = List[UInt8]()
    ar_magic.extend("!<arch>\n".as_bytes())
    var magic = _read_exact(deb, 8)
    if not magic or magic.value() != ar_magic:
        raise DebError.malformed("not an ar archive")
    while True:
        var header = _read_exact(deb, AR_HEADER)
        if not header:
            raise DebError.malformed("no data.tar member")
        var parsed = member(header.value())
        var name = parsed[0].copy()
        var size = parsed[1]
        if name.startswith("data.tar"):
            if name != "data.tar" and name != "data.tar.gz" and name != "data.tar.zst" and name != "data.tar.xz":
                raise DebError.malformed(name + " is not a data.tar this reader decodes (zst, xz, gz or none)")
            if size > MAX_MEMBER_BYTES:
                raise DebError.malformed("the member " + name + " is larger than 256 MiB")
            var body = List[UInt8]()
            while UInt64(len(body)) < size:
                var piece: List[UInt8]
                try:
                    piece = deb.read(min(_PIECE, Int(size) - len(body)))
                except e:
                    raise DebError.from_copy(CopyError.from_read(e.copy()))
                if len(piece) == 0:
                    break
                body.extend(Span(piece))
            return find(decompress(name, body), path, to, cap)
        # The body, and the byte that pads a body of odd length.
        var padded = size + size % 2
        if padded < size:
            padded = 0xFFFFFFFFFFFFFFFF
        var skipped = UInt64(0)
        while skipped < padded:
            var skip: List[UInt8]
            try:
                skip = deb.read(Int(min(UInt64(_PIECE), padded - skipped)))
            except e:
                raise DebError.from_copy(CopyError.from_read(e.copy()))
            if len(skip) == 0:
                break
            skipped += UInt64(len(skip))
        if skipped != padded:
            raise DebError.malformed("the member " + name + " is cut short")
