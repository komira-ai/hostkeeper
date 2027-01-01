# =============================================================================
# kept_release.mojo -- a release as the stores keep it: four texts.
# =============================================================================
#
# Ports `KeptRelease` of crates/hostkeeper-coordinator/src/xcode_feed.rs: the form the files store and the database keep a
# release of the list in, and its serde JSON: an object of the members `version`, `build`, `channel` and `requires_macos`, in
# that order.
#
# Differences from the Rust: `From<&XcodeRelease>` is `KeptRelease.of`; `release()`'s `Err(String)` is a `KeptError`;
# `Serialize` and `Deserialize` are `to_json` and `from_json`, over the store's JSON helpers (its refusals are serde's words).
# =============================================================================

from json import JsonValue

from hostkeeper_coordinator_store._json import JsonError, ObjectWriter, req_string, struct_object
from hostkeeper_config import debug_str
from hostkeeper_coordinator_xcode.xcode_version import Channel, XcodeId, XcodeRelease, XcodeVersion


struct KeptError(Copyable, Equatable, Movable, Writable):
    """Why a kept release cannot be read as a release: its version is no number, or its channel is none of the three."""

    var text: String
    """The refusal, as the Rust's `String` says it."""

    def __init__(out self, text: String):
        self.text = text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return self.text != other.text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


struct KeptRelease(Copyable, Equatable, Movable, Writable):
    """A release as the files store and the database keep it: the four fields, as text."""

    var version: String
    """The version number."""
    var build: String
    """The build."""
    var channel: String
    """`release`, `beta` or `rc` (`Channel.as_str`)."""
    var requires_macos: String
    """The macOS it requires."""

    def __init__(out self, version: String, build: String, channel: String, requires_macos: String):
        self.version = version.copy()
        self.build = build.copy()
        self.channel = channel.copy()
        self.requires_macos = requires_macos.copy()

    @staticmethod
    def of(release: XcodeRelease) -> Self:
        """The form `release` is kept in."""
        return Self(release.id.version.as_str(), release.id.build, release.channel.as_str(), release.requires_macos)

    def release(self) raises KeptError -> XcodeRelease:
        """The release it keeps. Raises `KeptError` when the version cannot be read or the channel is none of `release`, `beta`
        and `rc`."""
        var version: XcodeVersion
        try:
            version = XcodeVersion.parse(self.version)
        except e:
            raise KeptError(String(e))
        var channel = Channel.of_token(self.channel)
        if not channel:
            raise KeptError(debug_str(self.channel) + " is not a channel of a kept release")
        return XcodeRelease(XcodeId(version^, self.build), channel.value(), self.requires_macos)

    @staticmethod
    def from_json(value: JsonValue, strict: Bool) raises JsonError -> Self:
        """The release `value` keeps, as serde reads the struct: an object whose four members are strings (a member it does
        not know is skipped). Raises `JsonError` in serde's words."""
        var obj = struct_object(value, "struct KeptRelease", "version build channel requires_macos", strict)
        return Self(
            req_string(obj, "version", strict),
            req_string(obj, "build", strict),
            req_string(obj, "channel", strict),
            req_string(obj, "requires_macos", strict),
        )

    def to_json(self) -> JsonValue:
        """The release as serde writes the struct."""
        var w = ObjectWriter(False)
        w.put_string("version", self.version)
        w.put_string("build", self.build)
        w.put_string("channel", self.channel)
        w.put_string("requires_macos", self.requires_macos)
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.version == other.version
            and self.build == other.build
            and self.channel == other.channel
            and self.requires_macos == other.requires_macos
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.to_json().serialize())
