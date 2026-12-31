# =============================================================================
# testing_deb.mojo -- debs made in memory: an `ar` archive of `debian-binary`, a `control.tar.xz` and a `data.tar` of the
# compression asked for, whose entries are given with a leading `./` as `dpkg-deb` writes them. The port of
# crates/hostkeeper-pxe/src/testing/deb.rs.
#
# Deviations from the Rust: the tar is written with komira's `tar` writer (GNU format), the compressors are komira's (zlib's
# gzip, libzstd, liblzma); an `Entry` is a struct, not a tuple.
# =============================================================================

from compression.xz_buffer import XZ_CHECK_CRC64, XZ_PRESET_DEFAULT, xz_compress_into
from compression.zstd_frame import ZSTD_DEFAULT_LEVEL, zstd_compress_bound, zstd_compress_into
from tar import TarHeader, TarKind, write_end, write_entry
from zlib import ZLIB_LEVEL_DEFAULT, ZLIB_WINDOW_BITS_GZIP, zlib_compress_bound, zlib_deflate_into


comptime FILE: Int = 0
"""A regular file."""
comptime SYMLINK: Int = 1
"""A symbolic link, to `elsewhere`."""


struct Entry(Copyable, Movable):
    """A tar entry: its path (without `./`), its bytes and its kind (`FILE` or `SYMLINK`)."""

    var path: String
    var bytes: List[UInt8]
    var kind: Int

    def __init__(out self, path: String, var bytes: List[UInt8], kind: Int):
        self.path = path.copy()
        self.bytes = bytes^
        self.kind = kind


def entry(path: String, bytes: String, kind: Int = FILE) -> Entry:
    """The entry `path` of the bytes of the text `bytes`."""
    var data = List[UInt8]()
    data.extend(bytes.as_bytes())
    return Entry(path, data^, kind)


def tar(entries: List[Entry]) raises -> List[UInt8]:
    """A tar of `entries`, with a directory entry first."""
    var out = List[UInt8]()
    write_entry(out, TarHeader("./usr/", TarKind.DIRECTORY, 0o755), List[UInt8]())
    for e in entries:
        if e.kind == FILE:
            write_entry(out, TarHeader("./" + e.path, TarKind.REGULAR, 0o644), Span(e.bytes))
        else:
            write_entry(out, TarHeader("./" + e.path, TarKind.SYMLINK, 0o644, "elsewhere"), List[UInt8]())
    write_end(out)
    return out^


def compress(name: String, tar: List[UInt8]) raises -> List[UInt8]:
    """`tar` compressed as the member `name` (`data.tar`, `data.tar.gz`, `.xz` or `.zst`, or any other name, left as it is)."""
    if name == "data.tar.gz":
        var dst = List[UInt8](length=zlib_compress_bound(len(tar), ZLIB_WINDOW_BITS_GZIP), fill=UInt8(0))
        var n = zlib_deflate_into(Span(dst), Span(tar), ZLIB_LEVEL_DEFAULT, ZLIB_WINDOW_BITS_GZIP)
        dst.resize(n, UInt8(0))
        return dst^
    if name == "data.tar.xz":
        var dst = List[UInt8](length=len(tar) + len(tar) // 2 + 4096, fill=UInt8(0))
        var n = xz_compress_into(Span(dst), Span(tar), XZ_PRESET_DEFAULT, XZ_CHECK_CRC64)
        dst.resize(n, UInt8(0))
        return dst^
    if name == "data.tar.zst":
        var dst = List[UInt8](length=zstd_compress_bound(len(tar)), fill=UInt8(0))
        var n = zstd_compress_into(Span(dst), Span(tar), ZSTD_DEFAULT_LEVEL)
        dst.resize(n, UInt8(0))
        return dst^
    return tar.copy()


def _field(text: String, width: Int) -> String:
    """`text` padded with spaces to `width`."""
    var out = text.copy()
    while out.byte_length() < width:
        out += " "
    return out^


def member(name: String, body: List[UInt8]) -> List[UInt8]:
    """One `ar` member: the header, the body, a padding byte after a body of odd length."""
    var head = (
        _field(name + "/", 16)
        + _field("0", 12)
        + _field("0", 6)
        + _field("0", 6)
        + _field("100644", 8)
        + _field(String(len(body)), 10)
        + "`\n"
    )
    var out = List[UInt8]()
    out.extend(head.as_bytes())
    out.extend(Span(body))
    if len(body) % 2 == 1:
        out.append(10)
    return out^


def text_member(name: String, body: String) -> List[UInt8]:
    """`member` of the bytes of the text `body`."""
    var data = List[UInt8]()
    data.extend(body.as_bytes())
    return member(name, data)


def magic() -> List[UInt8]:
    """The magic bytes of an `ar` archive."""
    var out = List[UInt8]()
    out.extend("!<arch>\n".as_bytes())
    return out^


def deb(data_name: String, entries: List[Entry]) raises -> List[UInt8]:
    """A deb whose `data.tar` member is `data_name`, holding `entries`."""
    var out = magic()
    out.extend(text_member("debian-binary", "2.0\n"))
    # A control member of odd length, so the padding byte is skipped.
    out.extend(text_member("control.tar.xz", "not read"))
    out.extend(member(data_name, compress(data_name, tar(entries))))
    return out^
