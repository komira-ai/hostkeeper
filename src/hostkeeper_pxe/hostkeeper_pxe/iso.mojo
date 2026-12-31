# =============================================================================
# iso.mojo -- an ISO 9660 image (ECMA-119) read for the extent of one file, found by its Rock Ridge path (`casper/vmlinuz`,
# `pool/main/s/shim-signed/<deb>`). The port of crates/hostkeeper-pxe/src/iso.rs. Ubuntu's live-server ISOs carry Rock Ridge
# names (an `SP` entry in the root's first record, an `NM` entry in each record), and a path of the pins is matched against
# those names, byte for byte; an image without them is refused.
#
# The image is read only after its SHA-256 matched its pin, so its bytes are the release's. The reader still checks every
# length and offset it uses against the image, so a wrong pin is a refusal, never a read past the image:
#
#   * the volume descriptors from sector 16 up to the terminator; the first primary one is used, and its logical block size
#     must be 2048;
#   * each directory record lies within its directory, and a directory is at most `MAX_DIRECTORY_BYTES`;
#   * each extent lies within the image; a file recorded in more than one extent (only a file of 4 GiB or more needs that) is
#     refused;
#   * the system use entries of a record, and the continuation areas (`CE`) they point to, at most `MAX_CONTINUATIONS` of
#     them, each within the image.
#
# Deviations from the Rust: the image is a file descriptor read by offset (`_sys.pread_fd`), so `ExtentReader` is a `Source`
# that reads its extent by offset and shares no file position (the Rust `reader` seeks the file); it holds the descriptor
# number of its `Iso`, and is read only while the `Iso` is alive. A Rust `File` is an `OwnedFd`.
# =============================================================================

from libc.owned_fd import OwnedFd

from hostkeeper_steps._sys import IoError, fstat_fd

from hostkeeper_pxe._sys import pread_fd
from hostkeeper_pxe._text import split
from hostkeeper_pxe.copy import Source

comptime SECTOR: UInt64 = 2048
"""The size of a sector, and the one logical block size read."""
comptime FIRST_DESCRIPTOR: UInt64 = 16
"""The first sector of the volume descriptors."""
comptime MAX_DIRECTORY_BYTES: UInt64 = 16 << 20
"""The most bytes of one directory read."""
comptime MAX_CONTINUATIONS: Int = 16
"""The most continuation areas of one record's system use entries."""
comptime RECORD_HEAD: Int = 33
"""The bytes of a directory record before its name."""
comptime DIRECTORY: UInt8 = 0x02
"""The directory flag of a record."""
comptime MULTI_EXTENT: UInt8 = 0x80
"""The multi-extent flag of a record: the file goes on in the next record."""
comptime _MAX: UInt64 = 0xFFFFFFFFFFFFFFFF


struct IsoError(Copyable, Movable, Writable):
    """Why a file cannot be taken out of the image."""

    comptime MALFORMED: Int = 0
    """The image is not of the form above; the text says where."""
    comptime NOT_FOUND: Int = 1
    """No record of a directory on the path has the name."""
    comptime NOT_A_FILE: Int = 2
    """The path names a directory."""
    comptime IO: Int = 3
    """Reading the image failed."""
    var kind: Int
    var text: String
    var io: IoError

    def __init__(out self, kind: Int, text: String, var io: IoError):
        self.kind = kind
        self.text = text.copy()
        self.io = io^

    @staticmethod
    def malformed(why: String) -> Self:
        return Self(Self.MALFORMED, why, IoError.other(""))

    @staticmethod
    def not_found() -> Self:
        return Self(Self.NOT_FOUND, String(), IoError.other(""))

    @staticmethod
    def not_a_file() -> Self:
        return Self(Self.NOT_A_FILE, String(), IoError.other(""))

    @staticmethod
    def from_io(var io: IoError) -> Self:
        return Self(Self.IO, String(), io^)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.MALFORMED:
            writer.write(self.text)
        elif self.kind == Self.NOT_FOUND:
            writer.write("not found")
        elif self.kind == Self.NOT_A_FILE:
            writer.write("a directory, not a file")
        else:
            writer.write(self.io)


struct Extent(Copyable, Equatable, Movable, Writable):
    """Where a file's bytes are in the image."""

    var offset: UInt64
    var bytes: UInt64

    def __init__(out self, offset: UInt64, bytes: UInt64):
        self.offset = offset
        self.bytes = bytes

    def __eq__(self, other: Self) -> Bool:
        return self.offset == other.offset and self.bytes == other.bytes

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Extent { offset: ", self.offset, ", bytes: ", self.bytes, " }")


