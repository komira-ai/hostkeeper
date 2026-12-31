# =============================================================================
# netboot.mojo -- `netboot.json`, the release asset of the boot sets (`cargo xtask release netboot`,
# docs/design/network-install.md section 5), read for the platforms a fetch asks for. The port of
# crates/hostkeeper-pxe/src/netboot.rs.
#
#     {"platforms":{"linux-x86_64":{
#        "grub":{"bytes":N,"deb_path":"usr/lib/...","iso_path":"pool/...deb","name":"hostkeeper/grubx64.efi","sha256":"<64 hex>"},
#        "initrd":{"bytes":N,"iso_path":"casper/initrd","name":"initrd-linux-x86_64","sha256":"<64 hex>"},
#        "iso":{"bytes":N,"name":"<file name>.iso","sha256":"<64 hex>","sums":"https://...","url":"https://..."},
#        "kernel":{"bytes":N,"iso_path":"casper/vmlinuz","name":"vmlinuz-linux-x86_64","sha256":"<64 hex>"},
#        "shim":{"bytes":N,"deb_path":"usr/lib/...","iso_path":"pool/...deb","name":"hostkeeper/shimx64.efi","sha256":"<64 hex>"}},
#       "linux-arm64":{...}},
#      "ubuntu":"26.04.1","version":"X.Y.Z"}
#
# The asset changes additively only, so a field this reader does not know is ignored, and so is the boot set of a platform not
# asked for. What it reads must be of its form, or the asset is refused naming the first problem: the version `X.Y.Z` (it
# names the release's debs); for each platform asked for, its boot set; for each of its five files a size above 0 and a
# SHA-256 of 64 lowercase hex digits; the ISO's `url` an `https://` URL and its name one file name ending in `.iso`; the
# other four files served by the names the design fixes (`hostkeeper/shim<efi>.efi`, `hostkeeper/grub<efi>.efi`,
# `vmlinuz-<platform>`, `initrd-<platform>`), and the paths they are taken from relative, with no empty, `.` or `..` part.
#
# The asset is read only after its attestation is checked: what it says is then the release's.
#
# Deviations from the Rust: serde's derive is `hostkeeper_steps._json`'s readers (the same `missing field` and
# `invalid type` texts, the fields read in the order the Rust structs declare them: `iso`, `shim`, `grub`, `kernel`,
# `initrd`; each file's own path or URL first, then `name`, `bytes`, `sha256`); a text that is not JSON gives komira's parse
# message after `is not the boot-set asset: ` where Rust gives serde_json's. Rust's `BTreeMap<BootPlatform, BootSet>` is the
# two parallel lists `platforms` and `sets`, in the order of `BootPlatform`.
# =============================================================================

from json import JsonValue

from hostkeeper_config import debug_str
from hostkeeper_steps._json import (
    JsonShape,
    expect_object,
    parse as parse_json,
    req_object,
    req_string,
    req_u64,
)
from hostkeeper_steps._text import is_utf8

from hostkeeper_pxe._json_edit import member
from hostkeeper_pxe._text import has_byte, is_ascii_graphic, is_digit, is_lower_hex, split
from hostkeeper_pxe.platform import BootPlatform


struct Pin(Copyable, Equatable, Movable, Writable):
    """A file's pin: the name it is served as, its size and its SHA-256."""

    var name: String
    var bytes: UInt64
    var sha256: String
    """64 lowercase hex digits."""

    def __init__(out self, name: String, bytes: UInt64, sha256: String):
        self.name = name.copy()
        self.bytes = bytes
        self.sha256 = sha256.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.bytes == other.bytes and self.sha256 == other.sha256

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Pin { name: ", debug_str(self.name), ", bytes: ", self.bytes, ", sha256: ", debug_str(self.sha256), " }")


struct InIso(Copyable, Equatable, Movable, Writable):
    """A file taken out of the ISO: its path there, and its pin."""

    var iso_path: String
    var pin: Pin

    def __init__(out self, iso_path: String, var pin: Pin):
        self.iso_path = iso_path.copy()
        self.pin = pin^

    def __eq__(self, other: Self) -> Bool:
        return self.iso_path == other.iso_path and self.pin == other.pin

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("InIso { iso_path: ", debug_str(self.iso_path), ", pin: ", self.pin, " }")


struct InDeb(Copyable, Equatable, Movable, Writable):
    """A file taken out of a deb of the ISO's pool: the deb's path in the ISO, the file's path in the deb, and the file's
    pin."""

    var iso_path: String
    var deb_path: String
    var pin: Pin

    def __init__(out self, iso_path: String, deb_path: String, var pin: Pin):
        self.iso_path = iso_path.copy()
        self.deb_path = deb_path.copy()
        self.pin = pin^

    def __eq__(self, other: Self) -> Bool:
        return self.iso_path == other.iso_path and self.deb_path == other.deb_path and self.pin == other.pin

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "InDeb { iso_path: ", debug_str(self.iso_path), ", deb_path: ", debug_str(self.deb_path), ", pin: ",
            self.pin, " }",
        )


