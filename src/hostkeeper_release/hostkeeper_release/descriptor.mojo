# =============================================================================
# descriptor.mojo -- the descriptor of a package repository.
# =============================================================================
#
# The port of crates/hostkeeper-release/src/descriptor.rs: the small file
# `<base>/hostkeeper-repository.json` through which one URL says what a
# repository serves. It names the channels (apt suites, rpm directories, pointer
# names), the keyring that signs the apt repository and its fingerprints, and the
# formats the repository holds: an `apt` repository (required in version 1), an
# `rpm` one (listed for display), and `macos-pkg` installers with the platforms
# they are built for and the directory of each package's installers.
#
# Version 1 is additive: a reader ignores every key it does not know, at any
# level, and refuses a `version` higher than its own. `check_descriptor` is pure:
# bytes in, the first rule broken or the parsed `Descriptor` out. As serde_json's
# `Value` does, an object's members are read in sorted key order and the last of
# two members of one name wins.
# =============================================================================

from hostkeeper_config.debug_text import debug_str
from hostkeeper_config.platform import Platform
from json import JsonValue, parse_json_bytes, parse_uint64_text

from hostkeeper_release.grammar import LocatorError, check_locator

comptime DESCRIPTOR_FILE = "hostkeeper-repository.json"
"""The path of the descriptor under a repository's base URL."""
comptime DESCRIPTOR_VERSION: UInt64 = 1
"""The version of the descriptor this build reads and writes."""
comptime MAX_DESCRIPTOR_BYTES: Int = 65536
"""The most bytes of a descriptor."""
comptime MAX_DESCRIPTION: Int = 200
"""The most bytes of a description."""
comptime MAX_PACKAGES: Int = 64
"""The most packages of the `macos-pkg` format."""
comptime MAX_ARCHITECTURES: Int = 16
"""The most architectures of a format."""
comptime FORMAT_APT = "apt"
"""The key of the apt format."""
comptime FORMAT_RPM = "rpm"
"""The key of the rpm format."""
comptime FORMAT_MACOS_PKG = "macos-pkg"
"""The key of the macOS installer format."""

# The registry's bounds (`registry.MAX_SUITES`, `MAX_COMPONENTS`, `MAX_FINGERPRINTS`), which the registry module takes
# from here because it imports this module.
comptime _REGISTRY_MAX_SUITES: Int = 8
comptime _REGISTRY_MAX_COMPONENTS: Int = 16
comptime _REGISTRY_MAX_FINGERPRINTS: Int = 8

# The rules of a text of a list, by which character set it keeps.
comptime _LOWER_31: Int = 0
comptime _COMPONENT: Int = 1
comptime _FINGERPRINT: Int = 2
comptime _ARCHITECTURE: Int = 3
comptime _MAC_PLATFORM: Int = 4


