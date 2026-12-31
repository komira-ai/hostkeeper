# =============================================================================
# seal.mojo -- the seal: the last file the fetch writes, `seal.json` in the fetched directory. The port of
# crates/hostkeeper-pxe/src/seal.rs. It names every file `serve` may serve from that directory, with the size and SHA-256
# measured as `fetch` wrote it, and what the attestations of `netboot.json` and of each deb confirmed. `serve` checks it at
# start (serve_sealed.mojo) and refuses to start on any difference, so a directory with no seal, or whose files differ from
# it, is never served.
#
#     {"netboot":{"commit":"<hex>","sha256":"<64 hex>","source_ref":"refs/heads/main"},
#      "platforms":{"linux-x86_64":{
#        "deb":{"bytes":N,"commit":"<hex>","name":"deb/hostkeeper_amd64.deb","sha256":"<64 hex>","source_ref":"refs/heads/main"},
#        "grub":{"bytes":N,"name":"hostkeeper/grubx64.efi","sha256":"<64 hex>"},
#        "initrd":{...},"iso":{...},"kernel":{...},"shim":{...}}},
#      "seal":1,"ubuntu":"26.04.1","version":"X.Y.Z"}
#
# It is one line of JSON, every object's keys sorted, and it changes additively only: `seal` is the format's number, 1, and
# is raised only by a change a reader of 1 cannot read. A reader takes a key it does not know as absent, so a key added
# later leaves this release able to read the seal.
#
# Rust's `BTreeMap<String, SealedSet>` is `SealedPlatforms`: the sets by their spelling, kept in byte order of it.
# =============================================================================

from json import JsonValue

from hostkeeper_steps._json import JsonShape, expect_object, parse as parse_json, req_object, req_string, req_u32, req_u64

from hostkeeper_pxe._json_edit import new_object, put

comptime SEAL_FILE = "seal.json"
"""The file name of the seal in the fetched directory."""

comptime SEAL_FORMAT: UInt32 = 1
"""The format number of `Seal.seal`."""


struct SealedFile(Copyable, Equatable, Movable, Writable):
    """One sealed file: its name in the directory (the name it is served as), its size and its SHA-256, as 64 lowercase hex
    digits."""

    var bytes: UInt64
    var name: String
    var sha256: String

    def __init__(out self, bytes: UInt64, name: String, sha256: String):
        self.bytes = bytes
        self.name = name.copy()
        self.sha256 = sha256.copy()

    @staticmethod
    def from_value(value: JsonValue) raises JsonShape -> Self:
        expect_object(value, "struct SealedFile")
        return Self(req_u64(value, "bytes"), req_string(value, "name"), req_string(value, "sha256"))

    def to_value(self) -> JsonValue:
        var obj = new_object()
        put(obj, "bytes", JsonValue.from_u64(self.bytes))
        put(obj, "name", JsonValue.from_string(self.name.copy()))
        put(obj, "sha256", JsonValue.from_string(self.sha256.copy()))
        return obj^

    def __eq__(self, other: Self) -> Bool:
        return self.bytes == other.bytes and self.name == other.name and self.sha256 == other.sha256

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("SealedFile { bytes: ", self.bytes, ", name: ", self.name, ", sha256: ", self.sha256, " }")


struct SealedNetboot(Copyable, Equatable, Movable, Writable):
    """`netboot.json`: its SHA-256 and its attestation. The file itself is not kept."""

    var commit: String
    var sha256: String
    var source_ref: String

    def __init__(out self, commit: String, sha256: String, source_ref: String):
        self.commit = commit.copy()
        self.sha256 = sha256.copy()
        self.source_ref = source_ref.copy()

    @staticmethod
    def from_value(value: JsonValue) raises JsonShape -> Self:
        expect_object(value, "struct SealedNetboot")
        return Self(req_string(value, "commit"), req_string(value, "sha256"), req_string(value, "source_ref"))

    def to_value(self) -> JsonValue:
        var obj = new_object()
        put(obj, "commit", JsonValue.from_string(self.commit.copy()))
        put(obj, "sha256", JsonValue.from_string(self.sha256.copy()))
        put(obj, "source_ref", JsonValue.from_string(self.source_ref.copy()))
        return obj^

    def __eq__(self, other: Self) -> Bool:
        return self.commit == other.commit and self.sha256 == other.sha256 and self.source_ref == other.source_ref

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "SealedNetboot { commit: ", self.commit, ", sha256: ", self.sha256, ", source_ref: ", self.source_ref, " }"
        )


