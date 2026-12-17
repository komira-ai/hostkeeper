# =============================================================================
# names.mojo -- the grammars of the names and paths the two files hold.
# =============================================================================
#
# The port of crates/hostkeeper-config/src/names.rs: service names and versions
# over one character set (`is_service_name`, `is_version`), absolute and
# relative paths, and the names of a package's unit files and launchd labels.
#
# A path is checked to the grammar systemd reads without surprise: it starts
# with `/` (so with none of the prefixes `-`, `+` and `!` systemd gives a
# meaning), and holds no white space, no `%` specifier, no `\` escape and no `.`
# or `..` component.
# =============================================================================

from hostkeeper_config._text import (
    find_byte,
    is_alnum,
    parse_u64,
    slice,
    split,
    tail,
)
from hostkeeper_config.debug_text import debug_char, debug_str
from hostkeeper_config.hostkeeper_version import HostkeeperVersion

comptime MAX_NAME: Int = 255
"""The most bytes of a service name or a version: Linux's `NAME_MAX`."""
comptime MAX_UNIT_NAME: Int = 255
"""The most bytes of a systemd unit name, its suffix included."""
comptime MAX_PATH: Int = 1024
"""The most bytes of a path."""
comptime MAX_INSTANCE: Int = 64
"""The most bytes of the instance of a unit (`9301` in `tierstore@9301.service`)."""
comptime PLIST_SUFFIX = ".plist"
"""The suffix of a launchd plist file in `units/`; its stem is the job's label."""
comptime SERVICE_NAME_RULE = "is not a service name: 1 to 255 bytes of A-Z, a-z, 0-9, `.`, `_` and `-`, not beginning with `-` or `.`"
"""What a string that is not a service name breaks, as `NameError.service` says it."""
comptime VERSION_RULE = "is not a version: 1 to 255 bytes of A-Z, a-z, 0-9, `.`, `_`, `+` and `-`, not beginning with `-` or `.`"
"""What a string that is not a version breaks, as `NameError.version` says it."""

comptime _DOT = 46
comptime _DASH = 45
comptime _SLASH = 47
comptime _PLUS = 43
comptime _UNDERSCORE = 95


def unit_suffixes() -> List[String]:
    """The kinds of unit a package may carry, by the suffix of the unit's name."""
    var out = List[String]()
    out.append(".service")
    out.append(".socket")
    out.append(".timer")
    return out^


def _is_portable(text: String, plus: Bool) -> Bool:
    """Whether `text` is 1 to `MAX_NAME` bytes of `A-Z a-z 0-9 . _ -` (and `+` when `plus`) that does not begin with `-` or `.`."""
    var bytes = text.as_bytes()
    if len(bytes) == 0 or len(bytes) > MAX_NAME:
        return False
    var first = Int(bytes[0])
    if first == _DASH or first == _DOT:
        return False
    for i in range(len(bytes)):
        var byte = Int(bytes[i])
        var allowed = is_alnum(byte) or byte == _UNDERSCORE or byte == _DOT or byte == _DASH or (plus and byte == _PLUS)
        if not allowed:
            return False
    return True


def is_service_name(name: String) -> Bool:
    """Whether `name` is a service name: the POSIX portable filename characters, 1 to 255 bytes, not beginning with `-` or `.`. A service name has no `+`, because it also names the service's systemd units."""
    return _is_portable(name, False)


def is_version(version: String) -> Bool:
    """Whether `version` is a version: the characters of `is_service_name` plus `+`, for semver build metadata (`1.4.0+g1a2b3c`)."""
    return _is_portable(version, True)