struct Iso(Copyable, Equatable, Movable, Writable):
    """The ISO: where it is downloaded from, and its pin."""

    var url: String
    var pin: Pin

    def __init__(out self, url: String, var pin: Pin):
        self.url = url.copy()
        self.pin = pin^

    def __eq__(self, other: Self) -> Bool:
        return self.url == other.url and self.pin == other.pin

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Iso { url: ", debug_str(self.url), ", pin: ", self.pin, " }")


struct BootSet(Copyable, Equatable, Movable, Writable):
    """The boot set of one platform."""

    var iso: Iso
    var shim: InDeb
    var grub: InDeb
    var kernel: InIso
    var initrd: InIso

    def __init__(out self, var iso: Iso, var shim: InDeb, var grub: InDeb, var kernel: InIso, var initrd: InIso):
        self.iso = iso^
        self.shim = shim^
        self.grub = grub^
        self.kernel = kernel^
        self.initrd = initrd^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.iso == other.iso
            and self.shim == other.shim
            and self.grub == other.grub
            and self.kernel == other.kernel
            and self.initrd == other.initrd
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "BootSet { iso: ", self.iso, ", shim: ", self.shim, ", grub: ", self.grub, ", kernel: ", self.kernel,
            ", initrd: ", self.initrd, " }",
        )


struct NetbootInvalid(Copyable, Equatable, Movable, Writable):
    """Why `netboot.json` is refused: the first problem, naming the key."""

    var text: String

    def __init__(out self, text: String):
        self.text = text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


struct Netboot(Copyable, Movable):
    """What a fetch reads of `netboot.json`."""

    var version: String
    """The release, `X.Y.Z`."""
    var ubuntu: String
    """The Ubuntu release of the ISOs."""
    var platforms: List[BootPlatform]
    """The platforms asked for, in the order of `BootPlatform`."""
    var sets: List[BootSet]
    """The boot set of each platform asked for, in the order of `platforms`."""

    def __init__(out self, version: String, ubuntu: String, var platforms: List[BootPlatform], var sets: List[BootSet]):
        self.version = version.copy()
        self.ubuntu = ubuntu.copy()
        self.platforms = platforms^
        self.sets = sets^

    def set(self, platform: BootPlatform) -> Optional[BootSet]:
        """The boot set of `platform`, none when it was not asked for."""
        for i in range(len(self.platforms)):
            if self.platforms[i] == platform:
                return Optional[BootSet](self.sets[i].copy())
        return None

    @staticmethod
    def parse(bytes: Span[UInt8, _], platforms: List[BootPlatform]) raises NetbootInvalid -> Netboot:
        """Reads `bytes` for the boot sets of `platforms`."""
        if not is_utf8(bytes):
            raise NetbootInvalid("is not the boot-set asset: stream did not contain valid UTF-8")
        var root: JsonValue
        var version: String
        var ubuntu: String
        var table: JsonValue
        try:
            root = parse_json(String(unsafe_from_utf8=bytes))
            expect_object(root, "struct AssetText")
            version = req_string(root, "version")
            ubuntu = req_string(root, "ubuntu")
            table = req_object(root, "platforms", "a map")
        except e:
            raise NetbootInvalid("is not the boot-set asset: " + String(e))
        if not _is_version(version):
            raise NetbootInvalid("version " + debug_str(version) + " is not X.Y.Z")
        var asked = List[BootPlatform]()
        for platform in BootPlatform.all():
            for wanted in platforms:
                if wanted == platform:
                    asked.append(platform)
                    break
        var sets = List[BootSet]()
        for platform in asked:
            var text = member(table, platform.as_str())
            if not text:
                raise NetbootInvalid("has no boot set for " + platform.as_str())
            sets.append(_boot_set(platform, text.value()))
        return Netboot(version, ubuntu, asked^, sets^)


def is_safe_path(path: String) -> Bool:
    """Whether `path` is relative, printable, and has no empty, `.` or `..` part."""
    var bytes = path.as_bytes()
    if len(bytes) == 0:
        return False
    for i in range(len(bytes)):
        if not is_ascii_graphic(Int(bytes[i])):
            return False
    for part in split(path, ord("/")):
        if part == "" or part == "." or part == "..":
            return False
    return True


def _is_version(text: String) -> Bool:
    """Whether `text` is `X.Y.Z`, three runs of decimal digits."""
    var parts = split(text, ord("."))
    if len(parts) != 3:
        return False
    for part in parts:
        var bytes = part.as_bytes()
        if len(bytes) == 0:
            return False
        for i in range(len(bytes)):
            if not is_digit(Int(bytes[i])):
                return False
    return True


def _is_sha256(text: String) -> Bool:
    """Whether `text` is 64 lowercase hex digits."""
    var bytes = text.as_bytes()
    if len(bytes) != 64:
        return False
    for i in range(64):
        if not is_lower_hex(Int(bytes[i])):
            return False
    return True


def _pin(value: JsonValue) raises JsonShape -> Pin:
    """The `name`, `bytes` and `sha256` of a file's object."""
    var name = req_string(value, "name")
    var bytes = req_u64(value, "bytes")
    var sha256 = req_string(value, "sha256")
    return Pin(name, bytes, sha256)