struct SealedDeb(Copyable, Equatable, Movable, Writable):
    """The hostkeeper deb of a platform, and its attestation."""

    var bytes: UInt64
    var commit: String
    var name: String
    var sha256: String
    var source_ref: String

    def __init__(out self, bytes: UInt64, commit: String, name: String, sha256: String, source_ref: String):
        self.bytes = bytes
        self.commit = commit.copy()
        self.name = name.copy()
        self.sha256 = sha256.copy()
        self.source_ref = source_ref.copy()

    @staticmethod
    def from_value(value: JsonValue) raises JsonShape -> Self:
        expect_object(value, "struct SealedDeb")
        return Self(
            req_u64(value, "bytes"),
            req_string(value, "commit"),
            req_string(value, "name"),
            req_string(value, "sha256"),
            req_string(value, "source_ref"),
        )

    def to_value(self) -> JsonValue:
        var obj = new_object()
        put(obj, "bytes", JsonValue.from_u64(self.bytes))
        put(obj, "commit", JsonValue.from_string(self.commit.copy()))
        put(obj, "name", JsonValue.from_string(self.name.copy()))
        put(obj, "sha256", JsonValue.from_string(self.sha256.copy()))
        put(obj, "source_ref", JsonValue.from_string(self.source_ref.copy()))
        return obj^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.bytes == other.bytes
            and self.commit == other.commit
            and self.name == other.name
            and self.sha256 == other.sha256
            and self.source_ref == other.source_ref
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "SealedDeb { bytes: ", self.bytes, ", commit: ", self.commit, ", name: ", self.name, ", sha256: ",
            self.sha256, ", source_ref: ", self.source_ref, " }",
        )


struct SealedSet(Copyable, Equatable, Movable, Writable):
    """The files of one platform."""

    var deb: SealedDeb
    var grub: SealedFile
    var initrd: SealedFile
    var iso: SealedFile
    var kernel: SealedFile
    var shim: SealedFile

    def __init__(
        out self,
        var deb: SealedDeb,
        var grub: SealedFile,
        var initrd: SealedFile,
        var iso: SealedFile,
        var kernel: SealedFile,
        var shim: SealedFile,
    ):
        self.deb = deb^
        self.grub = grub^
        self.initrd = initrd^
        self.iso = iso^
        self.kernel = kernel^
        self.shim = shim^

    @staticmethod
    def from_value(value: JsonValue) raises JsonShape -> Self:
        expect_object(value, "struct SealedSet")
        return Self(
            SealedDeb.from_value(req_object(value, "deb", "struct SealedDeb")),
            SealedFile.from_value(req_object(value, "grub", "struct SealedFile")),
            SealedFile.from_value(req_object(value, "initrd", "struct SealedFile")),
            SealedFile.from_value(req_object(value, "iso", "struct SealedFile")),
            SealedFile.from_value(req_object(value, "kernel", "struct SealedFile")),
            SealedFile.from_value(req_object(value, "shim", "struct SealedFile")),
        )

    def to_value(self) -> JsonValue:
        var obj = new_object()
        put(obj, "deb", self.deb.to_value())
        put(obj, "grub", self.grub.to_value())
        put(obj, "initrd", self.initrd.to_value())
        put(obj, "iso", self.iso.to_value())
        put(obj, "kernel", self.kernel.to_value())
        put(obj, "shim", self.shim.to_value())
        return obj^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.deb == other.deb
            and self.grub == other.grub
            and self.initrd == other.initrd
            and self.iso == other.iso
            and self.kernel == other.kernel
            and self.shim == other.shim
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "SealedSet { deb: ", self.deb, ", grub: ", self.grub, ", initrd: ", self.initrd, ", iso: ", self.iso,
            ", kernel: ", self.kernel, ", shim: ", self.shim, " }",
        )


