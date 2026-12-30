# =============================================================================
# target.mojo -- `target.json`: the sealed copy of the entry a version of a repository installer was staged for.
# =============================================================================
#
# The port of the first half of crates/hostkeeper-daemon/src/target.rs (the other half, the manifest the daemon reads
# from the entry, is `target_manifest.mojo`). A repository version's directory holds no `manifest.toml`: the stage
# writes the entry into the version directory as proto3 canonical JSON, before the seal, so the seal and every check of
# the tree cover it, and from then on the daemon reads the version from that copy, never from a later order.
#
#   * `write` puts `target.json` and the empty `manifest-hook` into a staging directory, each mode 0400, durably.
#   * `read` is the entry a version directory was staged for; none for a directory with no `target.json`.
#   * `to_json` and `from_json` are the proto3 canonical JSON of an entry, by komira's `proto_codec` where the Rust uses
#     `prost-reflect` over the compiled descriptor set.
#
# Deviations from the Rust:
#   * There is no descriptor set to be missing, so the Rust's "the compiled descriptor set has no entry message" error
#     does not exist; `to_json` returns the JSON text, not bytes.
#   * `from_json` is STRICT as `prost-reflect`'s deserializer is (a key no field of the entry has is refused), but the
#     text of the refusal is `proto_codec`'s, not `prost-reflect`'s: a test must not compare it.
#   * `read` refuses a file larger than `MAX_TARGET_BYTES` from its size, before it reads it, and again from the bytes
#     read; Rust reads at most one byte more than the limit. A file that is not UTF-8 is `INVALID` ("stream did not
#     contain valid UTF-8"), where Rust's `serde_json` refuses it with its own text.
#   * A file is made with `openat` and written, `fchmod`ed and synced (`fdatasync`, komira has no `fsync`) in the order
#     the Rust does.
# =============================================================================

from libc.at_calls import OpenFlags, at_cwd, openat
from libc.file_calls import fchmod
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind, FileStat
from proto_codec import decode_json, encode_json

from hostkeeper_proto.release import Target
from hostkeeper_steps._sys import IoError, join, read_text

from hostkeeper_daemon._sys import stat_follow, sync_fd, write_all_fd

comptime MANIFEST_HOOK_FILE = "manifest-hook"
"""The file `write` puts beside `target.json`, empty: the version was staged by a daemon that takes the hook from the
manifest alone, so the older fixed-path hook is never read for it."""

comptime TARGET_FILE = "target.json"
"""The name of the copy of the entry in a repository version's directory."""

comptime MAX_TARGET_BYTES: Int = 1048576
"""The most bytes of `target.json` read: an entry is far smaller (its manifest has at most 64 units and 64 params)."""

comptime DEFAULT_CLEANUP_RETRIES: Int = 3
"""How often `cleanup` is tried again when the entry's hook does not say (`Hook.cleanup_retries` absent)."""

comptime _FILE_MODE: Int = 0o400
"""The mode of both files: root's alone, like the rest of the version."""


struct TargetError(Copyable, Equatable, Movable, Writable):
    """Why `target.json` could not be written or read."""

    comptime IO: Int = 0
    """The file could not be read or written: `target.json: {error}`."""
    comptime INVALID: Int = 1
    """The file is not the JSON of an entry, or is larger than `MAX_TARGET_BYTES`: `target.json is not an entry: {why}`."""

    var kind: Int
    """`IO` or `INVALID`."""
    var text: String
    """What the error writes, the whole of its Display text."""

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    @staticmethod
    def io(error: IoError) -> Self:
        """The error of a file that could not be read or written."""
        return Self(Self.IO, String(TARGET_FILE) + ": " + String(error))

    @staticmethod
    def invalid(why: String) -> Self:
        """The error of a file that is not an entry, for `why`."""
        return Self(Self.INVALID, String(TARGET_FILE) + " is not an entry: " + why)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def to_json(entry: Target) raises TargetError -> String:
    """`entry` as proto3 canonical JSON: camelCase keys, default values left out, 64-bit integers as strings."""
    try:
        return encode_json(entry)
    except e:
        raise TargetError.invalid(String(e))