@fieldwise_init
struct Apt(Copyable, Equatable, Movable):
    """The apt format: a standard apt repository, one suite per channel."""

    var path: String
    """Where it is under the base, a locator."""
    var components: List[String]
    """The components of every suite."""
    var architectures: List[String]
    """The architectures it holds (`amd64`, `arm64`), for display; empty means both Linux ones."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.path == other.path
            and self.components == other.components
            and self.architectures == other.architectures
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Rpm(Copyable, Equatable, Movable):
    """The rpm format, listed for display: hostkeeper installs no rpm yet."""

    var path: String
    """Where it is under the base, a locator."""
    var architectures: List[String]
    """The architectures it holds."""

    def __eq__(self, other: Self) -> Bool:
        return self.path == other.path and self.architectures == other.architectures

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct MacosPkg(Copyable, Equatable, Movable):
    """The macOS installer format: `<path>/<dir>/<version>/<package>-<version>-<platform>.pkg`."""

    var path: String
    """Where it is under the base, a locator."""
    var platforms: List[String]
    """The platforms the installers are built for, each a hostkeeper platform of the Mac."""
    var packages: Dict[String, String]
    """The directory of the installers of the packages whose directory is not their own name, by package; the keys
    are inserted in sorted order."""

    def dir(self, package: String) -> String:
        """The directory of `package`'s installers under `path`: the one the descriptor maps it to, else the
        package's own name."""
        if package in self.packages:
            try:
                return self.packages[package]
            except:
                pass
        return package

    def __eq__(self, other: Self) -> Bool:
        if (
            self.path != other.path
            or self.platforms != other.platforms
            or len(self.packages) != len(other.packages)
        ):
            return False
        for item in self.packages.items():
            if item.key not in other.packages:
                return False
            try:
                if other.packages[item.key] != item.value:
                    return False
            except:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Descriptor(Copyable, Equatable, Movable):
    """A parsed descriptor."""

    var name: String
    """The repository's own name for itself: a suggestion, the operator's name wins. Empty when the descriptor
    names none."""
    var description: String
    """A line of display text, at most `MAX_DESCRIPTION` bytes; may be empty."""
    var channels: List[String]
    """The channels: the apt suites, the rpm directories, the pointer names."""
    var keyring: String
    """The keyring, a locator under the base, the binary OpenPGP keyring apt reads."""
    var fingerprints: List[String]
    """The fingerprints the descriptor claims the keyring holds."""
    var apt: Apt
    """The apt format, required in version 1."""
    var rpm: Optional[Rpm]
    """The rpm format, when the repository has one."""
    var macos_pkg: Optional[MacosPkg]
    """The macOS installer format, when the repository has one."""

    def platforms(self) -> List[String]:
        """The platforms the repository serves, in a fixed order: the Linux ones the apt format's architectures
        name (both when it names none), then those of the macOS format."""
        var out = List[String]()
        var arches = self.apt.architectures.copy()
        var names = List[String]()
        names.append("amd64")
        names.append("arm64")
        var platforms = List[Platform]()
        platforms.append(Platform.LINUX_X86_64)
        platforms.append(Platform.LINUX_ARM64)
        for i in range(len(names)):
            if len(arches) == 0 or names[i] in arches:
                out.append(platforms[i].as_str())
        if self.macos_pkg:
            var mac = self.macos_pkg.value().copy()
            for i in range(len(mac.platforms)):
                out.append(mac.platforms[i].copy())
        return out^

    def apt_uri(self, base: String) -> String:
        """The apt repository's root under `base`: `<base>/<apt.path>`."""
        return base + "/" + self.apt.path

    def __eq__(self, other: Self) -> Bool:
        if (
            self.name != other.name
            or self.description != other.description
            or self.channels != other.channels
            or self.keyring != other.keyring
            or self.fingerprints != other.fingerprints
            or self.apt != other.apt
            or Bool(self.rpm) != Bool(other.rpm)
            or Bool(self.macos_pkg) != Bool(other.macos_pkg)
        ):
            return False
        if self.rpm and self.rpm.value() != other.rpm.value():
            return False
        if self.macos_pkg and self.macos_pkg.value() != other.macos_pkg.value():
            return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct DescriptorError(Copyable, ImplicitlyCopyable, Equatable, Movable, Writable):
    """Why a descriptor is refused: the first rule it breaks."""

    var kind: Int
    """One of the kind constants."""
    var bytes: Int
    """The descriptor's size (`TOO_LARGE`)."""
    var why: String
    """The JSON reader's message (`NOT_JSON`)."""
    var number: UInt64
    """The version the descriptor names (`NEWER`)."""
    var field_name: String
    """The field, as a path such as `formats.apt.path` (`FIELD`, `RULE`, `PATH`)."""
    var rule_text: String
    """The rule the field breaks (`RULE`)."""
    var locator: Optional[LocatorError]
    """Why the field is no locator (`PATH`)."""

    comptime TOO_LARGE: Int = 0
    """More than `MAX_DESCRIPTOR_BYTES`."""
    comptime NOT_JSON: Int = 1
    """Not JSON."""
    comptime NOT_OBJECT: Int = 2
    """JSON, but not an object."""
    comptime VERSION: Int = 3
    """No `version`, or one that is not a whole number from 1."""
    comptime NEWER: Int = 4
    """A `version` past `DESCRIPTOR_VERSION`."""
    comptime FIELD: Int = 5
    """A field of the wrong type or missing."""
    comptime RULE: Int = 6
    """A value that breaks its grammar or bound."""
    comptime PATH: Int = 7
    """A path that is not a locator."""
    comptime NO_APT: Int = 8
    """No `formats.apt`: version 1 requires it."""

    def __init__(out self, kind: Int):
        self.kind = kind
        self.bytes = 0
        self.why = String()
        self.number = 0
        self.field_name = String()
        self.rule_text = String()
        self.locator = Optional[LocatorError]()

    @staticmethod
    def too_large(bytes: Int) -> Self:
        """A descriptor of `bytes` bytes, more than the most."""
        var e = Self(Self.TOO_LARGE)
        e.bytes = bytes
        return e^

    @staticmethod
    def not_json(why: String) -> Self:
        """A descriptor that is not JSON, for the reader's reason `why`."""
        var e = Self(Self.NOT_JSON)
        e.why = why.copy()
        return e^

    @staticmethod
    def not_object() -> Self:
        """A descriptor that is JSON but not an object."""
        return Self(Self.NOT_OBJECT)

    @staticmethod
    def version() -> Self:
        """A descriptor with no `version` or one that is not a whole number from 1."""
        return Self(Self.VERSION)

    @staticmethod
    def newer(version: UInt64) -> Self:
        """A descriptor of a `version` past this build's."""
        var e = Self(Self.NEWER)
        e.number = version
        return e^

    @staticmethod
    def field(name: String) -> Self:
        """The field `name` is missing or of the wrong type."""
        var e = Self(Self.FIELD)
        e.field_name = name.copy()
        return e^

    @staticmethod
    def rule(field: String, rule: String) -> Self:
        """The value of `field` breaks `rule`."""
        var e = Self(Self.RULE)
        e.field_name = field.copy()
        e.rule_text = rule.copy()
        return e^

    @staticmethod
    def path(field: String, why: LocatorError) -> Self:
        """The path `field` is no locator, for `why`."""
        var e = Self(Self.PATH)
        e.field_name = field.copy()
        e.locator = Optional[LocatorError](why.copy())
        return e^

    @staticmethod
    def no_apt() -> Self:
        """There is no `formats.apt`."""
        return Self(Self.NO_APT)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.TOO_LARGE:
            writer.write("the descriptor is ", self.bytes, " bytes, at most ", MAX_DESCRIPTOR_BYTES)
        elif self.kind == Self.NOT_JSON:
            writer.write("the descriptor is not JSON: ", self.why)
        elif self.kind == Self.NOT_OBJECT:
            writer.write("the descriptor is not a JSON object")
        elif self.kind == Self.VERSION:
            writer.write("the descriptor's version is missing or not a whole number from 1")
        elif self.kind == Self.NEWER:
            writer.write(
                "the descriptor is version ",
                self.number,
                ", newer than this coordinator reads (",
                DESCRIPTOR_VERSION,
                ")",
            )
        elif self.kind == Self.FIELD:
            writer.write(self.field_name, " is missing or of the wrong type")
        elif self.kind == Self.RULE:
            writer.write(self.field_name, ": ", self.rule_text)
        elif self.kind == Self.PATH:
            writer.write(self.field_name, " ")
            if self.locator:
                writer.write(self.locator.value())
        else:
            writer.write("formats.apt is required: version 1 describes an apt repository")

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _find(object: JsonValue, key: String) -> Optional[JsonValue]:
    """The member `key` of `object` (the last of that name), or nothing when `object` is no object or lacks it."""
    if not object.is_object():
        return Optional[JsonValue]()
    var i = object.num_members() - 1
    while i >= 0:
        if object.obj_keys[i] == key:
            return Optional[JsonValue](object.children[i].copy())
        i -= 1
    return Optional[JsonValue]()


