# =============================================================================
# package.mojo -- where hostkeeper's pkg is, and the fetch of it.
# =============================================================================
#
# The port of crates/hostkeeper-bootstrap/src/package.rs (docs/design/mac-bootstrap.md, sections 3 and 4), over the repository's own formats
# and the daemon's own transport:
#
# 1. `<base>/hostkeeper-repository.json`, the descriptor, read by `hostkeeper_release.descriptor.check_descriptor`; its `macos-pkg` format
#    says the directory of the installers and the platforms they are built for (`PLATFORM` must be one).
# 2. `<base>/<path>/<dir>/stable.json`, the pointer: `{"version", "files": {<name>: {"sha256", "size"}}}`. The file is
#    `hostkeeper-<version>-macos-arm64.pkg`.
# 3. `<base>/<path>/<dir>/<version>/<file>`, the pkg, written to the staging file as it arrives and hashed in the same pass, with no
#    whole-file buffer. The size and the SHA-256 must be the pointer's, which guards against a cut or corrupted transfer; it is the same
#    origin as the file, so the signer check is what decides.
#
# Deviations from the Rust: the writer of `fetch` is a `Sink` trait (the Rust `dyn Write`), and `fetch` answers a `Fetched` where the Rust
# answers a tuple; the SHA-256 is komira's streaming `crypto.Sha256`; a body that cannot be read is a `ReadError` of the transport, which
# says its kind, where the Rust names the `io::Error`; a pointer that is not JSON names komira's JSON text.
#
# Not ported: nothing.
# =============================================================================

from crypto import Sha256, hex_lower_array_32
from json import JsonValue, parse_json_bytes
from libc.at_calls import OpenFlags
from libc.owned_fd import OwnedFd

from hostkeeper_install._sys import open_path, write_fd
from hostkeeper_package.net import ReadError, Response, Timeouts, Transport
from hostkeeper_package.ports import NetError
from hostkeeper_release.descriptor import DESCRIPTOR_FILE, MAX_DESCRIPTOR_BYTES, check_descriptor
from hostkeeper_steps._sys import IoError

from hostkeeper_bootstrap.settings import Settings

comptime PLATFORM = "macos-arm64"
"""The platform of the pkg the bootstrap installs."""
comptime PACKAGE = "hostkeeper"
"""The name of hostkeeper's package in the repository's `macos-pkg` format."""
comptime POINTER = "stable.json"
"""The pointer's file name, the repository's `stable` channel."""
comptime MAX_POINTER_BYTES: UInt64 = 64 * 1024
"""The most bytes of the pointer."""
comptime CHUNK: Int = 64 * 1024
"""The most bytes of one read of a body."""


struct PackageError(Copyable, Movable, Writable):
    """Why the pkg could not be found or fetched."""

    comptime NET: Int = 0
    comptime STATUS: Int = 1
    comptime TOO_LARGE: Int = 2
    comptime READ: Int = 3
    comptime DESCRIPTOR: Int = 4
    comptime NO_MACOS_PKG: Int = 5
    comptime POINTER: Int = 6
    comptime SIZE: Int = 7
    comptime DIGEST: Int = 8
    comptime STAGING: Int = 9
    var kind: Int
    var url: String
    """The URL asked for; the staging file's path for `STAGING`."""
    var why: String
    """What the network, the reader, the descriptor or the pointer said; the SHA-256 found, for `DIGEST`."""
    var wanted_text: String
    """For `DIGEST`: the SHA-256 the pointer names."""
    var status: UInt16
    var limit: UInt64
    var found: UInt64
    """For `SIZE`: the bytes the pkg has."""
    var wanted: UInt64
    """For `SIZE`: the bytes the pointer says."""

    def __init__(out self, kind: Int, url: String = String(), why: String = String()):
        self.kind = kind
        self.url = url.copy()
        self.why = why.copy()
        self.wanted_text = String()
        self.status = 0
        self.limit = 0
        self.found = 0
        self.wanted = 0

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NET:
            writer.write("GET ", self.url, ": ", self.why)
        elif self.kind == Self.STATUS:
            writer.write("GET ", self.url, " answered ", self.status)
        elif self.kind == Self.TOO_LARGE:
            writer.write("GET ", self.url, ": the body is larger than ", self.limit, " bytes")
        elif self.kind == Self.READ:
            writer.write("GET ", self.url, ": the body could not be read: ", self.why)
        elif self.kind == Self.DESCRIPTOR:
            writer.write("the repository descriptor is refused: ", self.why)
        elif self.kind == Self.NO_MACOS_PKG:
            writer.write("the repository has no macos-pkg format for ", PLATFORM)
        elif self.kind == Self.POINTER:
            writer.write("the pointer ", self.url, " is not what a pointer is: ", self.why)
        elif self.kind == Self.SIZE:
            writer.write("the pkg is ", self.found, " bytes, the pointer says ", self.wanted)
        elif self.kind == Self.DIGEST:
            writer.write("the pkg's SHA-256 is ", self.why, ", the pointer says ", self.wanted_text)
        else:
            writer.write("the staging file ", self.url, ": ", self.why)


