# =============================================================================
# serve_sealed.mojo -- the sealed directory, checked at start (docs/design/network-install.md, section 5, point 1: "`pxe
# serve` checks the seal at start and refuses to start on any difference"). The port of crates/hostkeeper-pxe/src/serve/sealed.rs.
#
# `Sealed.open(...)` reads `seal.json` (seal.mojo), and for each platform it names opens every file of its boot set and its deb,
# without following a link, measures its size and SHA-256 from the open file and compares both with the seal. Any difference
# refuses the start, naming the file: a file that is missing, not a regular file, of another size or another digest; a seal
# that is missing, does not parse, or is of a format this release cannot read; and a file the seal names under another name
# than its platform's (a mixed or hand-edited set). A platform key this release does not serve is skipped, and named in the
# start line; a seal with no platform this release serves is refused.
#
# Each file is kept open, and every answer reads the file that was checked, by offset, from that descriptor: a file renamed
# over or replaced after the start is not what is served. Files in the directory that the seal does not name are never
# opened, and never served.
#
# Deviations from the Rust:
#
#   * `hostkeeper_pxe_seed` (the Rust `LinuxPlatform`, `IsoName`, `deb_path`, `kernel_path`, `initrd_path`) is another
#     package, ported on its own; this module stands without it. The platforms are `BootPlatform` (the Rust `linux_of_boot` is
#     a bijection), the sets are kept in the order of `LinuxPlatform` (x86-64, then arm64), the ISO's served name is a
#     `String` held to the rule of `IsoName::from_str` (1 to 255 bytes of letters, digits and `. _ + -`, not starting with
#     `.`, ending `.iso`), and the loader, kernel, initrd and deb names are the ones `hostkeeper_pxe_seed.layout` and
#     `hostkeeper_pxe_packets` fix, spelled out below.
#   * A file is read at an offset with `_sys.pread`, which the Rust has as `FileExt::read_exact_at`.
#   * An `Arc<OpenFile>` is an `ArcPointer[OpenFile]`.
# =============================================================================

from crypto import Sha256, hex_lower_array_32
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind
from std.memory import ArcPointer

from hostkeeper_config import debug_str
from hostkeeper_steps._json import JsonShape
from hostkeeper_steps._sys import IoError, fstat_fd, join, open_nofollow, read_some, read_text

from hostkeeper_pxe._sys import pread
from hostkeeper_pxe._text import tail
from hostkeeper_pxe.platform import BootPlatform
from hostkeeper_pxe.seal import SEAL_FILE, SEAL_FORMAT, Seal, SealedFile

comptime CHUNK: Int = 1 << 20
"""The bytes read from a file at a time, when it is measured and when it is served."""

comptime MAX_ISO_NAME: Int = 255
"""The longest served name of an ISO, in bytes."""


