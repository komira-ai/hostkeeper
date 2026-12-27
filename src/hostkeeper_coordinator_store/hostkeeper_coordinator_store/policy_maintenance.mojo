# =============================================================================
# policy_maintenance.mojo -- a host group's maintenance settings.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/maintenance_policy.rs: the `maintenance` table of a group's rollout
# policy (`Maintenance`, with `XcodeDefault` and `LinuxScope`), its serde form (each key at its default is not written,
# a table of defaults is written `{}`, an unknown key is refused) and `Maintenance.check`. `RangeError` is the `String`
# that the Rust checks of a table (and of `DeferBackoff`) give for a key out of its range.
#
# `Display`/`Debug` impls of the Rust types are not ported except where a text is part of an error.
# =============================================================================

from json import JsonValue

from hostkeeper_coordinator_store._debug import debug_str
from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    bool_or,
    deny_unknown,
    field_names,
    json_string,
    member,
    read_string,
    struct_object,
    u32_or,
    u64_or,
    unknown_variant,
    variant_name,
)
from hostkeeper_coordinator_store.errors import MAX_COUNT

comptime MAX_XCODE_KEEP: UInt32 = 4
"""The most Xcode releases a group's Macs keep."""

comptime MIN_RETURN_SECS: UInt64 = 60
"""The fewest seconds `return_secs` names, when it names any."""

comptime MAX_RETURN_SECS: UInt64 = 86_400
"""The most seconds `return_secs` names."""

comptime _LATEST: StaticString = "latest"
"""What `xcode_default` says for the newest Xcode the group keeps."""


struct RangeError(Copyable, Equatable, Movable, Writable):
    """Why a table of the policy is out of its range: the `String` the Rust check returns, written as it is."""

    var why: String

    def __init__(out self, var why: String):
        self.why = why^

    def __eq__(self, other: Self) -> Bool:
        return self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return self.why != other.why

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.why)


struct BadXcodeDefault(Copyable, Equatable, Movable, Writable):
    """Text that is neither `latest` nor an Xcode version."""

    var text: String
    """The text refused."""

    def __init__(out self, var text: String):
        self.text = text^

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return self.text != other.text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "xcode_default ",
            debug_str(self.text),
            " is neither latest nor a version of 1 to 3 numbers of 1 to 4 digits joined by .",
        )


struct XcodeDefault(Copyable, Equatable, Movable, Writable):
    """The Xcode `xcode-select` points at on a group's Macs: the newest one (`latest`, the default), or a version of 1 to
    3 numbers of 1 to 4 digits joined by `.` (`26.1.1`). Made from text only by `parse`."""

    comptime LATEST: UInt8 = 0
    """The newest Xcode the group keeps."""
    comptime VERSION: UInt8 = 1
    """One version."""

    var kind: UInt8
    var text: String
    """The version, for the kind `VERSION`; empty for `LATEST`."""

    def __init__(out self):
        self.kind = Self.LATEST
        self.text = String()

    @staticmethod
    def of_version_text(var text: String) -> Self:
        """The version `text`, which `parse` has checked."""
        var out = Self()
        out.kind = Self.VERSION
        out.text = text^
        return out^

    @staticmethod
    def parse(text: String) raises BadXcodeDefault -> Self:
        """`latest`, or a version: 1 to 3 numbers of 1 to 4 digits joined by `.`; any other text is refused."""
        if text == String(_LATEST):
            return Self()
        var bytes = text.as_bytes()
        var parts = 1
        var digits = 0
        for i in range(len(bytes)):
            var b = Int(bytes[i])
            if b == 46:
                if digits == 0 or digits > 4:
                    raise BadXcodeDefault(text.copy())
                parts += 1
                digits = 0
            elif b >= 48 and b <= 57:
                digits += 1
            else:
                raise BadXcodeDefault(text.copy())
        if digits == 0 or digits > 4 or parts > 3:
            raise BadXcodeDefault(text.copy())
        return Self.of_version_text(text.copy())

    @staticmethod
    def from_json(value: JsonValue) raises JsonError -> Self:
        """The default a JSON string names (serde's `try_from = "String"`): a refusal is `BadXcodeDefault`'s text."""
        var text = read_string(value)
        try:
            return Self.parse(text)
        except e:
            raise JsonError(String(e))

    def as_text(self) -> String:
        """The default as text: `latest` or the version."""
        if self.kind == Self.LATEST:
            return String(_LATEST)
        return self.text.copy()

    def to_json(self) -> JsonValue:
        """The default as a JSON string."""
        return json_string(self.as_text())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_text())


struct LinuxScope(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Which Linux updates a group's maintenance counts as due: security updates and the kernel (the default), or all."""

    var _index: Int

    comptime SECURITY = LinuxScope(0)
    comptime ALL = LinuxScope(1)

    def __init__(out self, index: Int):
        self._index = index

    @staticmethod
    def from_json(value: JsonValue) raises JsonError -> Self:
        """The scope a JSON string names (`security` or `all`)."""
        var name = variant_name(value)
        if name == "security":
            return Self.SECURITY
        if name == "all":
            return Self.ALL
        raise unknown_variant(name, field_names("security all"))

    def as_text(self) -> String:
        """The scope's name as written."""
        if self._index == 0:
            return String("security")
        return String("all")

    def to_json(self) -> JsonValue:
        """The scope as a JSON string."""
        return json_string(self.as_text())

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_text())