def _read_iso(value: JsonValue) raises JsonShape -> Iso:
    expect_object(value, "struct IsoText")
    var url = req_string(value, "url")
    return Iso(url, _pin(value))


def _read_in_iso(value: JsonValue) raises JsonShape -> InIso:
    expect_object(value, "struct InIsoText")
    var iso_path = req_string(value, "iso_path")
    return InIso(iso_path, _pin(value))


def _read_in_deb(value: JsonValue) raises JsonShape -> InDeb:
    expect_object(value, "struct DebText")
    var iso_path = req_string(value, "iso_path")
    var deb_path = req_string(value, "deb_path")
    return InDeb(iso_path, deb_path, _pin(value))


struct _SetText(Movable):
    """The five files of a boot set, as the asset spells them, before any value is checked."""

    var iso: Iso
    var shim: InDeb
    var grub: InDeb
    var kernel: InIso
    var initrd: InIso

    def __init__(out self, var iso: Iso, var shim: InDeb, var grub: InDeb, var kernel: InIso, var initrd: InIso):
        self.iso = iso^
        self.shim = shim^
        self.grub = grub^
        self.kernel = kernel^
        self.initrd = initrd^


def _read_set(value: JsonValue) raises JsonShape -> _SetText:
    expect_object(value, "struct SetText")
    var iso = _read_iso(req_object(value, "iso", "struct IsoText"))
    var shim = _read_in_deb(req_object(value, "shim", "struct DebText"))
    var grub = _read_in_deb(req_object(value, "grub", "struct DebText"))
    var kernel = _read_in_iso(req_object(value, "kernel", "struct InIsoText"))
    var initrd = _read_in_iso(req_object(value, "initrd", "struct InIsoText"))
    return _SetText(iso^, shim^, grub^, kernel^, initrd^)


def _boot_set(platform: BootPlatform, value: JsonValue) raises NetbootInvalid -> BootSet:
    """The boot set of `platform`, every value checked."""
    var set: _SetText
    try:
        set = _read_set(value)
    except e:
        raise NetbootInvalid(platform.as_str() + ": " + String(e))
    var efi = platform.efi_arch()
    var name = platform.as_str()
    var url = set.iso.url.copy()
    var url_bytes = url.as_bytes()
    var graphic = True
    for i in range(len(url_bytes)):
        if not is_ascii_graphic(Int(url_bytes[i])):
            graphic = False
    if not (url.startswith("https://") and graphic):
        raise NetbootInvalid(name + " iso: url " + debug_str(url) + " is not an https:// URL")
    var iso_name = set.iso.pin.name.copy()
    if not (is_safe_path(iso_name) and not has_byte(iso_name, ord("/")) and iso_name.endswith(".iso")):
        raise NetbootInvalid(name + " iso: name " + debug_str(iso_name) + " is not one file name ending in .iso")
    var parts = List[String]()
    var pins = List[Pin]()
    var served = List[String]()
    parts.append("iso")
    pins.append(set.iso.pin.copy())
    served.append(String())
    parts.append("shim")
    pins.append(set.shim.pin.copy())
    served.append("hostkeeper/shim" + efi + ".efi")
    parts.append("grub")
    pins.append(set.grub.pin.copy())
    served.append("hostkeeper/grub" + efi + ".efi")
    parts.append("kernel")
    pins.append(set.kernel.pin.copy())
    served.append("vmlinuz-" + name)
    parts.append("initrd")
    pins.append(set.initrd.pin.copy())
    served.append("initrd-" + name)
    for i in range(len(parts)):
        var part = parts[i]
        if pins[i].bytes == 0:
            raise NetbootInvalid(name + " " + part + ": bytes is 0")
        if not _is_sha256(pins[i].sha256):
            raise NetbootInvalid(
                name + " " + part + ": sha256 " + debug_str(pins[i].sha256) + " is not 64 lowercase hex digits"
            )
        # The ISO is the one file whose served name is not fixed (its own name was checked above).
        if i > 0 and served[i] != pins[i].name:
            raise NetbootInvalid(
                name + " " + part + ": name " + debug_str(pins[i].name) + " is not " + debug_str(served[i])
            )
    var keys = List[String]()
    var paths = List[String]()
    keys.append("shim iso_path")
    paths.append(set.shim.iso_path.copy())
    keys.append("shim deb_path")
    paths.append(set.shim.deb_path.copy())
    keys.append("grub iso_path")
    paths.append(set.grub.iso_path.copy())
    keys.append("grub deb_path")
    paths.append(set.grub.deb_path.copy())
    keys.append("kernel iso_path")
    paths.append(set.kernel.iso_path.copy())
    keys.append("initrd iso_path")
    paths.append(set.initrd.iso_path.copy())
    for i in range(len(keys)):
        if not is_safe_path(paths[i]):
            raise NetbootInvalid(
                name + " " + keys[i] + " " + debug_str(paths[i])
                + " is not a relative path without empty, . or .. parts"
            )
    return BootSet(set.iso.copy(), set.shim.copy(), set.grub.copy(), set.kernel.copy(), set.initrd.copy())