def _member(object: JsonValue, key: String, path: String) raises DescriptorError -> JsonValue:
    """The member `key` of `object`, which must be present."""
    var found = _find(object, key)
    if not found:
        raise DescriptorError.field(path + key)
    return found.take()


def _text_of(value: JsonValue, field: String) raises DescriptorError -> String:
    """The text `value` holds; `field` is what is named when it holds none."""
    if not value.is_string():
        raise DescriptorError.field(field)
    return value.text.copy()


def _optional_text(object: JsonValue, key: String, path: String) raises DescriptorError -> String:
    """The text member `key` of `object`: empty when absent, an error when not text."""
    var found = _find(object, key)
    if not found:
        return String()
    return _text_of(found.value(), path + key)


def _text(object: JsonValue, key: String, path: String) raises DescriptorError -> String:
    """The text member `key` of `object`, which must be present."""
    return _text_of(_member(object, key, path), path + key)


def _is_lower_byte(b: UInt8) -> Bool:
    return b >= 0x61 and b <= 0x7A


def _is_digit_byte(b: UInt8) -> Bool:
    return b >= 0x30 and b <= 0x39


def _is_alnum_byte(b: UInt8) -> Bool:
    return _is_lower_byte(b) or _is_digit_byte(b) or (b >= 0x41 and b <= 0x5A)


def _is_lower_name(value: String, max: Int) -> Bool:
    """Whether `value` is 1 to `max` bytes of `[a-z0-9-]`."""
    var b = value.as_bytes()
    if len(b) < 1 or len(b) > max:
        return False
    for i in range(len(b)):
        if not (_is_lower_byte(b[i]) or _is_digit_byte(b[i]) or b[i] == 0x2D):
            return False
    return True


