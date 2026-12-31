# =============================================================================
# registry.mojo -- the package digest of a release, and the registry of every version CI has set for a service.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/registry.rs: `Digest` (the SHA-256 of a package, 64 lowercase hex
# characters, written as its text), `IndexKey` (a platform as a release index spells it, written as that text),
# `IndexRecord` (the digest of a release index and the package digest it lists for each platform, written as an
# object, no unknown field), the untagged `Release` (one package digest, which is a JSON string, or an index record,
# which is a JSON object), and `Registry` (the versions CI has set for one service, each with its release, by
# version), whose `read` refuses a key that is no version.
#
# `IndexRecord.packages` is a `BTreeMap<IndexKey, Digest>`: here an `OrderedMap` keyed by the platform's spelling,
# which orders as `IndexKey` does (the platforms are ordered by spelling); use `package`, `put` and `platforms`.
#
# `Registry.record` and `oldest_droppable` (the cap `MAX_REGISTRY` and the eviction past it) are ported, with the trait
# `Keep` that the Rust closure `impl Fn(&Version) -> bool` is: a struct that says which versions may not be dropped.
# Not ported (service logic the store does not call): `Package` (what a host is ordered of a release). `index_platform`
# (the wire's platform as the index spells it) is ported.
# =============================================================================

from json import JsonValue
from hostkeeper_config.platform import Platform as IndexPlatform
from hostkeeper_config.platform import UnknownPlatform
from hostkeeper_wire.names import Platform
from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    deny_unknown,
    expect_object,
    field_names,
    invalid_type,
    json_string,
    member,
    required,
    struct_object,
)
from hostkeeper_coordinator_store.errors import RegistryError
from hostkeeper_coordinator_store.ordered import OrderedMap, key_less
from hostkeeper_coordinator_store.role_limits import object_keys

comptime MAX_REGISTRY: Int = 4096
"""`registry::MAX_REGISTRY`: the most versions the registry of one service holds (the cap is the service's to keep)."""

comptime UNTAGGED_RELEASE: StaticString = "data did not match any variant of untagged enum Release"
"""What serde says of a value that is neither a digest nor the record of an index."""


# =============================================================================
# Digest.
# =============================================================================


struct DigestError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The text is not a digest."""

    def __init__(out self):
        pass

    def __eq__(self, other: Self) -> Bool:
        return True

    def __ne__(self, other: Self) -> Bool:
        return False

    def write_to(self, mut writer: Some[Writer]):
        writer.write("a digest is 64 lowercase hex characters")


struct Digest(Copyable, Equatable, Movable, Writable):
    """The SHA-256 of a package, as 64 lowercase hex characters. Only `parse` and `from_json` make one; the
    keyword-only initializer is theirs alone (and this module's placeholder of a `Release` that holds no digest)."""

    var _text: String

    def __init__(out self, *, _checked: String):
        """For `parse` alone, with a text that keeps the rule."""
        self._text = _checked.copy()

    @staticmethod
    def parse(text: String) raises DigestError -> Self:
        """`text` as a digest, or `DigestError` when it is not 64 characters of `0-9a-f`."""
        var bytes = text.as_bytes()
        if len(bytes) != 64:
            raise DigestError()
        for i in range(64):
            var b = Int(bytes[i])
            if not ((b >= 48 and b <= 57) or (b >= 97 and b <= 102)):
                raise DigestError()
        return Self(_checked=text)

    @staticmethod
    def from_json(value: JsonValue) raises JsonError -> Self:
        """The digest a JSON string holds. Another value is refused as serde refuses a `String` (`invalid type ...,
        expected a string`), a string that is no digest with the `DigestError` text."""
        if not value.is_string():
            raise invalid_type(value, "a string")
        try:
            return Self.parse(value.text)
        except e:
            raise JsonError(String(e))

    def to_json(self) -> JsonValue:
        """The digest as a JSON string."""
        return json_string(self._text)

    def as_str(self) -> String:
        """The text."""
        return self._text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return self._text != other._text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._text)


# =============================================================================
# IndexKey, IndexRecord.
# =============================================================================


struct IndexKey(Copyable, Equatable, Movable, Writable):
    """A platform as a release index spells it (`linux-x86_64`, `linux-arm64`, `macos-arm64`): the key of
    `IndexRecord.packages`, written as that text."""

    var platform: IndexPlatform

    def __init__(out self, platform: IndexPlatform):
        self.platform = platform

    @staticmethod
    def parse(text: String) raises UnknownPlatform -> Self:
        """The key `text` spells, or the platform's `UnknownPlatform` refusal."""
        return Self(IndexPlatform.parse(text))

    @staticmethod
    def from_json(value: JsonValue) raises JsonError -> Self:
        """The key a JSON string spells: another value is refused as serde refuses a `String`, a string that spells no
        platform with the `UnknownPlatform` text."""
        if not value.is_string():
            raise invalid_type(value, "a string")
        try:
            return Self.parse(value.text)
        except e:
            raise JsonError(String(e))

    def as_str(self) -> String:
        """The spelling."""
        return self.platform.as_str()

    def to_json(self) -> JsonValue:
        """The key as a JSON string."""
        return json_string(self.platform.as_str())

    def __eq__(self, other: Self) -> Bool:
        return self.platform == other.platform

    def __ne__(self, other: Self) -> Bool:
        return self.platform != other.platform

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.platform.as_str())