struct NameError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a name was refused."""

    comptime SERVICE: Int = 0
    """The text is no service name."""
    comptime VERSION: Int = 1
    """The text is no version."""

    var kind: Int
    """Which refusal this is: `SERVICE` or `VERSION`."""
    var text: String
    """The text that was refused."""

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    @staticmethod
    def service(text: String) -> Self:
        """The refusal of `text` as a service name."""
        return Self(Self.SERVICE, text)

    @staticmethod
    def version(text: String) -> Self:
        """The refusal of `text` as a version."""
        return Self(Self.VERSION, text)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.SERVICE:
            writer.write(debug_str(self.text), " ", SERVICE_NAME_RULE)
        else:
            writer.write(debug_str(self.text), " ", VERSION_RULE)


struct ServiceName(Copyable, Equatable, Movable, Writable):
    """A service name that keeps `is_service_name`."""

    var _name: String

    def __init__(out self, *, _checked: String):
        """For `parse` alone, with a name that keeps the grammar."""
        self._name = _checked.copy()

    @staticmethod
    def parse(name: String) raises NameError -> ServiceName:
        """The service name `name`, or `NameError.SERVICE` when it breaks the grammar."""
        if not is_service_name(name):
            raise NameError.service(name)
        return ServiceName(_checked=name)

    def as_str(self) -> String:
        """The name as text."""
        return self._name.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._name == other._name

    def __ne__(self, other: Self) -> Bool:
        return self._name != other._name

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._name)


struct Version(Copyable, Equatable, Movable, Writable):
    """A version that keeps `is_version`. Versions are compared only for equality here; their order is the coordinator's."""

    var _version: String

    def __init__(out self, *, _checked: String):
        """For `parse` and `of` alone, with a version that keeps the grammar."""
        self._version = _checked.copy()

    @staticmethod
    def parse(version: String) raises NameError -> Version:
        """The version `version`, or `NameError.VERSION` when it breaks the grammar."""
        if not is_version(version):
            raise NameError.version(version)
        return Version(_checked=version)

    @staticmethod
    def of(version: HostkeeperVersion) -> Version:
        """A version of hostkeeper as a version: `major.minor.patch` is digits and dots, at most 62 bytes, which `is_version` keeps."""
        return Version(_checked=String(version))

    def as_str(self) -> String:
        """The version as text."""
        return self._version.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._version == other._version

    def __ne__(self, other: Self) -> Bool:
        return self._version != other._version

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._version)