struct Located(Copyable, Equatable, Movable, Writable):
    """The pkg the repository's pointer names."""

    var version: String
    var url: String
    var sha256: String
    var size: UInt64

    def __init__(out self, version: String, url: String, sha256: String, size: UInt64):
        self.version = version.copy()
        self.url = url.copy()
        self.sha256 = sha256.copy()
        self.size = size

    def __eq__(self, other: Self) -> Bool:
        return (
            self.version == other.version
            and self.url == other.url
            and self.sha256 == other.sha256
            and self.size == other.size
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "Located { version: ", self.version, ", url: ", self.url, ", sha256: ", self.sha256, ", size: ", self.size, " }"
        )


struct Fetched(Copyable, Movable):
    """What a fetch wrote: the bytes and their SHA-256 as lower-case hex."""

    var count: UInt64
    var digest: String

    def __init__(out self, count: UInt64, digest: String):
        self.count = count
        self.digest = digest.copy()


trait Sink:
    """Where a fetch writes the body: the Rust `Write`."""

    def put(mut self, bytes: Span[UInt8, _]) raises IoError:
        """Writes all of `bytes`."""
        ...


struct ListSink(Sink, Copyable, Movable):
    """A sink that keeps what it is given, in memory."""

    var data: List[UInt8]

    def __init__(out self):
        self.data = List[UInt8]()

    def put(mut self, bytes: Span[UInt8, _]) raises IoError:
        self.data.extend(bytes)


struct FileSink(Sink, Movable):
    """A sink that writes an open file."""

    var _fd: OwnedFd
    var _path: String

    def __init__(out self, var fd: OwnedFd, path: String):
        self._fd = fd^
        self._path = path.copy()

    def put(mut self, bytes: Span[UInt8, _]) raises IoError:
        write_fd(self._fd, bytes, self._path)


def _timeouts(settings: Settings, total: UInt64) -> Timeouts:
    return Timeouts(settings.bounds.connect_timeout_secs, total)


def fetch[
    T: Transport, S: Sink
](transport: T, url: String, timeouts: Timeouts, limit: UInt64, mut sink: S) raises PackageError -> Fetched:
    """One GET of `url` into `sink`, at most `limit` bytes; the bytes written and their SHA-256 as lower-case hex."""
    var response = _open(transport, url, timeouts)
    if response.status != 200:
        var error = PackageError(PackageError.STATUS, url)
        error.status = response.status
        raise error^
    var too_large = PackageError(PackageError.TOO_LARGE, url)
    too_large.limit = limit
    if response.content_length and response.content_length.value() > limit:
        raise too_large^
    var hasher = Sha256()
    var count: UInt64 = 0
    while count <= limit:
        var room = limit + 1 - count
        var ask = CHUNK
        if room < UInt64(CHUNK):
            ask = Int(room)
        var chunk: List[UInt8]
        try:
            chunk = response.body.read(ask)
        except e:
            raise PackageError(PackageError.READ, url, String(e))
        if len(chunk) == 0:
            break
        try:
            sink.put(Span(chunk))
        except e:
            raise PackageError(PackageError.READ, url, String(e))
        hasher.update(Span(chunk))
        count += UInt64(len(chunk))
        if count > limit:
            raise too_large^
    var digest = Array[UInt8, 32](fill=0)
    hasher.finalize_into(digest)
    return Fetched(count, hex_lower_array_32(digest))


def _open[T: Transport](transport: T, url: String, timeouts: Timeouts) raises PackageError -> Response[T.Body]:
    try:
        return transport.open(url, timeouts)
    except e:
        raise PackageError(PackageError.NET, url, String(e))


def _get_small[
    T: Transport
](transport: T, url: String, timeouts: Timeouts, limit: UInt64) raises PackageError -> List[UInt8]:
    """A small body, whole."""
    var sink = ListSink()
    _ = fetch(transport, url, timeouts, limit, sink)
    return sink.data.copy()


