# =============================================================================
# fetch.mojo -- the fetch of `pxe` (docs/design/network-install.md, section 5, item N8), run by the `prepare` step of the
# package's hook: download the boot sets and the hostkeeper debs of a release into a new directory, verify them, and seal it.
# The port of crates/hostkeeper-pxe/src/fetch.rs.
#
# The steps, in order; each file is written once, measured in the pass that writes it:
#
#   1. The directory is made; it must not exist, and its parent must. Everything below is written under it, and on any refusal
#      it is removed whole, so a refused fetch keeps nothing.
#   2. `netboot.json` and its bundle `netboot.json.sigstore.json` are downloaded from the release (`<release>/netboot.json`),
#      and the attestation is checked: the bundle must list the file's SHA-256, and the daemon's verifier must confirm that the
#      trusted signer made it. Only then is `netboot.json` read (`Netboot.parse`) for the platforms asked for.
#   3. For each platform, the hostkeeper deb of the release, `hostkeeper_<version>_<arch>.deb`, is downloaded to
#      `deb/hostkeeper_<arch>.deb` (the path the seeds of item N6 fetch it by), at most `max_deb_bytes` of the daemon config,
#      and its attestation is checked the same way. The debs come before the ISOs, so a release whose deb is refused is refused
#      before gigabytes are downloaded.
#   4. For each platform, the ISO is downloaded from its pinned URL to its pinned name, stopped one byte past its pinned size,
#      and must have that size and SHA-256. Only then is it opened, and the kernel and initrd are copied out of it, and the shim
#      and GRUB out of the debs of its pool, each to its served name and each held to its own pin.
#   5. The bundles, the copy of `netboot.json` and `gh`'s home (all under `.verify/`) are removed, and the seal is written last.
#
# Every refusal is a `FetchError` that names what was refused: the URL, the asset, or the platform, part and served name of the
# boot file, and for a file taken out of the ISO or a deb the path it was looked for and where.
#
# Deviations from the Rust:
#   * `Ports` is three generic parameters of `fetch` (`T: Transport`, `V: Verifier`, `C: StepClock`); a `Request`'s platforms
#     are a list in the order of `BootPlatform` (a `BTreeSet` there), and its directory is text.
#   * `FetchError.NOT_REMOVED` holds the text of the refusal it follows (the Rust boxes the error); the text of the whole is the
#     same.
#   * A directory is made by `mkdir` and then `chmod` to exactly its mode (the Rust makes it with the mode and then sets the
#     mode again), so for the moment between the two the directory has the default mode and the umask.
# =============================================================================

from hostkeeper_config.daemon import TrustedSigners
from hostkeeper_package.bundle import BUNDLE_SUFFIX, MAX_BUNDLE_BYTES
from hostkeeper_package.net import Timeouts, Transport
from hostkeeper_package.ports import Attested, Verifier
from hostkeeper_steps._sys import IoError, _fsync, _write_all, chmod, fsync_dir, join, mkdir, open_nofollow, read_file
from hostkeeper_steps.clock import StepClock

from hostkeeper_pxe._sys import create_new, remove_dir_all
from hostkeeper_pxe.attest import AttestError, Checker, attest
from hostkeeper_pxe.copy import ByteSink, CopyError, Measured, copy
from hostkeeper_pxe.deb import DebError, extract
from hostkeeper_pxe.download import DownloadError, download
from hostkeeper_pxe.iso import ExtentReader, Iso, IsoError
from hostkeeper_pxe.netboot import BootSet, InDeb, InIso, Netboot, NetbootInvalid, Pin
from hostkeeper_pxe.platform import BootPlatform
from hostkeeper_pxe.seal import (
    SEAL_FILE,
    SEAL_FORMAT,
    Seal,
    SealedDeb,
    SealedFile,
    SealedNetboot,
    SealedPlatforms,
    SealedSet,
)
from libc.owned_fd import OwnedFd