struct PathError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a path was refused."""

    comptime SYSTEMD_PREFIX: Int = 0
    """The path starts with `-`, `+` or `!`."""
    comptime NOT_ABSOLUTE: Int = 1
    """The path does not start with `/`."""
    comptime TOO_LONG: Int = 2
    """The path is longer than `MAX_PATH` bytes."""
    comptime BAD_CHAR: Int = 3
    """The path holds a character outside the ones a path may use."""
    comptime EMPTY_COMPONENT: Int = 4
    """The path has a doubled or a trailing slash."""
    comptime DOT_COMPONENT: Int = 5
    """The path has a `.` or `..` component."""
    comptime EMPTY: Int = 6
    """A relative path is empty."""

    var kind: Int
    """Which refusal this is."""
    var char: String
    """The one character of `SYSTEMD_PREFIX` and `BAD_CHAR`; empty for the others."""

    def __init__(out self, kind: Int, char: String):
        self.kind = kind
        self.char = char.copy()

    @staticmethod
    def systemd_prefix(c: String) -> Self:
        """The refusal of a path that starts with the systemd prefix `c`."""
        return Self(Self.SYSTEMD_PREFIX, c)

    @staticmethod
    def not_absolute() -> Self:
        """The refusal of a path that is not absolute."""
        return Self(Self.NOT_ABSOLUTE, String())

    @staticmethod
    def too_long() -> Self:
        """The refusal of a path of more than `MAX_PATH` bytes."""
        return Self(Self.TOO_LONG, String())

    @staticmethod
    def bad_char(c: String) -> Self:
        """The refusal of a path that holds the character `c`."""
        return Self(Self.BAD_CHAR, c)

    @staticmethod
    def empty_component() -> Self:
        """The refusal of a path with an empty component."""
        return Self(Self.EMPTY_COMPONENT, String())

    @staticmethod
    def dot_component() -> Self:
        """The refusal of a path with a `.` or `..` component."""
        return Self(Self.DOT_COMPONENT, String())

    @staticmethod
    def empty() -> Self:
        """The refusal of an empty relative path."""
        return Self(Self.EMPTY, String())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.SYSTEMD_PREFIX:
            writer.write("starts with ", debug_char(self.char), ", a systemd prefix")
        elif self.kind == Self.NOT_ABSOLUTE:
            writer.write("is not absolute")
        elif self.kind == Self.TOO_LONG:
            writer.write("is longer than ", MAX_PATH, " bytes")
        elif self.kind == Self.BAD_CHAR:
            writer.write("holds ", debug_char(self.char), ", which is outside the characters a path may use")
        elif self.kind == Self.EMPTY_COMPONENT:
            writer.write("has an empty component (a doubled or a trailing slash)")
        elif self.kind == Self.DOT_COMPONENT:
            writer.write("has a `.` or `..` component")
        else:
            writer.write("is empty")


def _is_path_char(codepoint: Int) -> Bool:
    """Whether `codepoint` is an ASCII letter or digit or one of `/ . _ - + @`."""
    if codepoint >= 128:
        return False
    return is_alnum(codepoint) or codepoint == _SLASH or codepoint == _DOT or codepoint == _UNDERSCORE or codepoint == _DASH or codepoint == _PLUS or codepoint == 64


def check_path(path: String) raises PathError:
    """Checks the grammar of an absolute path: it starts with `/` (so with none of the systemd prefixes `-`, `+` and `!`), is at most `MAX_PATH` bytes, holds only letters, digits and `/ . _ - + @`, and has no empty, `.` or `..` component. `/` alone is a path."""
    var bytes = path.as_bytes()
    if len(bytes) > 0:
        var first = Int(bytes[0])
        if first == _DASH or first == _PLUS or first == 33:
            raise PathError.systemd_prefix(slice(path, 0, 1))
    if len(bytes) == 0 or Int(bytes[0]) != _SLASH:
        raise PathError.not_absolute()
    if len(bytes) > MAX_PATH:
        raise PathError.too_long()
    for c in path.codepoints():
        var codepoint = Int(c.to_u32())
        if not _is_path_char(codepoint):
            raise PathError.bad_char(chr(codepoint))
    # `/` alone has one empty component, which is the root and not a mistake.
    if len(bytes) == 1:
        return
    var components = split(tail(path, 1), _SLASH)
    for i in range(len(components)):
        var component = components[i]
        if component == "":
            raise PathError.empty_component()
        if component == "." or component == "..":
            raise PathError.dot_component()


def check_relative(path: String) raises PathError:
    """Checks the grammar of a path within a package: the same characters and components as an absolute path, written without the first `/`."""
    if path.byte_length() == 0:
        raise PathError.empty()
    check_path(String("/") + path)


def is_within(path: String, dir: String) -> Bool:
    """Whether the absolute path `path` is `dir` or lies below it, compared on whole components: `/usr/bin` is below `/usr`, `/usr2/x` is not."""
    if path == dir:
        return True
    var end = dir.byte_length()
    while end > 0 and Int(dir.as_bytes()[end - 1]) == _SLASH:
        end -= 1
    var trimmed = slice(dir, 0, end)
    if not path.startswith(trimmed):
        return False
    return tail(path, end).startswith("/")


struct UnitError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a unit name was refused for a service."""

    comptime NOT_A_UNIT: Int = 0
    """The name has none of the suffixes a package's unit may have."""
    comptime NOT_THE_SERVICES: Int = 1
    """The name does not begin with the service name."""
    comptime BAD_INSTANCE: Int = 2
    """The instance is outside its grammar."""
    comptime TOO_LONG: Int = 3
    """The name is longer than `MAX_UNIT_NAME` bytes."""
    comptime BAD_LABEL: Int = 4
    """The name is not a launchd label of the service."""
    comptime MIXED_KINDS: Int = 5
    """A launchd plist among systemd units."""

    var kind: Int
    """Which refusal this is."""
    var reason: String
    """The part of the text of `BAD_LABEL` after the colon; empty for the others."""

    def __init__(out self, kind: Int, reason: String):
        self.kind = kind
        self.reason = reason.copy()

    @staticmethod
    def not_a_unit() -> Self:
        """The refusal of a name that is no unit of a kind a package may carry."""
        return Self(Self.NOT_A_UNIT, String())

    @staticmethod
    def not_the_services() -> Self:
        """The refusal of a unit of another service."""
        return Self(Self.NOT_THE_SERVICES, String())

    @staticmethod
    def bad_instance() -> Self:
        """The refusal of a unit with a bad instance."""
        return Self(Self.BAD_INSTANCE, String())

    @staticmethod
    def too_long() -> Self:
        """The refusal of a unit name of more than `MAX_UNIT_NAME` bytes."""
        return Self(Self.TOO_LONG, String())

    @staticmethod
    def bad_label(reason: String) -> Self:
        """The refusal of a launchd label, with the reason `reason`."""
        return Self(Self.BAD_LABEL, reason)

    @staticmethod
    def mixed_kinds() -> Self:
        """The refusal of a launchd plist among systemd units."""
        return Self(Self.MIXED_KINDS, String())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NOT_A_UNIT:
            writer.write("is not a unit of a kind a package may carry (`.service`, `.socket`, `.timer`)")
        elif self.kind == Self.NOT_THE_SERVICES:
            writer.write("does not begin with the service name, alone or followed by `-`")
        elif self.kind == Self.BAD_INSTANCE:
            writer.write("has an instance outside `A-Za-z0-9_.-`, 1 to ", MAX_INSTANCE, " bytes")
        elif self.kind == Self.TOO_LONG:
            writer.write("is longer than ", MAX_UNIT_NAME, " bytes, the most systemd takes for a unit name")
        elif self.kind == Self.BAD_LABEL:
            writer.write("is not a launchd label of the service: ", self.reason)
        else:
            writer.write("is a launchd plist, and units/ also holds systemd units")