struct SealError(Copyable, Movable, Writable):
    """Why the sealed directory is refused. Each names the file."""

    comptime NO_SEAL: Int = 0
    """No `seal.json` could be read: the directory was never sealed, or is not there."""
    comptime UNREADABLE: Int = 1
    """`seal.json` is not a seal."""
    comptime FORMAT: Int = 2
    """The seal is of a format this release cannot read."""
    comptime NAME: Int = 3
    """A file of a platform is sealed under another name than the platform's."""
    comptime ISO_NAME: Int = 4
    """The ISO's sealed name is not one file name ending in `.iso`."""
    comptime OPEN: Int = 5
    """A sealed file cannot be opened or read."""
    comptime NOT_REGULAR: Int = 6
    """A sealed name is not a regular file."""
    comptime SIZE: Int = 7
    """A sealed file's size differs from the seal."""
    comptime DIGEST: Int = 8
    """A sealed file's SHA-256 differs from the seal."""
    comptime NO_PLATFORM: Int = 9
    """The seal names no platform this release serves."""
    var kind: Int
    var io: IoError
    """For `NO_SEAL` and `OPEN`: why."""
    var text: String
    """For `UNREADABLE`: why the text is not a seal."""
    var format: UInt32
    """For `FORMAT`: the number the seal carries."""
    var platform: BootPlatform
    """For `NAME` and `ISO_NAME`."""
    var part: String
    """For `NAME`: the part."""
    var found: String
    """For `NAME` and `ISO_NAME`: the name the seal gives; for `DIGEST`: the digest measured."""
    var want: String
    """For `NAME`: the name its platform's part has."""
    var name: String
    """For `OPEN`, `NOT_REGULAR`, `SIZE` and `DIGEST`: the file."""
    var sealed_bytes: UInt64
    var found_bytes: UInt64
    var sealed_sha256: String

    def __init__(out self, kind: Int):
        self.kind = kind
        self.io = IoError.other("")
        self.text = String()
        self.format = 0
        self.platform = BootPlatform.LINUX_ARM64
        self.part = String()
        self.found = String()
        self.want = String()
        self.name = String()
        self.sealed_bytes = 0
        self.found_bytes = 0
        self.sealed_sha256 = String()

    @staticmethod
    def no_seal(var io: IoError) -> Self:
        var out = Self(Self.NO_SEAL)
        out.io = io^
        return out^

    @staticmethod
    def unreadable(text: String) -> Self:
        var out = Self(Self.UNREADABLE)
        out.text = text.copy()
        return out^

    @staticmethod
    def wrong_format(format: UInt32) -> Self:
        var out = Self(Self.FORMAT)
        out.format = format
        return out^

    @staticmethod
    def wrong_name(platform: BootPlatform, part: String, found: String, want: String) -> Self:
        var out = Self(Self.NAME)
        out.platform = platform
        out.part = part.copy()
        out.found = found.copy()
        out.want = want.copy()
        return out^

    @staticmethod
    def iso_name(platform: BootPlatform, found: String) -> Self:
        var out = Self(Self.ISO_NAME)
        out.platform = platform
        out.found = found.copy()
        return out^

    @staticmethod
    def open(name: String, var io: IoError) -> Self:
        var out = Self(Self.OPEN)
        out.name = name.copy()
        out.io = io^
        return out^

    @staticmethod
    def not_regular(name: String) -> Self:
        var out = Self(Self.NOT_REGULAR)
        out.name = name.copy()
        return out^

    @staticmethod
    def size(name: String, sealed: UInt64, found: UInt64) -> Self:
        var out = Self(Self.SIZE)
        out.name = name.copy()
        out.sealed_bytes = sealed
        out.found_bytes = found
        return out^

    @staticmethod
    def digest(name: String, sealed: String, found: String) -> Self:
        var out = Self(Self.DIGEST)
        out.name = name.copy()
        out.sealed_sha256 = sealed.copy()
        out.found = found.copy()
        return out^

    @staticmethod
    def no_platform() -> Self:
        return Self(Self.NO_PLATFORM)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NO_SEAL:
            writer.write(SEAL_FILE, " cannot be read (", self.io, "): the directory was not sealed by pxe prepare")
        elif self.kind == Self.UNREADABLE:
            writer.write(SEAL_FILE, " is not a seal: ", self.text)
        elif self.kind == Self.FORMAT:
            writer.write(SEAL_FILE, " is of format ", self.format, "; this release reads format ", SEAL_FORMAT)
        elif self.kind == Self.NAME:
            writer.write(
                "the ", self.part, " of ", self.platform, " is sealed as ", debug_str(self.found), ", not ",
                debug_str(self.want),
            )
        elif self.kind == Self.ISO_NAME:
            writer.write(
                "the ISO of ", self.platform, " is sealed as ", debug_str(self.found),
                ", which is not an ISO's file name",
            )
        elif self.kind == Self.OPEN:
            writer.write(self.name, ": ", self.io)
        elif self.kind == Self.NOT_REGULAR:
            writer.write(self.name, ": not a regular file")
        elif self.kind == Self.SIZE:
            writer.write(self.name, ": ", self.found_bytes, " bytes, and the seal says ", self.sealed_bytes)
        elif self.kind == Self.DIGEST:
            writer.write(self.name, ": its SHA-256 is ", self.found, ", and the seal says ", self.sealed_sha256)
        else:
            writer.write(SEAL_FILE, " names no platform this release serves (linux-x86_64, linux-arm64)")


struct OpenFile(Movable):
    """One sealed file, open: its name, its size and SHA-256, and the descriptor every answer reads it from."""

    var _name: String
    var _bytes: UInt64
    var _sha256: String
    var _fd: OwnedFd

    def __init__(out self, name: String, bytes: UInt64, sha256: String, var fd: OwnedFd):
        self._name = name.copy()
        self._bytes = bytes
        self._sha256 = sha256.copy()
        self._fd = fd^

    def name(self) -> String:
        """Its name in the directory, which is the name it is served as."""
        return self._name.copy()

    def bytes(self) -> UInt64:
        """Its size, as sealed and measured."""
        return self._bytes

    def sha256(self) -> String:
        """Its SHA-256, as sealed and measured at the check: 64 lowercase hex digits."""
        return self._sha256.copy()

    def read(self, start: UInt64, len: Int) raises IoError -> List[UInt8]:
        """The `len` bytes of the file from `start`. A file cut short since the start is an error (`_sys.UNEXPECTED_EOF`), so a
        short answer is never sent as a whole one."""
        return pread(self._fd, start, len)