comptime NETBOOT = "netboot.json"
"""The boot-set asset of a release."""
comptime MAX_NETBOOT_BYTES: UInt64 = 1 << 20
"""The most bytes of `netboot.json`."""
comptime VERIFY_DIR = ".verify"
"""The directory of the fetched directory that holds what is checked and not kept: the bundles, the copy of `netboot.json`, and
`gh`'s home (`GH_HOME`). Mode 0700, removed before the seal is written."""
comptime GH_HOME = "gh"
"""The directory under `VERIFY_DIR` that `gh` runs in."""
comptime LOADER_DIR = "hostkeeper"
"""The directory of the shims and GRUBs: that of `hostkeeper/boot.efi` (design section 3)."""
comptime DEB_DIR = "deb"
"""The directory of the debs."""


struct Request(Copyable, Movable):
    """What to fetch, and the bounds of the fetch."""

    var release: String
    """The `https://` URL of the directory that holds the release's assets."""
    var dir: String
    """The new directory."""
    var platforms: List[BootPlatform]
    """The platforms whose boot sets and debs are fetched, in the order of `BootPlatform`; at least one."""
    var signers: TrustedSigners
    """The daemon config's trusted signer."""
    var attestation_timeout_secs: UInt64
    """The daemon config's bound on each attestation check."""
    var max_deb_bytes: UInt64
    """The daemon config's `max_package_bytes`: the most bytes of a deb."""
    var timeouts: Timeouts
    """The bounds of each download."""

    def __init__(
        out self,
        release: String,
        dir: String,
        var platforms: List[BootPlatform],
        var signers: TrustedSigners,
        attestation_timeout_secs: UInt64,
        max_deb_bytes: UInt64,
        var timeouts: Timeouts,
    ):
        self.release = release.copy()
        self.dir = dir.copy()
        self.platforms = platforms^
        self.signers = signers^
        self.attestation_timeout_secs = attestation_timeout_secs
        self.max_deb_bytes = max_deb_bytes
        self.timeouts = timeouts^


struct Part(Copyable, Equatable, Movable, Writable):
    """What a file of a boot set, or the deb of a platform, is."""

    comptime ISO: Int = 0
    comptime SHIM: Int = 1
    comptime GRUB: Int = 2
    comptime KERNEL: Int = 3
    comptime INITRD: Int = 4
    comptime DEB: Int = 5
    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.ISO:
            writer.write("iso")
        elif self.kind == Self.SHIM:
            writer.write("shim")
        elif self.kind == Self.GRUB:
            writer.write("grub")
        elif self.kind == Self.KERNEL:
            writer.write("kernel")
        elif self.kind == Self.INITRD:
            writer.write("initrd")
        else:
            writer.write("deb")


struct FileId(Copyable, Equatable, Movable, Writable):
    """One file of a platform: its part and the name it is served as."""

    var platform: BootPlatform
    var part: Part
    var name: String

    def __init__(out self, platform: BootPlatform, part: Part, name: String):
        self.platform = platform
        self.part = part.copy()
        self.name = name.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.platform == other.platform and self.part == other.part and self.name == other.name

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.platform, " ", self.part, " ", self.name)


struct Taken(Copyable, Equatable, Movable, Writable):
    """How many bytes a file had."""

    var more_than: Bool
    """The copy stopped one byte past `bytes`."""
    var bytes: UInt64

    def __init__(out self, more_than: Bool, bytes: UInt64):
        self.more_than = more_than
        self.bytes = bytes

    @staticmethod
    def exactly(bytes: UInt64) -> Self:
        return Self(False, bytes)

    @staticmethod
    def more(bytes: UInt64) -> Self:
        return Self(True, bytes)

    def __eq__(self, other: Self) -> Bool:
        return self.more_than == other.more_than and self.bytes == other.bytes

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.more_than:
            writer.write("more than ", self.bytes, " bytes")
        else:
            writer.write(self.bytes, " bytes")


