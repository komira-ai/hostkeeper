# =============================================================================
# volume.mojo -- the seed volume `pxe seed-image` writes: an ISO 9660 image (ECMA-119) whose volume identifier is
# `VOLUME_LABEL`, `CIDATA`, the label a NoCloud datasource looks for, holding at its root exactly `user-data`, `meta-data` and
# the platform's deb as `VOLUME_DEB`. Each file is found by its Rock Ridge name (an `SP` entry in the root's first record, an
# `NM` entry in each file's), as Linux mounts the volume; its ISO 9660 name is an 8.3 name of the same file, for a reader
# without Rock Ridge.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/volume.rs. The image, in 2048-byte sectors:
#
#   - 0 to 15: the system area, zeros;
#   - 16: the primary volume descriptor; 17: the set terminator;
#   - 18 and 19: the path table, little-endian then big-endian, which holds the root alone;
#   - 20: the root directory: `.` (with Rock Ridge's `SP`, `PX` and `ER` entries), `..` (with `PX`), then the three files in
#     the order of their ISO 9660 names, each with `PX` (a regular file, mode 0444, owned by root) and `NM`; each record of an
#     even length;
#   - then the deb, `meta-data` and `user-data`, each from a sector of its own and padded with zeros to a whole sector. The
#     image ends with the last file's last sector.
#
# No date and no identifier but the volume's is written, so the same files make the same image byte for byte. The deb is read
# from the descriptor the seal check opened, by offset, a chunk at a time, and its SHA-256 is taken from the bytes as they are
# written; the caller compares it with the seal's.
#
# Where this differs from the Rust: the writer is a `ByteSink` type parameter, where Rust takes `&mut dyn Write`; an error is
# komira's `IoError` of the steps package (`ErrorKind::InvalidInput` is its `INVALID_INPUT`).
# =============================================================================

from crypto import Sha256, hex_lower_array_32
from std.memory import ArcPointer

from hostkeeper_pxe.copy import ByteSink
from hostkeeper_pxe.serve_sealed import CHUNK, OpenFile
from hostkeeper_pxe_seed.layout import VOLUME_DEB, VOLUME_LABEL
from hostkeeper_steps._sys import IoError

comptime SECTOR: Int = 2048
"""The size of a sector, and the logical block size of the image."""
comptime DESCRIPTOR_SECTOR: Int = 16
"""The sector of the primary volume descriptor; the terminator is the next."""
comptime L_PATH_SECTOR: UInt32 = 18
"""The sector of the little-endian path table."""
comptime M_PATH_SECTOR: UInt32 = 19
"""The sector of the big-endian path table."""
comptime ROOT_SECTOR: UInt32 = 20
"""The sector of the root directory, which fits in one."""
comptime FIRST_FILE_SECTOR: UInt32 = 21
"""The first sector of the files."""
comptime PATH_TABLE_BYTES: UInt32 = 10
"""The bytes of a path table that holds the root alone."""
comptime DIRECTORY: UInt8 = 0x02
"""The directory flag of a record."""
comptime DIRECTORY_MODE: UInt32 = 0o040_555
"""The POSIX mode of `PX` for a directory: 0555."""
comptime FILE_MODE: UInt32 = 0o100_444
"""The POSIX mode of `PX` for a regular file: 0444."""
comptime RRIP_ID = "RRIP_1991A"
"""The `ER` entry's identifier of Rock Ridge (IEEE P1282, RRIP 1.10)."""
comptime RRIP_DESCRIPTION = "THE ROCK RIDGE INTERCHANGE PROTOCOL PROVIDES SUPPORT FOR POSIX FILE SYSTEM SEMANTICS"
"""The `ER` entry's description."""
comptime USER_DATA = "user-data"
"""The file name of the user data at the root of the volume."""
comptime META_DATA = "meta-data"
"""The file name of the meta data at the root of the volume."""
comptime _LITTLE: Int = 0
comptime _BIG: Int = 1