struct Record(Copyable, Movable):
    """One directory record, as far as this reader needs it."""

    var extent: Extent
    var flags: UInt8
    var iso_name: List[UInt8]
    """The ISO 9660 name: `[0]` for a directory itself, `[1]` for its parent."""
    var system_use: List[UInt8]
    """The system use area."""

    def __init__(out self, var extent: Extent, flags: UInt8, var iso_name: List[UInt8], var system_use: List[UInt8]):
        self.extent = extent^
        self.flags = flags
        self.iso_name = iso_name^
        self.system_use = system_use^


def _sat_add(a: UInt64, b: UInt64) -> UInt64:
    var sum = a + b
    if sum < a:
        return _MAX
    return sum


def _sat_mul(a: UInt64, b: UInt64) -> UInt64:
    if a != 0 and b > _MAX // a:
        return _MAX
    return a * b


def u32_at(bytes: Span[UInt8, _], at: Int) raises IsoError -> UInt32:
    """A little-endian `u32` at `at` of `bytes`, which must hold it."""
    if at < 0 or at + 4 > len(bytes):
        raise IsoError.malformed("a field runs past its record")
    return (
        UInt32(bytes[at])
        | (UInt32(bytes[at + 1]) << 8)
        | (UInt32(bytes[at + 2]) << 16)
        | (UInt32(bytes[at + 3]) << 24)
    )


def read_at(fd: Int32, len: UInt64, offset: UInt64, bytes: UInt64) raises IsoError -> List[UInt8]:
    """`bytes` bytes at `offset` of the file `fd`, whose length is `len`."""
    var end = offset + bytes
    if end < offset or end > len or bytes > 0x7FFFFFFFFFFFFFFF:
        raise IsoError.malformed("a read runs past the end of the image")
    try:
        return pread_fd(fd, offset, Int(bytes))
    except e:
        raise IsoError.from_io(e.copy())


def record(bytes: Span[UInt8, _]) raises IsoError -> Record:
    """The record `bytes`, its length byte included."""
    var name_len = 0
    if len(bytes) > 32:
        name_len = Int(bytes[32])
    var name_end = RECORD_HEAD + name_len
    if name_end > len(bytes) or Int(bytes[0]) != len(bytes):
        raise IsoError.malformed("a directory record is shorter than its name")
    var iso_name = List[UInt8]()
    iso_name.extend(bytes[RECORD_HEAD:name_end])
    # A padding byte follows a name of even length.
    var system_use = List[UInt8]()
    var from_at = name_end + (1 - name_len % 2)
    if from_at <= len(bytes):
        system_use.extend(bytes[from_at:])
    var block = UInt64(u32_at(bytes, 2))
    var extended = UInt64(bytes[1])
    var size = UInt64(u32_at(bytes, 10))
    return Record(Extent(_sat_mul(_sat_add(block, extended), SECTOR), size), bytes[25], iso_name^, system_use^)


def continuation(entry: Span[UInt8, _]) raises IsoError -> Extent:
    """The continuation area a `CE` entry points to: its block, its offset in that block and its length, each the
    little-endian half of a both-endian field."""
    var block = UInt64(u32_at(entry, 4))
    var offset = UInt64(u32_at(entry, 12))
    var bytes = UInt64(u32_at(entry, 20))
    return Extent(_sat_add(_sat_mul(block, SECTOR), offset), bytes)


struct ExtentReader(Source, Movable):
    """The bytes of one extent of an `Iso`, read by offset."""

    var fd: Int32
    var offset: UInt64
    var left: UInt64

    def __init__(out self, fd: Int32, extent: Extent):
        self.fd = fd
        self.offset = extent.offset
        self.left = extent.bytes

    def read(mut self, max: Int) raises IoError -> List[UInt8]:
        var want = UInt64(max)
        if want > self.left:
            want = self.left
        if want == 0:
            return List[UInt8]()
        var out = pread_fd(self.fd, self.offset, Int(want))
        self.offset += want
        self.left -= want
        return out^