struct Maintenance(Copyable, Equatable, Movable):
    """A group's maintenance settings. Each key at its default is not written, so a table of defaults is written `{}`;
    an unknown key is refused."""

    var xcode_keep: UInt32
    """How many of the newest Xcode releases the group's Macs keep, 0 to `MAX_XCODE_KEEP`; 0 leaves Xcode alone."""
    var xcode_default: XcodeDefault
    """The Xcode `xcode-select` points at."""
    var macos_major: Bool
    """Whether a new major macOS counts as due."""
    var linux_scope: LinuxScope
    """Which Linux updates count as due."""
    var batch: UInt32
    """Hosts of the group in maintenance at once, 1 to `MAX_COUNT`."""
    var min_serving: UInt32
    """Hosts of the group that must stay serving, 0 to `MAX_COUNT`."""
    var drain_deadline_secs: UInt64
    """How long a drain may wait, in seconds; 0 is no deadline."""
    var return_secs: UInt64
    """How long a rebooting host may be silent, in seconds, `MIN_RETURN_SECS` to `MAX_RETURN_SECS`; 0 is the platform's
    default."""

    def __init__(out self):
        """The default table: no Xcode kept, `latest`, no major macOS, security updates, a batch of 1, 1 host serving,
        no drain deadline, the platform's return time."""
        self.xcode_keep = 0
        self.xcode_default = XcodeDefault()
        self.macos_major = False
        self.linux_scope = LinuxScope.SECURITY
        self.batch = 1
        self.min_serving = 1
        self.drain_deadline_secs = 0
        self.return_secs = 0

    def __init__(
        out self,
        xcode_keep: UInt32,
        var xcode_default: XcodeDefault,
        macos_major: Bool,
        linux_scope: LinuxScope,
        batch: UInt32,
        min_serving: UInt32,
        drain_deadline_secs: UInt64,
        return_secs: UInt64,
    ):
        self.xcode_keep = xcode_keep
        self.xcode_default = xcode_default^
        self.macos_major = macos_major
        self.linux_scope = linux_scope
        self.batch = batch
        self.min_serving = min_serving
        self.drain_deadline_secs = drain_deadline_secs
        self.return_secs = return_secs

    @staticmethod
    def from_json(value: JsonValue, strict: Bool) raises JsonError -> Self:
        """The table a JSON value holds (`deny_unknown_fields`, every key defaulted). `strict` is serde reading the text
        itself (a key named twice is refused)."""
        var obj = struct_object(
            value,
            "struct Maintenance",
            "xcode_keep? xcode_default? macos_major? linux_scope? batch? min_serving? drain_deadline_secs? return_secs?",
            strict,
        )
        deny_unknown(
            obj,
            field_names(
                "xcode_keep xcode_default macos_major linux_scope batch min_serving drain_deadline_secs return_secs"
            ),
        )
        var out = Self()
        out.xcode_keep = u32_or(obj, "xcode_keep", 0, strict)
        var xd = member(obj, "xcode_default", strict)
        if xd:
            out.xcode_default = XcodeDefault.from_json(xd.value())
        out.macos_major = bool_or(obj, "macos_major", False, strict)
        var scope = member(obj, "linux_scope", strict)
        if scope:
            out.linux_scope = LinuxScope.from_json(scope.value())
        out.batch = u32_or(obj, "batch", 1, strict)
        out.min_serving = u32_or(obj, "min_serving", 1, strict)
        out.drain_deadline_secs = u64_or(obj, "drain_deadline_secs", 0, strict)
        out.return_secs = u64_or(obj, "return_secs", 0, strict)
        return out^

    def to_json(self) -> JsonValue:
        """The table as serde writes it: the keys not at their default, in the order of the struct."""
        var w = ObjectWriter(False)
        if self.xcode_keep != 0:
            w.put_u32("xcode_keep", self.xcode_keep)
        if self.xcode_default.kind != XcodeDefault.LATEST:
            w.put("xcode_default", self.xcode_default.to_json())
        if self.macos_major:
            w.put_bool("macos_major", True)
        if self.linux_scope != LinuxScope.SECURITY:
            w.put("linux_scope", self.linux_scope.to_json())
        if self.batch != 1:
            w.put_u32("batch", self.batch)
        if self.min_serving != 1:
            w.put_u32("min_serving", self.min_serving)
        if self.drain_deadline_secs != 0:
            w.put_u64("drain_deadline_secs", self.drain_deadline_secs)
        if self.return_secs != 0:
            w.put_u64("return_secs", self.return_secs)
        return w^.build()

    def check(self) raises RangeError:
        """Whether every key is in its range and `xcode_default` names `latest` or a version the group keeps an Xcode
        for; the first key, in the order of the table, that is not is named."""
        if self.xcode_keep > MAX_XCODE_KEEP:
            raise RangeError(String("xcode_keep is over ") + String(MAX_XCODE_KEEP))
        if self.xcode_default.kind == XcodeDefault.VERSION and self.xcode_keep == 0:
            raise RangeError(
                String("xcode_default names ") + self.xcode_default.text + ", but an xcode_keep of 0 keeps no Xcode"
            )
        if self.batch < 1 or self.batch > MAX_COUNT:
            raise RangeError(String("batch is not 1 to ") + String(MAX_COUNT))
        if self.min_serving > MAX_COUNT:
            raise RangeError(String("min_serving is over ") + String(MAX_COUNT))
        if self.return_secs != 0 and (self.return_secs < MIN_RETURN_SECS or self.return_secs > MAX_RETURN_SECS):
            raise RangeError(
                String("return_secs is not 0 or ") + String(MIN_RETURN_SECS) + " to " + String(MAX_RETURN_SECS)
            )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.xcode_keep == other.xcode_keep
            and self.xcode_default == other.xcode_default
            and self.macos_major == other.macos_major
            and self.linux_scope == other.linux_scope
            and self.batch == other.batch
            and self.min_serving == other.min_serving
            and self.drain_deadline_secs == other.drain_deadline_secs
            and self.return_secs == other.return_secs
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