struct FetchError(Copyable, Movable, Writable):
    """Why a fetch was refused. The directory is gone unless the refusal is `DIR_EXISTS` (it was never made) or
    `NOT_REMOVED`."""

    comptime DIR_EXISTS: Int = 0
    comptime IO: Int = 1
    comptime DOWNLOAD: Int = 2
    """A download that delivered no body: no connection, a status other than 2xx (a missing asset is a 404), a body that could
    not be read."""
    comptime TOO_LARGE: Int = 3
    """`netboot.json`, a bundle or a deb over its bound."""
    comptime ATTESTATION: Int = 4
    """`netboot.json` or a deb is not attested by the trusted signer, or the check could not be made."""
    comptime NETBOOT: Int = 5
    comptime SIZE: Int = 6
    comptime DIGEST: Int = 7
    comptime MISSING: Int = 8
    """The path a pin names is not in the ISO, or not in the deb."""
    comptime NOT_A_FILE: Int = 9
    comptime UNREADABLE: Int = 10
    """The ISO or a deb in it is not of the form its reader takes."""
    comptime NOT_REMOVED: Int = 11
    """A refusal, after which the directory could not be removed."""
    var kind: Int
    var path: String
    """The directory (`DIR_EXISTS`, `NOT_REMOVED`) or the file (`IO`); for `MISSING` and `NOT_A_FILE` the path looked for."""
    var io: IoError
    var url: String
    var why: String
    """What went wrong, as text: for `DOWNLOAD`, `UNREADABLE`, and the refusal a `NOT_REMOVED` follows."""
    var cap: UInt64
    var asset: String
    var attest: AttestError
    var netboot: NetbootInvalid
    var file: FileId
    var expected_bytes: UInt64
    var got: Taken
    var expected_sha256: String
    var got_sha256: String
    var inside: String

    def __init__(out self, kind: Int):
        self.kind = kind
        self.path = String()
        self.io = IoError.other("")
        self.url = String()
        self.why = String()
        self.cap = 0
        self.asset = String()
        self.attest = AttestError.not_listed("")
        self.netboot = NetbootInvalid("")
        self.file = FileId(BootPlatform.LINUX_X86_64, Part(Part.ISO), "")
        self.expected_bytes = 0
        self.got = Taken.exactly(0)
        self.expected_sha256 = String()
        self.got_sha256 = String()
        self.inside = String()

    @staticmethod
    def dir_exists(dir: String) -> Self:
        var e = Self(Self.DIR_EXISTS)
        e.path = dir.copy()
        return e^

    @staticmethod
    def at_path(path: String, var io: IoError) -> Self:
        var e = Self(Self.IO)
        e.path = path.copy()
        e.io = io^
        return e^

    @staticmethod
    def download_failed(url: String, why: String) -> Self:
        var e = Self(Self.DOWNLOAD)
        e.url = url.copy()
        e.why = why.copy()
        return e^

    @staticmethod
    def too_large(url: String, cap: UInt64) -> Self:
        var e = Self(Self.TOO_LARGE)
        e.url = url.copy()
        e.cap = cap
        return e^

    @staticmethod
    def attestation(asset: String, var why: AttestError) -> Self:
        var e = Self(Self.ATTESTATION)
        e.asset = asset.copy()
        e.attest = why^
        return e^

    @staticmethod
    def from_netboot(var invalid: NetbootInvalid) -> Self:
        var e = Self(Self.NETBOOT)
        e.netboot = invalid^
        return e^

    @staticmethod
    def size(file: FileId, expected: UInt64, got: Taken) -> Self:
        var e = Self(Self.SIZE)
        e.file = file.copy()
        e.expected_bytes = expected
        e.got = got.copy()
        return e^

    @staticmethod
    def digest(file: FileId, expected: String, got: String) -> Self:
        var e = Self(Self.DIGEST)
        e.file = file.copy()
        e.expected_sha256 = expected.copy()
        e.got_sha256 = got.copy()
        return e^

    @staticmethod
    def missing(file: FileId, path: String, inside: String) -> Self:
        var e = Self(Self.MISSING)
        e.file = file.copy()
        e.path = path.copy()
        e.inside = inside.copy()
        return e^

    @staticmethod
    def not_a_file(file: FileId, path: String, inside: String) -> Self:
        var e = Self(Self.NOT_A_FILE)
        e.file = file.copy()
        e.path = path.copy()
        e.inside = inside.copy()
        return e^

    @staticmethod
    def unreadable(file: FileId, inside: String, why: String) -> Self:
        var e = Self(Self.UNREADABLE)
        e.file = file.copy()
        e.inside = inside.copy()
        e.why = why.copy()
        return e^

    @staticmethod
    def not_removed(refusal: FetchError, dir: String, var io: IoError) -> Self:
        var e = Self(Self.NOT_REMOVED)
        e.why = String(refusal)
        e.path = dir.copy()
        e.io = io^
        return e^

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.DIR_EXISTS:
            writer.write(self.path, " already exists: fetch writes a new directory")
        elif self.kind == Self.IO:
            writer.write(self.path, ": ", self.io)
        elif self.kind == Self.DOWNLOAD:
            writer.write(self.url, ": ", self.why)
        elif self.kind == Self.TOO_LARGE:
            writer.write(self.url, ": more than ", self.cap, " bytes")
        elif self.kind == Self.ATTESTATION:
            writer.write(self.asset, ": ", self.attest)
        elif self.kind == Self.NETBOOT:
            writer.write("netboot.json: ", self.netboot)
        elif self.kind == Self.SIZE:
            writer.write(self.file, ": ", self.got, ", but netboot.json pins ", self.expected_bytes, " bytes")
        elif self.kind == Self.DIGEST:
            writer.write(self.file, ": SHA-256 ", self.got_sha256, ", but netboot.json pins ", self.expected_sha256)
        elif self.kind == Self.MISSING:
            writer.write(self.file, ": ", self.path, " is not in ", self.inside)
        elif self.kind == Self.NOT_A_FILE:
            writer.write(self.file, ": ", self.path, " in ", self.inside, " is not a regular file")
        elif self.kind == Self.UNREADABLE:
            writer.write(self.file, ": ", self.inside, " cannot be read: ", self.why)
        else:
            writer.write(self.why, "; and ", self.path, " could not be removed: ", self.io)