struct Iso(Movable):
    """An opened image."""

    var file: OwnedFd
    var len: UInt64
    var root: Record
    var skip: Int
    """The bytes skipped at the start of every system use area (`SP`'s `LEN_SKP`)."""

    def __init__(out self, var file: OwnedFd, len: UInt64, var root: Record, skip: Int):
        self.file = file^
        self.len = len
        self.root = root^
        self.skip = skip

    @staticmethod
    def open(var file: OwnedFd) raises IsoError -> Iso:
        """Opens `file` as an image: the primary volume descriptor, the root directory, and the Rock Ridge `SP` entry of the
        root's first record."""
        var image_len: UInt64
        try:
            image_len = UInt64(fstat_fd(file).size)
        except e:
            raise IsoError.from_io(e.copy())
        var sector = FIRST_DESCRIPTOR
        var descriptor = List[UInt8]()
        while True:
            var block = read_at(file.raw(), image_len, _sat_mul(sector, SECTOR), SECTOR)
            if (
                block[1] != UInt8(ord("C"))
                or block[2] != UInt8(ord("D"))
                or block[3] != UInt8(ord("0"))
                or block[4] != UInt8(ord("0"))
                or block[5] != UInt8(ord("1"))
            ):
                raise IsoError.malformed("sector " + String(sector) + " is not a volume descriptor")
            if block[0] == 1:
                descriptor = block^
                break
            if block[0] == 255:
                raise IsoError.malformed("no primary volume descriptor")
            sector = _sat_add(sector, 1)
        if descriptor[128] != 0 or descriptor[129] != 8:
            raise IsoError.malformed("the logical block size is not 2048")
        var root = record(Span(descriptor)[156:190])
        var iso = Iso(file^, image_len, root^, 0)
        var first = iso.records(iso.root.copy())
        if len(first) == 0:
            raise IsoError.malformed("the image has no Rock Ridge names")
        ref su = first[0].system_use
        if (
            len(su) >= 7
            and su[0] == UInt8(ord("S"))
            and su[1] == UInt8(ord("P"))
            and su[2] == 7
            and su[3] == 1
            and su[4] == 0xBE
            and su[5] == 0xEF
        ):
            iso.skip = Int(su[6])
        else:
            raise IsoError.malformed("the image has no Rock Ridge names")
        return iso^

    def find(self, path: String) raises IsoError -> Extent:
        """The extent of the file at `path`, its parts separated by `/`."""
        var at = self.root.copy()
        for part in split(path, ord("/")):
            if at.flags & DIRECTORY == 0:
                raise IsoError.not_found()
            var wanted = List[UInt8]()
            wanted.extend(part.as_bytes())
            var found = Optional[Record]()
            for record in self.records(at):
                var named = not (
                    (len(record.iso_name) == 1 and record.iso_name[0] == 0)
                    or (len(record.iso_name) == 1 and record.iso_name[0] == 1)
                )
                if named and self.name(record) == wanted:
                    found = Optional[Record](record.copy())
                    break
            if not found:
                raise IsoError.not_found()
            at = found.take()
        if at.flags & DIRECTORY != 0:
            raise IsoError.not_a_file()
        if at.flags & MULTI_EXTENT != 0:
            raise IsoError.malformed("the file is recorded in more than one extent")
        return self.within(at.extent)

    def reader(self, extent: Extent) -> ExtentReader:
        """A reader of the bytes of `extent`, which is read while this image is open."""
        return ExtentReader(self.file.raw(), extent)

    def within(self, extent: Extent) raises IsoError -> Extent:
        """`extent`, unless it runs past the image."""
        var end = extent.offset + extent.bytes
        if end < extent.offset or end > self.len:
            raise IsoError.malformed("an extent runs past the end of the image")
        return extent.copy()

    def records(self, dir: Record) raises IsoError -> List[Record]:
        """The records of the directory `dir`, in order: a record never crosses a sector, and a zero length byte ends the
        records of its sector."""
        if dir.extent.bytes > MAX_DIRECTORY_BYTES:
            raise IsoError.malformed("a directory is larger than 16 MiB")
        var extent = self.within(dir.extent)
        var bytes = read_at(self.file.raw(), self.len, extent.offset, extent.bytes)
        var records = List[Record]()
        var at = 0
        var sector = Int(SECTOR)
        while at < len(bytes):
            var length = Int(bytes[at])
            if length == 0:
                at = (at // sector + 1) * sector
                continue
            var end = at + length
            if end > len(bytes):
                raise IsoError.malformed("a directory record runs past its directory")
            records.append(record(Span(bytes)[at:end]))
            at = end
        return records^

    def name(self, record: Record) raises IsoError -> List[UInt8]:
        """The Rock Ridge name of `record`: the content of its `NM` entries, in order, following its continuation areas."""
        var name = List[UInt8]()
        var area = List[UInt8]()
        if self.skip <= len(record.system_use):
            area.extend(Span(record.system_use)[self.skip :])
        var continuations = 0
        while True:
            var got = Optional[Extent]()
            var at = 0
            while at + 4 <= len(area):
                var length = Int(area[at + 2])
                if length < 4 or at + length > len(area):
                    raise IsoError.malformed("a system use entry runs past its area")
                var entry = Span(area)[at : at + length]
                var kind0 = entry[0]
                var kind1 = entry[1]
                if kind0 == UInt8(ord("N")) and kind1 == UInt8(ord("M")):
                    if len(entry) >= 5:
                        name.extend(entry[5:])
                elif kind0 == UInt8(ord("C")) and kind1 == UInt8(ord("E")):
                    got = Optional[Extent](continuation(entry))
                elif kind0 == UInt8(ord("S")) and kind1 == UInt8(ord("T")):
                    break
                at += length
            if not got:
                return name^
            continuations += 1
            if continuations > MAX_CONTINUATIONS:
                raise IsoError.malformed("more than 16 continuation areas")
            var extent = self.within(got.value())
            area = read_at(self.file.raw(), self.len, extent.offset, extent.bytes)
