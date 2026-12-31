# =============================================================================
# copy.mojo -- one stream copied into a writer, its bytes counted and hashed in the same pass, and stopped as soon as it
# passes its cap. The port of crates/hostkeeper-pxe/src/copy.rs. Every file `fetch` writes goes through `copy`: a
# download, a file taken out of the ISO, and a file taken out of a deb.
#
# Rust's `Read` and `Write` are the traits `Source` and `ByteSink` here (a port is a trait with a type parameter, never a
# dynamic object): `Source.read(max)` gives at most `max` bytes and an empty list at the end; `ByteSink.write_all` takes a
# whole chunk. `BytesSource` and `BytesSink` are the `&[u8]` and `Vec<u8>` of the Rust tests.
# =============================================================================

from crypto import Sha256, hex_lower_array_32, sha256

from hostkeeper_steps._sys import IoError

comptime COPY_CHUNK: Int = 8192
"""How many bytes `copy` reads at a time (`io::copy`'s buffer)."""


def sha256_hex(data: Span[UInt8, _]) -> String:
    """The SHA-256 of `data` as 64 lowercase hex digits."""
    return hex_lower_array_32(sha256(data))


trait Source(Deinitable, Movable):
    """What `copy` reads: the Rust `Read`."""

    def read(mut self, max: Int) raises IoError -> List[UInt8]:
        """At most `max` bytes (at least one unless the stream is at its end); an empty list at the end."""
        ...


trait ByteSink(Deinitable, Movable):
    """What `copy` writes into: the Rust `Write`."""

    def write_all(mut self, data: List[UInt8]) raises IoError:
        """Writes all of `data`, or fails."""
        ...

    def flush(mut self) raises IoError:
        """Flushes what was written."""
        ...


struct BytesSource(Source, Copyable, Movable):
    """A `Source` over bytes held in memory: the Rust `&[u8]` as a `Read`."""

    var data: List[UInt8]
    var at: Int

    def __init__(out self, var data: List[UInt8]):
        self.data = data^
        self.at = 0

    def read(mut self, max: Int) raises IoError -> List[UInt8]:
        var end = min(len(self.data), self.at + max)
        var out = List[UInt8]()
        out.extend(Span(self.data)[self.at : end])
        self.at = end
        return out^


struct BytesSink(ByteSink, Copyable, Movable):
    """A `ByteSink` that keeps what it is given: the Rust `Vec<u8>` as a `Write`."""

    var data: List[UInt8]

    def __init__(out self):
        self.data = List[UInt8]()

    def write_all(mut self, data: List[UInt8]) raises IoError:
        self.data.extend(Span(data))

    def flush(mut self) raises IoError:
        pass


struct Measured(Copyable, Equatable, Movable, Writable):
    """What was written: the number of bytes and their SHA-256, as 64 lowercase hex digits."""

    var bytes: UInt64
    var sha256: String

    def __init__(out self, bytes: UInt64, sha256: String):
        self.bytes = bytes
        self.sha256 = sha256.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.bytes == other.bytes and self.sha256 == other.sha256

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Measured(", self.bytes, ", ", self.sha256, ")")


struct CopyError(Copyable, Movable, Writable):
    """Why a copy did not end."""

    comptime TOO_LARGE: Int = 0
    """The stream held more than the cap. Nothing past the cap's next byte was read."""
    comptime READ: Int = 1
    """Reading the stream failed."""
    comptime WRITE: Int = 2
    """Writing failed (a full disk, for one)."""
    var kind: Int
    var cap: UInt64
    """The cap, for `TOO_LARGE`."""
    var io: IoError
    """The error, for `READ` and `WRITE`."""

    def __init__(out self, kind: Int, cap: UInt64, var io: IoError):
        self.kind = kind
        self.cap = cap
        self.io = io^

    @staticmethod
    def too_large(cap: UInt64) -> Self:
        return Self(Self.TOO_LARGE, cap, IoError.other(""))

    @staticmethod
    def from_read(var io: IoError) -> Self:
        return Self(Self.READ, 0, io^)

    @staticmethod
    def from_write(var io: IoError) -> Self:
        return Self(Self.WRITE, 0, io^)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.TOO_LARGE:
            writer.write("more than ", self.cap, " bytes")
        else:
            writer.write(self.io)


def copy[S: Source, W: ByteSink](mut src: S, mut to: W, cap: UInt64) raises CopyError -> Measured:
    """Copies `src` into `to`, at most `cap` bytes: `CopyError.TOO_LARGE` once one byte more has been read, and the write of
    that byte has already happened (the caller removes what it wrote). Each chunk goes to `to` whole, and is hashed and
    counted only then; a write that fails is a `WRITE` error, a read that fails a `READ` one, and a flush that fails a
    `WRITE` one."""
    var hasher = Sha256()
    var bytes = UInt64(0)
    var limit = cap + 1
    if limit < cap:
        limit = 0xFFFFFFFFFFFFFFFF
    var taken = UInt64(0)
    while taken < limit:
        var room = limit - taken
        var ask = COPY_CHUNK
        if room < UInt64(COPY_CHUNK):
            ask = Int(room)
        var chunk: List[UInt8]
        try:
            chunk = src.read(ask)
        except e:
            raise CopyError.from_read(e.copy())
        if len(chunk) == 0:
            break
        taken += UInt64(len(chunk))
        try:
            to.write_all(chunk)
        except e:
            raise CopyError.from_write(e.copy())
        hasher.update(Span(chunk))
        bytes += UInt64(len(chunk))
    try:
        to.flush()
    except e:
        raise CopyError.from_write(e.copy())
    if bytes > cap:
        raise CopyError.too_large(cap)
    var digest = Array[UInt8, 32](fill=0)
    hasher.finalize_into(digest)
    return Measured(bytes, hex_lower_array_32(digest))