def from_json(text: String) raises TargetError -> Target:
    """The entry `text` holds, as `to_json` writes it; a key the entry has no field for is refused."""
    try:
        return decode_json[Target](text)
    except e:
        raise TargetError.invalid(String(e))


def _create_new(path: String) raises IoError -> OwnedFd:
    """Makes the file `path`, which must not exist, at mode 0400 and opens it for writing: `create_new(true).mode(0o400)`."""
    try:
        return openat(at_cwd(), path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE, _FILE_MODE)
    except e:
        raise IoError.os(Int(e.code))


def set_read_only(fd: Int32) raises IoError:
    """Sets the mode of the file open as `fd` to 0400, whatever the umask; a descriptor that is not open is `EBADF`."""
    try:
        fchmod(fd, _FILE_MODE)
    except e:
        raise IoError.os(Int(e.code))


def _write_new(path: String, bytes: Span[UInt8, _]) raises IoError:
    """Writes `bytes` to the new file `path`, mode 0400 whatever the umask, and syncs it."""
    var fd = _create_new(path)
    if len(bytes) > 0:
        write_all_fd(fd, bytes)
    set_read_only(fd.raw())
    sync_fd(fd)


def write(stage: String, entry: Target) raises TargetError:
    """Writes `entry` as `target.json` in the staging directory `stage`, and the empty `manifest-hook` beside it, each mode
    0400 (root's alone, like the rest of the version), durably. A file already there is an error: a second write fails and
    keeps the first copy."""
    var json = to_json(entry)
    var empty = List[UInt8]()
    try:
        _write_new(join(stage, TARGET_FILE), json.as_bytes())
        _write_new(join(stage, MANIFEST_HOOK_FILE), Span(empty))
    except e:
        raise TargetError.io(e)


def _too_large() -> TargetError:
    """The error of a file over the limit."""
    return TargetError.invalid("it is larger than " + String(MAX_TARGET_BYTES) + " bytes")


def read_failed(e: IoError) raises TargetError -> Optional[Target]:
    """What a failure to read `target.json` that was there a moment ago comes to: a file that went away meanwhile is no entry
    (`None`), text that is not UTF-8 is `INVALID`, any other failure is `IO`."""
    if e.kind == IoError.NOT_FOUND:
        return None
    if e.kind == IoError.INVALID_DATA and e.errno == 0:
        raise TargetError.invalid(e.message)
    raise TargetError.io(e)


def entry_of_text(text: String) raises TargetError -> Target:
    """The entry the text of a `target.json` holds: `INVALID` when it is longer than `MAX_TARGET_BYTES` (checked again from the
    bytes read, as the size seen before the read can be stale) or not the JSON of an entry."""
    if text.byte_length() > MAX_TARGET_BYTES:
        raise _too_large()
    return from_json(text)


def read(dir: String) raises TargetError -> Optional[Target]:
    """The entry the version directory `dir` was staged for; none when it has no `target.json` (a `hostkeeper-archive`
    version an earlier daemon left). A file larger than `MAX_TARGET_BYTES` or not the JSON of an entry is `INVALID`; any
    other failure to read it (a `dir` under a file included) is `IO`."""
    var path = join(dir, TARGET_FILE)
    var found: Optional[FileStat]
    try:
        found = stat_follow(path)
    except e:
        raise TargetError.io(e)
    if not found:
        return None
    if found.value().kind == FileKind.REGULAR and found.value().size > MAX_TARGET_BYTES:
        raise _too_large()
    var text: String
    try:
        text = read_text(path)
    except e:
        return read_failed(e)
    return Optional[Target](entry_of_text(text))