def _is_version(text: String) -> Bool:
    """Whether `text` can be one path component of a version."""
    var bytes = text.as_bytes()
    if len(bytes) < 1 or len(bytes) > 64:
        return False
    for b in bytes:
        var alnum = (
            (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
            or (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
            or (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))
        )
        if not (alnum or b == UInt8(ord(".")) or b == UInt8(ord("-")) or b == UInt8(ord("+")) or b == UInt8(ord("_"))):
            return False
    return True


def _is_sha256(text: String) -> Bool:
    var bytes = text.as_bytes()
    if len(bytes) != 64:
        return False
    for b in bytes:
        var digit = (
            (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
            or (b >= UInt8(ord("a")) and b <= UInt8(ord("f")))
            or (b >= UInt8(ord("A")) and b <= UInt8(ord("F")))
        )
        if not digit:
            return False
    return True


def _string_member(object: JsonValue, key: String) -> Optional[String]:
    """The text of `key` in `object`; nothing when it has no such key or the value is not a string."""
    try:
        return Optional[String](object.get(key).as_string())
    except:
        return Optional[String]()


def _size_member(object: JsonValue, key: String) -> Optional[UInt64]:
    """The whole number at `key` in `object`; nothing when it has none or the value is not one."""
    try:
        return Optional[UInt64](object.get(key).as_uint64())
    except:
        return Optional[UInt64]()


def _entry(files: JsonValue, name: String) -> Optional[JsonValue]:
    """The entry `name` of `files`; nothing when `files` is not an object or has none."""
    try:
        return Optional[JsonValue](files.get(name))
    except:
        return Optional[JsonValue]()


def locate[T: Transport](transport: T, settings: Settings) raises PackageError -> Located:
    """Reads the descriptor and the pointer, and names the pkg."""
    var base = settings.release_channel.copy()
    var small = _timeouts(settings, settings.bounds.fetch_timeout_secs)
    var bytes = _get_small(transport, base + "/" + DESCRIPTOR_FILE, small, UInt64(MAX_DESCRIPTOR_BYTES))
    var format: Optional[String] = None
    var dir = String()
    try:
        var described = check_descriptor(bytes)
        if described.macos_pkg:
            var mac = described.macos_pkg.value().copy()
            for platform in mac.platforms:
                if platform == PLATFORM:
                    dir = base + "/" + mac.path + "/" + mac.dir(PACKAGE)
                    format = Optional[String](dir)
    except e:
        raise PackageError(PackageError.DESCRIPTOR, String(), String(e))
    if not format:
        raise PackageError(PackageError.NO_MACOS_PKG)
    var pointer_url = dir + "/" + POINTER
    var pointer = _get_small(transport, pointer_url, small, MAX_POINTER_BYTES)
    var value: JsonValue
    try:
        value = parse_json_bytes(pointer)
    except e:
        raise PackageError(PackageError.POINTER, pointer_url, String(e))
    var version = _string_member(value, "version")
    if not version or not _is_version(version.value()):
        raise PackageError(PackageError.POINTER, pointer_url, "version is missing or is not a version")
    var name = PACKAGE + "-" + version.value() + "-" + PLATFORM + ".pkg"
    var files = JsonValue.empty_object()
    try:
        files = value.get("files")
    except:
        pass
    var entry = _entry(files, name)
    if not entry:
        raise PackageError(PackageError.POINTER, pointer_url, "files lists no " + name)
    var sha256 = _string_member(entry.value(), "sha256")
    if not sha256 or not _is_sha256(sha256.value()):
        raise PackageError(PackageError.POINTER, pointer_url, "the file's sha256 is missing or is not 64 hex digits")
    var size = _size_member(entry.value(), "size")
    if not size:
        raise PackageError(PackageError.POINTER, pointer_url, "the file's size is missing or is not a whole number")
    return Located(version.value(), dir + "/" + version.value() + "/" + name, sha256.value().lower(), size.value())


def download[
    T: Transport
](transport: T, settings: Settings, located: Located, staging: String) raises PackageError:
    """Downloads `located` to the new file `staging` (mode 0600; created exclusively: it never replaces a file and never follows a link) and
    holds it to the pointer's size and digest. On a mismatch the file is left for the caller to remove."""
    var limit = settings.bounds.max_package_bytes
    if located.size < limit:
        limit = located.size
    var fd: OwnedFd
    try:
        fd = open_path(staging, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE, 0o600)
    except e:
        raise PackageError(PackageError.STAGING, staging, String(e))
    var sink = FileSink(fd^, staging)
    var got = fetch(transport, located.url, _timeouts(settings, settings.bounds.fetch_timeout_secs), limit, sink)
    if got.count != located.size:
        var error = PackageError(PackageError.SIZE)
        error.found = got.count
        error.wanted = located.size
        raise error^
    if got.digest != located.sha256:
        var error = PackageError(PackageError.DIGEST, String(), got.digest)
        error.wanted_text = located.sha256.copy()
        raise error^