struct BootSet(Copyable, Equatable, Movable, Writable):
    """The boot set of one platform, as served."""

    var iso: String
    """The served name of its live-server ISO."""
    var shim: String
    """The TFTP name of its shim."""
    var grub: String
    """The TFTP name of its GRUB."""

    def __init__(out self, iso: String, shim: String, grub: String):
        self.iso = iso.copy()
        self.shim = shim.copy()
        self.grub = grub.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.iso == other.iso and self.shim == other.shim and self.grub == other.grub

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("BootSet { iso: ", debug_str(self.iso), ", shim: ", debug_str(self.shim), ", grub: ", debug_str(self.grub), " }")


def is_iso_name(text: String) -> Bool:
    """Whether `text` is the served name of an ISO: one file name of 1 to 255 bytes of letters, digits and `. _ + -`, not
    starting with `.`, ending `.iso` (the Rust `IsoName::from_str`)."""
    var bytes = text.as_bytes()
    if len(bytes) < 1 or len(bytes) > MAX_ISO_NAME:
        return False
    for i in range(len(bytes)):
        var b = Int(bytes[i])
        var word = (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122)
        if not (word or b == 46 or b == 95 or b == 43 or b == 45):
            return False
    return not text.startswith(".") and text.endswith(".iso")


def loader_names(platform: BootPlatform) -> Tuple[String, String]:
    """The names a platform's boot loaders are served by: the shim and GRUB (`hostkeeper/shimx64.efi`, `hostkeeper/grubx64.efi`;
    `aa64` for arm64)."""
    return ("hostkeeper/shim" + platform.efi_arch() + ".efi", "hostkeeper/grub" + platform.efi_arch() + ".efi")


def kernel_name(platform: BootPlatform) -> String:
    """The served name of a platform's kernel: `vmlinuz-<platform>`."""
    return "vmlinuz-" + platform.as_str()


def initrd_name(platform: BootPlatform) -> String:
    """The served name of a platform's initrd: `initrd-<platform>`."""
    return "initrd-" + platform.as_str()


def deb_name(platform: BootPlatform) -> String:
    """The served name of a platform's hostkeeper deb: `deb/hostkeeper_<deb arch>.deb`."""
    return "deb/hostkeeper_" + platform.deb_arch() + ".deb"


def _rank(platform: BootPlatform) -> Int:
    """The place of a platform in the order of the Rust `LinuxPlatform`: x86-64, then arm64."""
    if platform == BootPlatform.LINUX_X86_64:
        return 0
    return 1