struct SealedPlatforms(Copyable, Equatable, Movable, Sized, Writable):
    """Each platform fetched, by its spelling, in byte order of the spellings: the Rust `BTreeMap<String, SealedSet>`."""

    var keys: List[String]
    var sets: List[SealedSet]

    def __init__(out self):
        self.keys = List[String]()
        self.sets = List[SealedSet]()

    def __len__(self) -> Int:
        return len(self.keys)

    def index(self, key: String) -> Int:
        """The place of `key`, -1 when there is no set under it."""
        for i in range(len(self.keys)):
            if self.keys[i] == key:
                return i
        return -1

    def insert(mut self, key: String, var set: SealedSet):
        """Puts `set` under `key`: it replaces the set that was there, else it goes in its place in byte order."""
        var at = self.index(key)
        if at >= 0:
            self.sets[at] = set^
            return
        var place = len(self.keys)
        for i in range(len(self.keys)):
            if key < self.keys[i]:
                place = i
                break
        self.keys.insert(place, key.copy())
        self.sets.insert(place, set^)

    def remove(mut self, key: String) -> Optional[SealedSet]:
        """Takes the set under `key` out; none when there was none."""
        var at = self.index(key)
        if at < 0:
            return None
        _ = self.keys.pop(at)
        return Optional[SealedSet](self.sets.pop(at))

    def clear(mut self):
        self.keys.clear()
        self.sets.clear()

    def __eq__(self, other: Self) -> Bool:
        if len(self.keys) != len(other.keys):
            return False
        for i in range(len(self.keys)):
            if self.keys[i] != other.keys[i] or self.sets[i] != other.sets[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("{")
        for i in range(len(self.keys)):
            if i > 0:
                writer.write(", ")
            writer.write(self.keys[i], ": ", self.sets[i])
        writer.write("}")


struct Seal(Copyable, Equatable, Movable, Writable):
    """The seal of a fetched directory. Its fields are in the order of their names, which is the order they are written in."""

    var netboot: SealedNetboot
    var platforms: SealedPlatforms
    """Each platform fetched, by its spelling."""
    var seal: UInt32
    """`SEAL_FORMAT`."""
    var ubuntu: String
    """The Ubuntu release of the ISOs, as `netboot.json` names it."""
    var version: String
    """The hostkeeper release, as `netboot.json` names it."""

    def __init__(
        out self,
        var netboot: SealedNetboot,
        var platforms: SealedPlatforms,
        seal: UInt32,
        ubuntu: String,
        version: String,
    ):
        self.netboot = netboot^
        self.platforms = platforms^
        self.seal = seal
        self.ubuntu = ubuntu.copy()
        self.version = version.copy()

    @staticmethod
    def parse(text: String) raises JsonShape -> Self:
        """The seal `text` holds: its JSON read as a derive reads it. A key it does not know is skipped; a key it needs that is
        absent, or of another type, is the error serde writes (`missing field `x``, `invalid type: ...`)."""
        var root = parse_json(text)
        expect_object(root, "struct Seal")
        var netboot = SealedNetboot.from_value(req_object(root, "netboot", "struct SealedNetboot"))
        var table = req_object(root, "platforms", "a map")
        var platforms = SealedPlatforms()
        for i in range(len(table.obj_keys)):
            platforms.insert(table.obj_keys[i], SealedSet.from_value(table.children[i]))
        var seal = req_u32(root, "seal")
        var ubuntu = req_string(root, "ubuntu")
        var version = req_string(root, "version")
        return Self(netboot^, platforms^, seal, ubuntu, version)

    def to_json(self) -> String:
        """The text of the seal: one line of JSON and a newline."""
        var obj = new_object()
        put(obj, "netboot", self.netboot.to_value())
        var table = new_object()
        for i in range(len(self.platforms.keys)):
            put(table, self.platforms.keys[i], self.platforms.sets[i].to_value())
        put(obj, "platforms", table^)
        put(obj, "seal", JsonValue.from_u64(UInt64(self.seal)))
        put(obj, "ubuntu", JsonValue.from_string(self.ubuntu.copy()))
        put(obj, "version", JsonValue.from_string(self.version.copy()))
        return obj.serialize() + "\n"

    def __eq__(self, other: Self) -> Bool:
        return (
            self.netboot == other.netboot
            and self.platforms == other.platforms
            and self.seal == other.seal
            and self.ubuntu == other.ubuntu
            and self.version == other.version
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "Seal { netboot: ", self.netboot, ", platforms: ", self.platforms, ", seal: ", self.seal, ", ubuntu: ",
            self.ubuntu, ", version: ", self.version, " }",
        )