def index_platform(platform: Platform) -> IndexPlatform:
    """The platform, in the index's spelling, that the wire's `platform` is (the Mac is `macos-arm64` here and
    `darwin-arm64` on the wire)."""
    if platform == Platform.LINUX_X86_64:
        return IndexPlatform.LINUX_X86_64
    if platform == Platform.LINUX_ARM64:
        return IndexPlatform.LINUX_ARM64
    return IndexPlatform.MACOS_ARM64


struct IndexRecord(Copyable, Equatable, Movable):
    """What the coordinator keeps of a release index it checked: the SHA-256 of the index, and the SHA-256 of the
    package it lists for each platform. Read as an object of exactly `digest` and `packages`."""

    var digest: Digest
    """The SHA-256 of the index's text."""
    var packages: OrderedMap[Digest]
    """The package digest of each platform the index lists, by the platform's spelling."""

    def __init__(out self, var digest: Digest):
        """A record of `digest` that lists no package."""
        self.digest = digest^
        self.packages = OrderedMap[Digest]()

    def __init__(out self, var digest: Digest, var packages: OrderedMap[Digest]):
        self.digest = digest^
        self.packages = packages^

    def put(mut self, key: IndexKey, var digest: Digest):
        """Lists `digest` as the package of `key`'s platform."""
        _ = self.packages.insert(key.as_str(), digest^)

    def package(self, key: IndexKey) -> Optional[Digest]:
        """The package digest the index lists for `key`'s platform, if it lists one."""
        return self.packages.get(key.as_str())

    def platforms(self) -> List[IndexKey]:
        """The platforms the index lists, in order."""
        var out = List[IndexKey]()
        var all = IndexPlatform.all()
        for i in range(len(all)):
            if self.packages.contains(all[i].as_str()):
                out.append(IndexKey(all[i]))
        return out^

    @staticmethod
    def from_json(value: JsonValue, strict: Bool) raises JsonError -> Self:
        """The record `value` holds: an object (or the array of its two fields), a member that is not one of
        `digest` and `packages` refused, each of the two required, every key of `packages` a platform's spelling and
        every value a digest."""
        var obj = struct_object(value, "struct IndexRecord", "digest packages", strict)
        deny_unknown(obj, field_names("digest packages"))
        var digest = Digest.from_json(required(obj, "digest", strict))
        var listed = required(obj, "packages", strict)
        expect_object(listed, "a map")
        var out = Self(digest^)
        var keys = object_keys(listed)
        for i in range(len(keys)):
            var key = IndexKey.from_json(json_string(keys[i]))
            var found = member(listed, keys[i], False)
            out.put(key^, Digest.from_json(found.take()))
        return out^

    def to_json(self) -> JsonValue:
        """The record as a JSON object: `digest`, then `packages` in key order."""
        var listed = ObjectWriter(True)
        for i in range(len(self.packages)):
            listed.put(self.packages.key_at(i), self.packages.value_at(i).to_json())
        var w = ObjectWriter(False)
        w.put("digest", self.digest.to_json())
        w.put("packages", listed^.build())
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return self.digest == other.digest and self.packages == other.packages

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


# =============================================================================
# Release, Registry.
# =============================================================================


struct Release(Copyable, Equatable, Movable):
    """What CI registered for a version: one package digest (`PACKAGE`, written as its text) or a release index's
    record (`INDEX`, written as an object). The field the kind does not use is a placeholder (an empty digest, a
    record of one), so equality is exact."""

    comptime PACKAGE: UInt8 = 0
    comptime INDEX: UInt8 = 1

    var kind: UInt8
    var digest: Digest
    """For `PACKAGE`: the package digest."""
    var index: IndexRecord
    """For `INDEX`: the record."""

    def __init__(out self, kind: UInt8, var digest: Digest, var index: IndexRecord):
        self.kind = kind
        self.digest = digest^
        self.index = index^

    @staticmethod
    def package(var digest: Digest) -> Self:
        """The release of one package digest."""
        return Self(Self.PACKAGE, digest^, IndexRecord(Digest(_checked=String())))

    @staticmethod
    def of_index(var record: IndexRecord) -> Self:
        """The release of a release index's record."""
        return Self(Self.INDEX, Digest(_checked=String()), record^)

    @staticmethod
    def from_json(value: JsonValue) raises JsonError -> Self:
        """The release `value` holds, as the untagged `Release` reads it from a parsed `serde_json::Value`: a digest
        string, else an index record, else ``data did not match any variant of untagged enum Release``."""
        try:
            return Self.package(Digest.from_json(value))
        except:
            pass
        try:
            return Self.of_index(IndexRecord.from_json(value, False))
        except:
            raise JsonError(String(UNTAGGED_RELEASE))

    def to_json(self) -> JsonValue:
        """The release as written: the digest's text, or the record's object."""
        if self.kind == Self.PACKAGE:
            return self.digest.to_json()
        return self.index.to_json()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.digest == other.digest and self.index == other.index

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