struct Volume(Copyable, Movable):
    """What a seed volume holds."""

    var user_data: String
    """`user-data`."""
    var meta_data: String
    """`meta-data`."""
    var deb: ArcPointer[OpenFile]
    """The platform's deb, open, as the seal check measured it."""

    def __init__(out self, user_data: String, meta_data: String, deb: ArcPointer[OpenFile]):
        self.user_data = user_data.copy()
        self.meta_data = meta_data.copy()
        self.deb = deb.copy()


struct Entry(Copyable, Movable):
    """One file of the root directory: its ISO 9660 name, its Rock Ridge name, its first sector and its size."""

    var iso_name: String
    var name: String
    var sector: UInt32
    var bytes: UInt32

    def __init__(out self, iso_name: String, name: String, sector: UInt32, bytes: UInt32):
        self.iso_name = iso_name.copy()
        self.name = name.copy()
        self.sector = sector
        self.bytes = bytes


def sectors(bytes: UInt32) -> UInt32:
    """The sectors `bytes` take."""
    return (bytes + UInt32(SECTOR - 1)) // UInt32(SECTOR)


def size_of(name: String, bytes: UInt64) raises IoError -> UInt32:
    """`bytes` as the 32-bit size of a record, refused from 4 GiB on (a file of that size would need more than one extent).
    Raises the error of kind `INVALID_INPUT` that says so."""
    if bytes > UInt64(0xFFFFFFFF):
        raise IoError.own(
            IoError.INVALID_INPUT, String(name, " is ", bytes, " bytes: a seed volume holds files under 4 GiB")
        )
    return UInt32(bytes)


def _bytes_of(text: String) -> List[UInt8]:
    return List[UInt8](text.as_bytes())


def write[W: ByteSink](volume: Volume, mut out: W) raises IoError -> String:
    """Writes the seed volume of `volume` to `out`, from its first byte to its last, and returns the SHA-256 of the deb's
    bytes as written, as 64 lowercase hex digits. Raises a file of 4 GiB or more, the deb's read error (a deb cut short
    since its check included), or the write's error."""
    var deb_bytes = size_of(VOLUME_DEB, volume.deb[].bytes())
    var meta_bytes = size_of(META_DATA, UInt64(volume.meta_data.byte_length()))
    var user_bytes = size_of(USER_DATA, UInt64(volume.user_data.byte_length()))
    var deb_sector = FIRST_FILE_SECTOR
    var meta_sector = deb_sector + sectors(deb_bytes)
    var user_sector = meta_sector + sectors(meta_bytes)
    var end = user_sector + sectors(user_bytes)
    # In the order of their ISO 9660 names, which is the order a directory's records are in.
    var entries = List[Entry]()
    entries.append(Entry("HOSTKEEP.DEB;1", VOLUME_DEB, deb_sector, deb_bytes))
    entries.append(Entry("META_DAT.;1", META_DATA, meta_sector, meta_bytes))
    entries.append(Entry("USER_DAT.;1", USER_DATA, user_sector, user_bytes))
    out.write_all(List[UInt8](length=DESCRIPTOR_SECTOR * SECTOR, fill=UInt8(0)))
    out.write_all(primary_descriptor(end))
    out.write_all(terminator())
    out.write_all(path_table(_LITTLE))
    out.write_all(path_table(_BIG))
    out.write_all(root_directory(entries))
    var digest = _copy_deb(volume.deb[], out)
    _padded(out, _bytes_of(volume.meta_data))
    _padded(out, _bytes_of(volume.user_data))
    return digest^


def _copy_deb[W: ByteSink](deb: OpenFile, mut out: W) raises IoError -> String:
    """Writes the deb from its descriptor, a chunk at a time, then the zeros to the end of its last sector; returns the SHA-256
    of what was written."""
    var hasher = Sha256()
    var at = UInt64(0)
    var size = deb.bytes()
    while at < size:
        var count = CHUNK
        if size - at < UInt64(CHUNK):
            count = Int(size - at)
        var chunk = deb.read(at, count)
        hasher.update(Span(chunk))
        out.write_all(chunk)
        at += UInt64(len(chunk))
    out.write_all(List[UInt8](length=padding(size), fill=UInt8(0)))
    var digest = Array[UInt8, 32](fill=0)
    hasher.finalize_into(digest)
    return hex_lower_array_32(digest)