def _is_component(value: String) -> Bool:
    """Whether `value` is 1 to 64 bytes of `[A-Za-z0-9._-]`."""
    var b = value.as_bytes()
    if len(b) < 1 or len(b) > 64:
        return False
    for i in range(len(b)):
        if not (_is_alnum_byte(b[i]) or b[i] == 0x2E or b[i] == 0x5F or b[i] == 0x2D):
            return False
    return True


def _is_fingerprint(value: String) -> Bool:
    """Whether `value` is 40 or 64 upper-case hex characters."""
    var b = value.as_bytes()
    if len(b) != 40 and len(b) != 64:
        return False
    for i in range(len(b)):
        if not (_is_digit_byte(b[i]) or (b[i] >= 0x41 and b[i] <= 0x46)):
            return False
    return True


def _is_architecture(value: String) -> Bool:
    """Whether `value` is an architecture's spelling: 1 to 16 bytes of `[a-z0-9_-]`."""
    var b = value.as_bytes()
    if len(b) < 1 or len(b) > 16:
        return False
    for i in range(len(b)):
        if not (_is_lower_byte(b[i]) or _is_digit_byte(b[i]) or b[i] == 0x5F or b[i] == 0x2D):
            return False
    return True


def _is_mac_platform(value: String) -> Bool:
    """Whether `value` is a hostkeeper platform of a Mac."""
    if not value.startswith("macos-"):
        return False
    try:
        _ = Platform.parse(value)
        return True
    except:
        return False


def _accepts(rule: Int, value: String) -> Bool:
    """Whether `value` keeps the rule `rule` of a list's texts."""
    if rule == _LOWER_31:
        return _is_lower_name(value, 31)
    if rule == _COMPONENT:
        return _is_component(value)
    if rule == _FINGERPRINT:
        return _is_fingerprint(value)
    if rule == _ARCHITECTURE:
        return _is_architecture(value)
    return _is_mac_platform(value)


def _texts(
    object: JsonValue, key: String, path: String, least: Int, most: Int, rule: Int
) raises DescriptorError -> List[String]:
    """The array of texts at `key`, `least` to `most` of them, each keeping `rule`, none twice."""
    var field = path + key
    var array = _member(object, key, path)
    if not array.is_array():
        raise DescriptorError.field(field)
    var count = array.array_len()
    if count < least or count > most:
        raise DescriptorError.rule(
            field, String(count) + " entries, not " + String(least) + " to " + String(most)
        )
    var seen = List[String]()
    for i in range(count):
        var item = array.children[i].copy()
        var value = _text_of(item, field)
        if not _accepts(rule, value):
            raise DescriptorError.rule(field, debug_str(value) + " breaks the rule of its form")
        if value in seen:
            raise DescriptorError.rule(field, debug_str(value) + " is listed twice")
        seen.append(value^)
    return seen^


def _path_of(object: JsonValue, key: String, prefix: String) raises DescriptorError -> String:
    """A path member: a locator."""
    var value = _text(object, key, prefix)
    try:
        check_locator(value)
    except e:
        raise DescriptorError.path(prefix + key, e)
    return value^


def _architectures(format: JsonValue, path: String) raises DescriptorError -> List[String]:
    """The architectures of a format: optional, up to `MAX_ARCHITECTURES`."""
    if not _find(format, "architectures"):
        return List[String]()
    return _texts(format, "architectures", path, 0, MAX_ARCHITECTURES, _ARCHITECTURE)


def _apt(formats: JsonValue) raises DescriptorError -> Apt:
    """The apt format."""
    var found = _find(formats, FORMAT_APT)
    if not found:
        raise DescriptorError.no_apt()
    var format = found.take()
    var path = String("formats.apt.")
    var where_ = _path_of(format, "path", path)
    var components = _texts(format, "components", path, 1, _REGISTRY_MAX_COMPONENTS, _COMPONENT)
    var architectures = _architectures(format, path)
    return Apt(where_^, components^, architectures^)


def _rpm(formats: JsonValue) raises DescriptorError -> Optional[Rpm]:
    """The rpm format, when there is one."""
    var found = _find(formats, FORMAT_RPM)
    if not found:
        return Optional[Rpm]()
    var format = found.take()
    var path = String("formats.rpm.")
    var where_ = _path_of(format, "path", path)
    var architectures = _architectures(format, path)
    return Optional[Rpm](Rpm(where_^, architectures^))