def launchd_label(service: String, label: String) raises UnitError -> String:
    """Checks that `label` is a launchd label of `service` and returns it: 1 to `MAX_UNIT_NAME` bytes of `A-Za-z0-9._-`, equal to the service name or the service name, a `.` and at least one more byte (`web.cache` for `web`)."""
    var bytes = label.as_bytes()
    if len(bytes) > MAX_UNIT_NAME:
        raise UnitError.bad_label("it is longer than 255 bytes")
    if len(bytes) == 0:
        raise UnitError.bad_label("it is empty")
    for i in range(len(bytes)):
        var byte = Int(bytes[i])
        if not (is_alnum(byte) or byte == _DOT or byte == _UNDERSCORE or byte == _DASH):
            raise UnitError.bad_label("it has a character outside `A-Za-z0-9._-`")
    var own = label == service
    if not own and label.startswith(service):
        var rest = tail(label, service.byte_length())
        own = rest.startswith(".") and rest.byte_length() > 1
    if not own:
        raise UnitError.bad_label("it is neither the service name nor the service name, `.` and more")
    return label.copy()


def plist_label(service: String, file: String) raises UnitError -> String:
    """Checks that `file` is `<label>.plist` for a label of `service` (`launchd_label`) and returns the label."""
    if not file.endswith(PLIST_SUFFIX):
        raise UnitError.bad_label("a plist file is named `<label>.plist`")
    return launchd_label(service, slice(file, 0, file.byte_length() - String(PLIST_SUFFIX).byte_length()))


struct UnitName(Copyable, Equatable, Movable):
    """A unit name taken apart: `tierstore@9301.service` is the base `tierstore`, the instance `9301` and the suffix `.service`; a template (`tierstore@.service`) has an empty instance and a plain unit none."""

    var base: String
    """The part before the `@`, or before the suffix."""
    var instance: Optional[String]
    """The part between `@` and the suffix; empty for a template, nothing for a plain unit."""
    var suffix: String
    """The suffix: `.service`, `.socket` or `.timer`."""

    def __init__(out self, base: String, instance: Optional[String], suffix: String):
        self.base = base.copy()
        self.instance = instance.copy()
        self.suffix = suffix.copy()

    @staticmethod
    def of(service: String, unit: String, template: Bool) raises UnitError -> UnitName:
        """Takes `unit` apart and checks that it is `service`'s: the base is the service name, or the service name followed by `-` and more, and an instance, when there is one, is 1 to `MAX_INSTANCE` bytes of `A-Za-z0-9_.-`. An empty instance (a template) is accepted only with `template`."""
        if unit.byte_length() > MAX_UNIT_NAME:
            raise UnitError.too_long()
        var suffixes = unit_suffixes()
        var stem = String()
        var suffix = String()
        var found = False
        for i in range(len(suffixes)):
            if unit.endswith(suffixes[i]):
                suffix = suffixes[i].copy()
                stem = slice(unit, 0, unit.byte_length() - suffix.byte_length())
                found = True
                break
        if not found:
            raise UnitError.not_a_unit()
        var base = stem.copy()
        var instance = Optional[String]()
        var at = find_byte(stem, 64)
        if at >= 0:
            base = slice(stem, 0, at)
            instance = Optional[String](tail(stem, at + 1))
        var own = base == service
        if not own and base.startswith(service):
            own = tail(base, service.byte_length()).startswith("-") and is_service_name(base)
        if not own:
            raise UnitError.not_the_services()
        if instance:
            var name = instance.value().copy()
            var width = name.byte_length()
            var good = width == 0 and template
            if not good and width >= 1 and width <= MAX_INSTANCE:
                good = True
                var bytes = name.as_bytes()
                for i in range(width):
                    var byte = Int(bytes[i])
                    if not (is_alnum(byte) or byte == _UNDERSCORE or byte == _DOT or byte == _DASH):
                        good = False
            if not good:
                raise UnitError.bad_instance()
        return UnitName(base, instance, suffix)

    def is_template(self) -> Bool:
        """Whether this is a template: an `@` with nothing after it."""
        return Bool(self.instance) and self.instance.value().byte_length() == 0

    def template(self) -> Optional[String]:
        """The template this is an instance of (`tierstore@.service` for `tierstore@9301.service`); nothing for a plain unit and for a template."""
        if self.instance and self.instance.value().byte_length() > 0:
            return Optional[String](self.base + "@" + self.suffix)
        return Optional[String]()

    def port(self) -> Optional[UInt16]:
        """The instance as a port: digits only, 1 to 65535."""
        if not self.instance:
            return Optional[UInt16]()
        var number = parse_u64(self.instance.value())
        if not number:
            return Optional[UInt16]()
        var value = number.value()
        if value == 0 or value > 65535:
            return Optional[UInt16]()
        return Optional[UInt16](UInt16(value))

    def __eq__(self, other: Self) -> Bool:
        if self.base != other.base or self.suffix != other.suffix:
            return False
        if Bool(self.instance) != Bool(other.instance):
            return False
        return not self.instance or self.instance.value() == other.instance.value()

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