def padding(bytes: UInt64) -> Int:
    """The zeros after `bytes` bytes to the end of their last sector."""
    return Int((UInt64(SECTOR) - bytes % UInt64(SECTOR)) % UInt64(SECTOR))


def _padded[W: ByteSink](mut out: W, bytes: List[UInt8]) raises IoError:
    """Writes `bytes`, then the zeros to the end of their last sector."""
    out.write_all(bytes)
    out.write_all(List[UInt8](length=padding(UInt64(len(bytes))), fill=UInt8(0)))


def _le32(value: UInt32) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(4):
        out.append(UInt8((value >> UInt32(8 * i)) & 0xFF))
    return out^


def _be32(value: UInt32) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(4):
        out.append(UInt8((value >> UInt32(24 - 8 * i)) & 0xFF))
    return out^


def both16(value: UInt16) -> List[UInt8]:
    """A both-endian 16-bit field."""
    var lo = UInt8(value & 0xFF)
    var hi = UInt8(value >> 8)
    var out = List[UInt8]()
    out.append(lo)
    out.append(hi)
    out.append(hi)
    out.append(lo)
    return out^


def both32(value: UInt32) -> List[UInt8]:
    """A both-endian 32-bit field."""
    var out = _le32(value)
    out.extend(_be32(value))
    return out^


def _zeros(count: Int) -> List[UInt8]:
    return List[UInt8](length=count, fill=UInt8(0))


def spaces(text: List[UInt8], size: Int) -> List[UInt8]:
    """`text`, then spaces to `size` bytes."""
    var out = text.copy()
    while len(out) < size:
        out.append(UInt8(32))
    return out^


def _resize(mut bytes: List[UInt8], size: Int):
    """`bytes` cut or padded with zeros to `size` bytes."""
    while len(bytes) > size:
        _ = bytes.pop()
    while len(bytes) < size:
        bytes.append(UInt8(0))


def primary_descriptor(sector_count: UInt32) -> List[UInt8]:
    """The primary volume descriptor of an image of `sector_count` sectors."""
    var d = List[UInt8]()
    d.append(1)
    d.extend(_bytes_of("CD001"))
    d.append(1)
    d.append(0)
    d.extend(spaces(List[UInt8](), 32))  # the system identifier
    d.extend(spaces(_bytes_of(VOLUME_LABEL), 32))  # the volume identifier
    d.extend(_zeros(8))
    d.extend(both32(sector_count))
    d.extend(_zeros(32))
    d.extend(both16(1))  # the volume set size
    d.extend(both16(1))  # the volume sequence number
    d.extend(both16(2048))  # the logical block size
    d.extend(both32(PATH_TABLE_BYTES))
    d.extend(_le32(L_PATH_SECTOR))
    d.extend(_zeros(4))
    d.extend(_be32(M_PATH_SECTOR))
    d.extend(_zeros(4))
    var no_name = List[UInt8]()
    no_name.append(0)
    d.extend(record(ROOT_SECTOR, 2048, DIRECTORY, no_name, List[UInt8]()))
    # The volume set, publisher, data preparer and application identifiers; the copyright, abstract and bibliographic file
    # identifiers.
    d.extend(spaces(List[UInt8](), 4 * 128 + 3 * 37))
    for _ in range(4):
        # creation, modification, expiration, effective: sixteen `0` digits and a zero offset
        d.extend(_bytes_of("0000000000000000"))
        d.append(0)
    d.append(1)  # the file structure version
    _resize(d, SECTOR)
    return d^


def terminator() -> List[UInt8]:
    """The volume descriptor set terminator."""
    var d = List[UInt8]()
    d.append(255)
    d.extend(_bytes_of("CD001"))
    d.append(1)
    _resize(d, SECTOR)
    return d^