def _sorted_keys(object: JsonValue) -> List[String]:
    """The distinct member names of `object`, in byte order."""
    var keys = List[String]()
    for i in range(object.num_members()):
        var key = object.obj_keys[i]
        if key in keys:
            continue
        var at = len(keys)
        keys.append(key)
        while at > 0 and keys[at] < keys[at - 1]:
            var held = keys[at]
            keys[at] = keys[at - 1]
            keys[at - 1] = held
            at -= 1
    return keys^


def _macos_pkg(formats: JsonValue) raises DescriptorError -> Optional[MacosPkg]:
    """The macOS installer format, when there is one."""
    var found = _find(formats, FORMAT_MACOS_PKG)
    if not found:
        return Optional[MacosPkg]()
    var format = found.take()
    var prefix = String("formats.macos-pkg.")
    var path = _path_of(format, "path", prefix)
    var platforms = _texts(format, "platforms", prefix, 1, len(Platform.all()), _MAC_PLATFORM)
    var packages = Dict[String, String]()
    var listed = _find(format, "packages")
    if listed:
        var field = prefix + "packages"
        var object = listed.take()
        if not object.is_object():
            raise DescriptorError.field(field)
        var names = _sorted_keys(object)
        if len(names) > MAX_PACKAGES:
            raise DescriptorError.rule(
                field, String(len(names)) + " packages, at most " + String(MAX_PACKAGES)
            )
        for i in range(len(names)):
            var name = names[i]
            if not _is_lower_name(name, 64):
                raise DescriptorError.rule(
                    field, "the package " + debug_str(name) + " is not 1 to 64 bytes of [a-z0-9-]"
                )
            var package = _member(object, name, String())
            var dir = _text(package, "dir", field + "." + name + ".")
            if not _is_lower_name(dir, 64):
                raise DescriptorError.rule(
                    field,
                    "the dir "
                    + debug_str(dir)
                    + " of "
                    + name
                    + " is not 1 to 64 bytes of [a-z0-9-]",
                )
            packages[name] = dir
    return Optional[MacosPkg](MacosPkg(path^, platforms^, packages^))


def _as_u64(value: JsonValue) -> Optional[UInt64]:
    """The value as serde_json's `as_u64` reads it: a number written as a whole number from 0 that fits."""
    if not value.is_integral_number():
        return Optional[UInt64]()
    if value.text.startswith("-"):
        return Optional[UInt64]()
    try:
        return Optional[UInt64](parse_uint64_text(value.text))
    except:
        return Optional[UInt64]()


def check_descriptor(bytes: List[UInt8]) raises DescriptorError -> Descriptor:
    """Judges `bytes` as a descriptor and parses it: the first rule it breaks, in the order of the file's fields."""
    if len(bytes) > MAX_DESCRIPTOR_BYTES:
        raise DescriptorError.too_large(len(bytes))
    var root: JsonValue
    try:
        root = parse_json_bytes(bytes)
    except e:
        raise DescriptorError.not_json(String(e))
    if not root.is_object():
        raise DescriptorError.not_object()
    var version = Optional[UInt64]()
    var member = _find(root, "version")
    if member:
        version = _as_u64(member.value())
    if not version or version.value() == 0:
        raise DescriptorError.version()
    if version.value() > DESCRIPTOR_VERSION:
        raise DescriptorError.newer(version.value())
    var name = _optional_text(root, "name", String())
    if len(name.as_bytes()) > 0 and not _is_lower_name(name, 32):
        raise DescriptorError.rule("name", debug_str(name) + " is not 1 to 32 bytes of [a-z0-9-]")
    var description = _optional_text(root, "description", String())
    var described = len(description.as_bytes())
    if described > MAX_DESCRIPTION:
        raise DescriptorError.rule(
            "description", String(described) + " bytes, at most " + String(MAX_DESCRIPTION)
        )
    var channels = _texts(root, "channels", String(), 1, _REGISTRY_MAX_SUITES, _LOWER_31)
    var key = _member(root, "key", String())
    var keyring = _path_of(key, "keyring", "key.")
    var fingerprints = _texts(key, "fingerprints", "key.", 1, _REGISTRY_MAX_FINGERPRINTS, _FINGERPRINT)
    var formats = _member(root, "formats", String())
    var apt = _apt(formats)
    var rpm = _rpm(formats)
    var macos_pkg = _macos_pkg(formats)
    return Descriptor(
        name^, description^, channels^, keyring^, fingerprints^, apt^, rpm^, macos_pkg^
    )