struct FdSink(ByteSink, Movable):
    """A new file open for writing: a `ByteSink` over its descriptor."""

    var fd: OwnedFd
    var path: String

    def __init__(out self, var fd: OwnedFd, path: String):
        self.fd = fd^
        self.path = path.copy()

    def write_all(mut self, data: List[UInt8]) raises IoError:
        _write_all(self.fd, Span(data), self.path)

    def flush(mut self) raises IoError:
        pass

    def sync_all(self) raises IoError:
        """Flushes the file to disk: `File::sync_all`."""
        _fsync(self.fd)


def discard(dir: String, refusal: FetchError) -> FetchError:
    """`refusal`, once `dir` is removed; `FetchError.NOT_REMOVED` when it cannot be."""
    try:
        remove_dir_all(dir)
        return refusal.copy()
    except e:
        return FetchError.not_removed(refusal, dir, e^)


def asset_url(release: String, asset: String) -> String:
    """The URL of the release asset `asset`."""
    var end = release.byte_length()
    var bytes = release.as_bytes()
    while end > 0 and bytes[end - 1] == UInt8(ord("/")):
        end -= 1
    return String(release[byte=:end]) + "/" + asset


def make_dir(path: String, mode: Int) raises IoError:
    """Makes the directory `path` with the mode `mode`, whatever the umask."""
    mkdir(path)
    chmod(path, mode)


def create(path: String) raises FetchError -> FdSink:
    """Makes the new file `path`, mode 0644 whatever the umask, never through a link."""
    try:
        return FdSink(create_new(path, 0o644), path)
    except e:
        raise FetchError.at_path(path, e^)


def download_failure(url: String, path: String, error: DownloadError) -> FetchError:
    """The refusal of a download of `url` into `path` that did not deliver its body within its cap."""
    if error.kind == DownloadError.BODY:
        if error.body.kind == CopyError.WRITE:
            return FetchError.at_path(path, error.body.io.copy())
        if error.body.kind == CopyError.TOO_LARGE:
            return FetchError.too_large(url, error.body.cap)
        return FetchError.download_failed(url, "reading the body failed: " + String(error.body.io))
    return FetchError.download_failed(url, String(error))


def _unreadable(id: FileId, inside: String, why: String) -> FetchError:
    return FetchError.unreadable(id, inside, why)