def path_table(order: Int) -> List[UInt8]:
    """The path table of `order` (little-endian 0, big-endian 1), holding the root alone (its sector, and itself as its parent,
    directory number 1), in a sector of its own."""
    var t = List[UInt8]()
    t.append(1)
    t.append(0)
    if order == _LITTLE:
        t.extend(_le32(ROOT_SECTOR))
        t.append(1)
        t.append(0)
    else:
        t.extend(_be32(ROOT_SECTOR))
        t.append(0)
        t.append(1)
    t.append(0)  # the root's identifier, a zero byte,
    t.append(0)  # and the padding after it
    _resize(t, SECTOR)
    return t^


def record(sector: UInt32, bytes: UInt32, flags: UInt8, iso_name: List[UInt8], system_use: List[UInt8]) -> List[UInt8]:
    """A directory record: its extent, its size, its flags, its ISO 9660 name and its system use area, then a zero byte when
    that would leave the record's length odd (ECMA-119 gives every record an even length). Every record of this image is under
    256 bytes."""
    var pad = 0
    if len(iso_name) % 2 == 0:
        pad = 1
    var unpadded = 33 + len(iso_name) + pad + len(system_use)
    var length = unpadded + unpadded % 2
    var r = List[UInt8]()
    r.append(UInt8(length))
    r.append(0)
    r.extend(both32(sector))
    r.extend(both32(bytes))
    r.extend(_zeros(7))  # the recording date and time: not specified
    r.append(flags)
    r.append(0)
    r.append(0)
    r.extend(both16(1))  # the volume sequence number
    r.append(UInt8(len(iso_name)))
    r.extend(iso_name.copy())
    r.extend(_zeros(pad))
    r.extend(system_use.copy())
    _resize(r, length)
    return r^


def su_entry(signature: String, data: List[UInt8]) -> List[UInt8]:
    """A system use entry, of version 1."""
    var e = _bytes_of(signature)
    e.append(UInt8(4 + len(data)))
    e.append(1)
    e.extend(data.copy())
    return e^


def px(mode: UInt32, links: UInt32) -> List[UInt8]:
    """The `PX` entry of `mode`, owned by root, with `links` links."""
    var data = both32(mode)
    data.extend(both32(links))
    data.extend(both32(0))  # the owner
    data.extend(both32(0))  # the group
    return su_entry("PX", data)


def root_directory(entries: List[Entry]) -> List[UInt8]:
    """The root directory of `entries`, in one sector."""
    var er = List[UInt8]()
    er.append(UInt8(RRIP_ID.byte_length()))
    er.append(UInt8(RRIP_DESCRIPTION.byte_length()))
    er.append(0)
    er.append(1)
    er.extend(_bytes_of(RRIP_ID))
    er.extend(_bytes_of(RRIP_DESCRIPTION))
    var sp = List[UInt8]()
    sp.append(0xBE)
    sp.append(0xEF)
    sp.append(0)
    var dot = su_entry("SP", sp)
    dot.extend(px(DIRECTORY_MODE, 2))
    dot.extend(su_entry("ER", er))
    var no_name = List[UInt8]()
    no_name.append(0)
    var parent_name = List[UInt8]()
    parent_name.append(1)
    var dir = record(ROOT_SECTOR, 2048, DIRECTORY, no_name, dot)
    dir.extend(record(ROOT_SECTOR, 2048, DIRECTORY, parent_name, px(DIRECTORY_MODE, 2)))
    for i in range(len(entries)):
        var nm = List[UInt8]()
        nm.append(0)
        nm.extend(_bytes_of(entries[i].name))
        var system_use = px(FILE_MODE, 1)
        system_use.extend(su_entry("NM", nm))
        dir.extend(record(entries[i].sector, entries[i].bytes, 0, _bytes_of(entries[i].iso_name), system_use))
    _resize(dir, SECTOR)
    return dir^