trait Keep:
    """Which versions may not be dropped past the registry's cap (the Rust `impl Fn(&Version) -> bool`: true keeps)."""

    def keeps(self, version: Version) -> Bool:
        ...


def _numbers_before(a: List[UInt64], b: List[UInt64]) -> Bool:
    """Whether the release numbers `a` sort before `b`, lexicographically."""
    var n = len(a)
    if len(b) < n:
        n = len(b)
    for i in range(n):
        if a[i] != b[i]:
            return a[i] < b[i]
    return len(a) < len(b)


def oldest_droppable[K: Keep](keys: List[String], version: Version, keep: K) -> Optional[Version]:
    """Of the versions `keys`, the oldest that is not `version` and that `keep` does not keep: the lowest release numbers,
    then the lowest text. None when every other one is kept. The registry and the releases drop a version past their cap
    by this rule. A key that is no version is passed over."""
    var found = Optional[Version]()
    for i in range(len(keys)):
        var candidate: Version
        try:
            candidate = Version.parse(keys[i])
        except:
            continue
        if candidate == version or keep.keeps(candidate):
            continue
        if not found:
            found = Optional[Version](candidate^)
            continue
        var best_numbers = found.value().release_numbers()
        var numbers = candidate.release_numbers()
        if _numbers_before(numbers, best_numbers) or (
            numbers == best_numbers and key_less(candidate.as_str(), found.value().as_str())
        ):
            found = Optional[Version](candidate^)
    return found^


struct Registry(Copyable, Equatable, Movable, Sized):
    """The versions CI has set for one service, each with its release, by version (a map written as an object)."""

    var _map: OrderedMap[Release]

    def __init__(out self):
        """No version."""
        self._map = OrderedMap[Release]()

    @staticmethod
    def read(value: JsonValue) raises RegistryError -> Self:
        """The registry in `value`, an object of versions to releases: ``digests: invalid type: ..., expected a map``
        for another value, `digests: <serde's text>` for a value that is neither a digest nor the record of an index,
        and, once all are read, the first key (in key order) that `Version.parse` refuses as `RegistryError.VERSION`."""
        if not value.is_object():
            raise RegistryError.malformed(invalid_type(value, "a map").text)
        var out = Self()
        var keys = object_keys(value)
        for i in range(len(keys)):
            try:
                var found = member(value, keys[i], False)
                _ = out._map.insert(keys[i], Release.from_json(found.take()))
            except e:
                raise RegistryError.malformed(e.text)
        for i in range(len(out._map)):
            var key = out._map.key_at(i)
            try:
                _ = Version.parse(key)
            except:
                raise RegistryError.version(key)
        return out^

    def get(self, version: Version) -> Optional[Release]:
        """The release CI set with `version`, if it set one."""
        return self._map.get(version.as_str())

    def record[K: Keep](mut self, version: Version, var release: Release, keep: K):
        """Records `release` for `version`. Past `MAX_REGISTRY` versions, the oldest one that `keep` does not keep is
        dropped; when `keep` keeps every one, none is dropped and the registry holds more than the cap."""
        _ = self._map.insert(version.as_str(), release^)
        while len(self._map) > MAX_REGISTRY:
            var oldest = oldest_droppable(self._map.keys(), version, keep)
            if not oldest:
                return
            _ = self._map.remove(oldest.value().as_str())

    def __len__(self) -> Int:
        """How many versions it holds."""
        return len(self._map)

    def is_empty(self) -> Bool:
        """Whether it holds none."""
        return self._map.is_empty()

    def versions(self) -> List[String]:
        """The versions it holds, in key order."""
        return self._map.keys()

    def release_at(self, i: Int) -> Release:
        """A copy of the release of the `i`-th version, in key order; `i` is below the length."""
        return self._map.value_at(i)

    def to_json(self) -> JsonValue:
        """The registry as a JSON object of versions to releases, in key order."""
        var w = ObjectWriter(True)
        for i in range(len(self._map)):
            w.put(self._map.key_at(i), self._map.value_at(i).to_json())
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return self._map == other._map

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