def iso_failure(id: FileId, path: String, iso_name: String, error: IsoError) -> FetchError:
    """The refusal of `id`, whose `path` could not be found in the ISO `iso_name`."""
    if error.kind == IsoError.NOT_FOUND:
        return FetchError.missing(id, path, iso_name)
    if error.kind == IsoError.NOT_A_FILE:
        return FetchError.not_a_file(id, path, iso_name)
    return _unreadable(id, iso_name, String(error))


def copy_failure(id: FileId, pin: Pin, inside: String, path: String, error: CopyError) -> FetchError:
    """The refusal of `id`, pinned by `pin`, whose copy out of `inside` into `path` failed."""
    if error.kind == CopyError.TOO_LARGE:
        return FetchError.size(id, pin.bytes, Taken.more(error.cap))
    if error.kind == CopyError.READ:
        return _unreadable(id, inside, String(error.io))
    return FetchError.at_path(path, error.io.copy())


def deb_failure(id: FileId, file: InDeb, path: String, error: DebError) -> FetchError:
    """The refusal of `id`, the file `file` of a deb, being copied to `path`."""
    if error.kind == DebError.NOT_FOUND:
        return FetchError.missing(id, file.deb_path, file.iso_path)
    if error.kind == DebError.NOT_A_FILE:
        return FetchError.not_a_file(id, file.deb_path, file.iso_path)
    if error.kind == DebError.COPY:
        return copy_failure(id, file.pin, file.iso_path, path, error.inner)
    return _unreadable(id, file.iso_path, error.text)


def held(id: FileId, pin: Pin, measured: Measured) raises FetchError -> SealedFile:
    """`measured` as the sealed file `id`, when it is its pin's size and SHA-256."""
    if measured.bytes != pin.bytes:
        raise FetchError.size(id, pin.bytes, Taken.exactly(measured.bytes))
    if measured.sha256 != pin.sha256:
        raise FetchError.digest(id, pin.sha256, measured.sha256)
    return SealedFile(measured.bytes, pin.name, measured.sha256)


struct Over(Copyable, Movable):
    """What a body past its cap is: `TOO_LARGE` of a URL, or, for an ISO, `SIZE` of its pin."""

    var url: String
    var by_pin: Bool
    var file: FileId
    var expected: UInt64

    def __init__(out self, url: String, by_pin: Bool, file: FileId, expected: UInt64):
        self.url = url.copy()
        self.by_pin = by_pin
        self.file = file.copy()
        self.expected = expected

    @staticmethod
    def large(url: String) -> Self:
        return Self(url, False, FileId(BootPlatform.LINUX_X86_64, Part(Part.ISO), ""), 0)

    @staticmethod
    def pinned(file: FileId, expected: UInt64) -> Self:
        return Self(String(), True, file, expected)

    def refusal(self, cap: UInt64) -> FetchError:
        if self.by_pin:
            return FetchError.size(self.file, self.expected, Taken.more(cap))
        return FetchError.too_large(self.url, cap)