struct Sealed(Movable):
    """The checked directory: every sealed file, open, by its served name, and each platform's boot set."""

    var _names: List[String]
    var _files: List[ArcPointer[OpenFile]]
    var _platforms: List[BootPlatform]
    var _sets: List[BootSet]
    var _skipped: List[String]
    var _version: String

    def __init__(out self, version: String):
        self._names = List[String]()
        self._files = List[ArcPointer[OpenFile]]()
        self._platforms = List[BootPlatform]()
        self._sets = List[BootSet]()
        self._skipped = List[String]()
        self._version = version.copy()

    @staticmethod
    def open(dir: String) raises SealError -> Sealed:
        """The directory `dir`, checked against its seal. Raises a `SealError`, naming the file."""
        var text: String
        try:
            text = read_text(join(dir, SEAL_FILE))
        except e:
            raise SealError.no_seal(e.copy())
        var seal: Seal
        try:
            seal = Seal.parse(text)
        except e:
            raise SealError.unreadable(String(e))
        if seal.seal != SEAL_FORMAT:
            raise SealError.wrong_format(seal.seal)
        var sealed = Sealed(seal.version)
        for i in range(len(seal.platforms.keys)):
            var key = seal.platforms.keys[i].copy()
            var platform: BootPlatform
            try:
                platform = BootPlatform.parse(key)
            except:
                sealed._skipped.append(key^)
                continue
            ref set = seal.platforms.sets[i]
            var loaders = loader_names(platform)
            var deb = SealedFile(set.deb.bytes, set.deb.name, set.deb.sha256)
            var parts = List[String]()
            var entries = List[SealedFile]()
            var wants = List[String]()
            parts.append("shim")
            entries.append(set.shim.copy())
            wants.append(loaders[0])
            parts.append("grub")
            entries.append(set.grub.copy())
            wants.append(loaders[1])
            parts.append("kernel")
            entries.append(set.kernel.copy())
            wants.append(kernel_name(platform))
            parts.append("initrd")
            entries.append(set.initrd.copy())
            wants.append(initrd_name(platform))
            parts.append("deb")
            entries.append(deb^)
            wants.append(deb_name(platform))
            for k in range(len(parts)):
                if entries[k].name != wants[k]:
                    raise SealError.wrong_name(platform, parts[k], entries[k].name, wants[k])
                sealed._check(dir, entries[k])
            if not is_iso_name(set.iso.name):
                raise SealError.iso_name(platform, set.iso.name)
            sealed._check(dir, set.iso)
            sealed._insert_set(platform, BootSet(set.iso.name, loaders[0], loaders[1]))
        if len(sealed._sets) == 0:
            raise SealError.no_platform()
        return sealed^

    def _insert_set(mut self, platform: BootPlatform, var set: BootSet):
        """Keeps the set of `platform` in the order of `LinuxPlatform`; a platform that has one replaces it."""
        for i in range(len(self._platforms)):
            if self._platforms[i] == platform:
                self._sets[i] = set^
                return
        var place = len(self._platforms)
        for i in range(len(self._platforms)):
            if _rank(platform) < _rank(self._platforms[i]):
                place = i
                break
        self._platforms.insert(place, platform)
        self._sets.insert(place, set^)

    def _check(mut self, dir: String, entry: SealedFile) raises SealError:
        """Opens `entry` under `dir`, measures it, and keeps it once it matches."""
        var name = entry.name.copy()
        var fd: OwnedFd
        var kind: FileKind
        try:
            fd = open_nofollow(join(dir, name), True)
            kind = fstat_fd(fd).kind
        except e:
            raise SealError.open(name, e.copy())
        if kind != FileKind.REGULAR:
            raise SealError.not_regular(name)
        var hasher = Sha256()
        var bytes = UInt64(0)
        var chunk = List[UInt8]()
        try:
            while True:
                var n = read_some(fd, chunk, CHUNK)
                if n == 0:
                    break
                hasher.update(Span(chunk))
                bytes += UInt64(n)
        except e:
            raise SealError.open(name, e.copy())
        var digest = Array[UInt8, 32](fill=0)
        hasher.finalize_into(digest)
        var found = hex_lower_array_32(digest)
        if bytes != entry.bytes:
            raise SealError.size(name, entry.bytes, bytes)
        if found != entry.sha256:
            raise SealError.digest(name, entry.sha256, found)
        var file = ArcPointer[OpenFile](OpenFile(name, bytes, found, fd^))
        for i in range(len(self._names)):
            if self._names[i] == name:
                self._files[i] = file^
                return
        var place = len(self._names)
        for i in range(len(self._names)):
            if name < self._names[i]:
                place = i
                break
        self._names.insert(place, name^)
        self._files.insert(place, file^)

    def file(self, name: String) -> Optional[ArcPointer[OpenFile]]:
        """The sealed file served as `name` (relative, no leading `/`), if the seal names it."""
        for i in range(len(self._names)):
            if self._names[i] == name:
                return Optional[ArcPointer[OpenFile]](self._files[i])
        return None

    def names(self) -> List[String]:
        """Every sealed file's served name, in byte order."""
        return self._names.copy()

    def set(self, platform: BootPlatform) -> Optional[BootSet]:
        """The boot set of `platform`, if the directory holds one."""
        for i in range(len(self._platforms)):
            if self._platforms[i] == platform:
                return Optional[BootSet](self._sets[i].copy())
        return None

    def platforms(self) -> List[BootPlatform]:
        """The platforms with a boot set, in the order of the Rust `LinuxPlatform` (x86-64, then arm64)."""
        return self._platforms.copy()

    def skipped(self) -> List[String]:
        """The platform keys of the seal this release does not serve."""
        return self._skipped.copy()

    def version(self) -> String:
        """The hostkeeper release the directory was fetched from."""
        return self._version.copy()