struct _Fetcher[T: Transport, V: Verifier, C: StepClock](Movable):
    """The steps of one fetch, over its ports and request."""

    var transport: Self.T
    var verifier: Self.V
    var clock: Self.C
    var request: Request
    var work: String

    def __init__(out self, var transport: Self.T, var verifier: Self.V, var clock: Self.C, var request: Request, work: String):
        self.transport = transport^
        self.verifier = verifier^
        self.clock = clock^
        self.request = request^
        self.work = work.copy()

    def save(self, url: String, path: String, cap: UInt64, over: Over) raises FetchError -> Measured:
        """Downloads `url` into the new file `path`, at most `cap` bytes; a body over the cap is `over`'s refusal."""
        var file = create(path)
        var measured: Measured
        try:
            measured = download(self.transport, url, self.request.timeouts, cap, file)
        except e:
            if e.kind == DownloadError.BODY and e.body.kind == CopyError.TOO_LARGE:
                raise over.refusal(e.body.cap)
            raise download_failure(url, path, e)
        try:
            file.sync_all()
        except e:
            raise FetchError.at_path(path, e^)
        return measured^

    def attested(self, asset: String, url: String, path: String, measured: Measured) raises FetchError -> Attested:
        """Checks that the asset `asset`, downloaded from `url` to `path`, is attested: its bundle is downloaded from `url` with
        `.sigstore.json` appended, and checked (`attest`)."""
        var bundle_url = url + String(BUNDLE_SUFFIX)
        var bundle_path = join(self.work, asset + String(BUNDLE_SUFFIX))
        _ = self.save(bundle_url, bundle_path, MAX_BUNDLE_BYTES, Over.large(bundle_url))
        var bundle: List[UInt8]
        try:
            bundle = read_file(bundle_path)
        except e:
            raise FetchError.at_path(bundle_path, e^)
        var checker = Checker(
            self.verifier.copy(),
            self.clock.copy(),
            self.request.signers.copy(),
            self.request.attestation_timeout_secs,
        )
        try:
            return attest(checker, path, measured.sha256, bundle_path, bundle)
        except why:
            raise FetchError.attestation(asset, why^)

    def deb(self, platform: BootPlatform, version: String) raises FetchError -> SealedDeb:
        """Step 3 for `platform`: the deb of `version`, downloaded and attested."""
        var arch = platform.deb_arch()
        var asset = "hostkeeper_" + version + "_" + arch + ".deb"
        var name = String(DEB_DIR) + "/hostkeeper_" + arch + ".deb"
        var url = asset_url(self.request.release, asset)
        var path = join(self.request.dir, name)
        var measured = self.save(url, path, self.request.max_deb_bytes, Over.large(url))
        var attested = self.attested(asset, url, path, measured)
        return SealedDeb(measured.bytes, attested.commit.as_str(), name, measured.sha256, attested.source_ref.as_str())

    def boot_set(self, platform: BootPlatform, set: BootSet, var deb: SealedDeb) raises FetchError -> SealedSet:
        """Step 4 for `platform`: the ISO, then the four files taken out of it."""
        ref pin = set.iso.pin
        var id = FileId(platform, Part(Part.ISO), pin.name)
        var path = join(self.request.dir, pin.name)
        var measured = self.save(set.iso.url, path, pin.bytes, Over.pinned(id, pin.bytes))
        var iso_file = held(id, pin, measured)
        var fd: OwnedFd
        try:
            fd = open_nofollow(path, False)
        except e:
            raise FetchError.at_path(path, e^)
        var iso: Iso
        try:
            iso = Iso.open(fd^)
        except e:
            raise FetchError.unreadable(id, pin.name, String(e))
        # The fields of the sealed set are made in the order of their names, as the Rust struct literal does.
        var grub = copy_from_deb(self.request.dir, platform, iso, pin.name, Part(Part.GRUB), set.grub)
        var initrd = copy_from_iso(self.request.dir, platform, iso, pin.name, Part(Part.INITRD), set.initrd)
        var kernel = copy_from_iso(self.request.dir, platform, iso, pin.name, Part(Part.KERNEL), set.kernel)
        var shim = copy_from_deb(self.request.dir, platform, iso, pin.name, Part(Part.SHIM), set.shim)
        return SealedSet(deb^, grub^, initrd^, iso_file^, kernel^, shim^)


def _file_id(platform: BootPlatform, part: Part, pin: Pin) -> FileId:
    return FileId(platform, part.copy(), pin.name)


def copy_from_iso(
    dir: String, platform: BootPlatform, iso: Iso, iso_name: String, part: Part, file: InIso
) raises FetchError -> SealedFile:
    """The file `file` of the ISO, copied to its served name and held to its pin."""
    var id = _file_id(platform, part, file.pin)
    var reader: ExtentReader
    try:
        reader = iso.reader(iso.find(file.iso_path))
    except e:
        raise iso_failure(id, file.iso_path, iso_name, e^)
    var path = join(dir, file.pin.name)
    var out = create(path)
    var measured: Measured
    try:
        measured = copy(reader, out, file.pin.bytes)
    except e:
        raise copy_failure(id, file.pin, iso_name, path, e^)
    try:
        out.sync_all()
    except e:
        raise FetchError.at_path(path, e^)
    return held(id, file.pin, measured)


def copy_from_deb(
    dir: String, platform: BootPlatform, iso: Iso, iso_name: String, part: Part, file: InDeb
) raises FetchError -> SealedFile:
    """The file `file` of a deb of the ISO's pool, copied to its served name and held to its pin."""
    var id = _file_id(platform, part, file.pin)
    var reader: ExtentReader
    try:
        reader = iso.reader(iso.find(file.iso_path))
    except e:
        raise iso_failure(id, file.iso_path, iso_name, e^)
    var path = join(dir, file.pin.name)
    var out = create(path)
    var measured: Measured
    try:
        measured = extract(reader, file.deb_path, out, file.pin.bytes)
    except e:
        raise deb_failure(id, file, path, e^)
    try:
        out.sync_all()
    except e:
        raise FetchError.at_path(path, e^)
    return held(id, file.pin, measured)


def _fill[
    T: Transport, V: Verifier, C: StepClock
](transport: T, verifier: V, clock: C, request: Request) raises FetchError -> Seal:
    """Steps 2 to 5, into the directory step 1 made."""
    var dir = request.dir.copy()
    var work = join(dir, VERIFY_DIR)
    var paths = List[String]()
    var modes = List[Int]()
    paths.append(work.copy())
    modes.append(0o700)
    paths.append(join(work, GH_HOME))
    modes.append(0o700)
    paths.append(join(dir, LOADER_DIR))
    modes.append(0o755)
    paths.append(join(dir, DEB_DIR))
    modes.append(0o755)
    for i in range(len(paths)):
        try:
            make_dir(paths[i], modes[i])
        except e:
            raise FetchError.at_path(paths[i], e^)
    var fetcher = _Fetcher[T, V, C](transport.copy(), verifier.copy(), clock.copy(), request.copy(), work)

    var netboot_url = asset_url(request.release, NETBOOT)
    var netboot_path = join(work, NETBOOT)
    var measured = fetcher.save(netboot_url, netboot_path, MAX_NETBOOT_BYTES, Over.large(netboot_url))
    var attested = fetcher.attested(NETBOOT, netboot_url, netboot_path, measured)
    var text: List[UInt8]
    try:
        text = read_file(netboot_path)
    except e:
        raise FetchError.at_path(netboot_path, e^)
    var netboot: Netboot
    try:
        netboot = Netboot.parse(Span(text), request.platforms)
    except invalid:
        raise FetchError.from_netboot(invalid^)
    var sealed_netboot = SealedNetboot(attested.commit.as_str(), measured.sha256, attested.source_ref.as_str())

    var debs = List[SealedDeb]()
    for i in range(len(netboot.platforms)):
        debs.append(fetcher.deb(netboot.platforms[i], netboot.version))
    var platforms = SealedPlatforms()
    for i in range(len(netboot.platforms)):
        var sealed = fetcher.boot_set(netboot.platforms[i], netboot.sets[i], debs[i].copy())
        platforms.insert(netboot.platforms[i].as_str(), sealed^)

    try:
        remove_dir_all(work)
    except e:
        raise FetchError.at_path(work, e^)
    var seal = Seal(sealed_netboot^, platforms^, SEAL_FORMAT, netboot.ubuntu, netboot.version)
    var seal_path = join(dir, SEAL_FILE)
    var file = create(seal_path)
    try:
        var json = seal.to_json()
        file.write_all(List[UInt8](json.as_bytes()))
        file.sync_all()
        fsync_dir(dir)
    except e:
        raise FetchError.at_path(seal_path, e^)
    return seal^


def fetch[
    T: Transport, V: Verifier, C: StepClock
](transport: T, verifier: V, clock: C, request: Request) raises FetchError -> Seal:
    """Runs the fetch `request` describes (see the module's steps) and returns the seal it wrote."""
    try:
        make_dir(request.dir, 0o755)
    except e:
        if e.kind == IoError.ALREADY_EXISTS:
            raise FetchError.dir_exists(request.dir)
        raise FetchError.at_path(request.dir, e^)
    try:
        return _fill(transport, verifier, clock, request)
    except refusal:
        raise discard(request.dir, refusal)
