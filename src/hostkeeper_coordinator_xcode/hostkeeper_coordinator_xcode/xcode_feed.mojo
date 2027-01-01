# =============================================================================
# xcode_feed.mojo -- the list of Xcode releases: its parse, the release the alerts wait for, and the list's address.
# =============================================================================
#
# Ports the pure part of crates/hostkeeper-coordinator/src/xcode_feed.rs. The coordinator reads a public list of Xcode releases
# once a day, keeps what it read and compares it with what its Xcode store holds. A release (not a beta, not a release
# candidate) newer than any the store holds raises the warning alert `xcode_release_waiting` (`waiting`), which clears when the
# store holds it. Of each entry `parse` takes four fields (the version, the build, the release type and the macOS it requires)
# and never a file or a link.
#
# Differences from the Rust: the times are seconds (`FEED_EVERY_SECS`, `FEED_WITHIN_SECS`); `FeedError.NOT_LIST` carries
# komira's text for a body that is not JSON (and `the body is not UTF-8 text` for bytes that are not text), not serde_json's;
# `FeedUrlError.URL` carries the text of the `OriginUrlError` it wraps; `waiting` takes its lists by value and returns a copy.
#
# Not here: `KnownReleases`, `XcodeHeld` and `Xcode` (xcode_known.mojo, xcode_state.mojo), and the read of the list over an origin and
# the job that runs it (xcode_read.mojo). Not ported (step H14's): `read_every`, the timer of the job.
# =============================================================================

from json import JsonValue

from hostkeeper_config import debug_str
from hostkeeper_coordinator_groups.origin_url import OriginUrl
from hostkeeper_coordinator_groups.text_bytes import is_utf8, text_of
from hostkeeper_coordinator_store._json import expect_object, parse_document, present, read_array, read_string
from hostkeeper_coordinator_xcode.xcode_version import Channel, XcodeId, XcodeRelease, XcodeVersion


comptime FEED_EVERY_SECS: UInt64 = 86_400
"""The period of the job `xcode-feed`: a day, in seconds."""

comptime MAX_FEED_BYTES: Int = 8 * 1024 * 1024
"""The most bytes of the list read: the whole list is about 400 KiB."""

comptime FEED_WITHIN_SECS: Int = 60
"""How long a read of the list may take, in seconds: the connection, the answer and the body."""


struct FeedError(Copyable, Equatable, Movable, Writable):
    """Why the list could not be read or used."""

    comptime NOT_LIST: UInt8 = 0
    """The body is not a JSON array of objects."""
    comptime EMPTY: UInt8 = 1
    """No entry of the list could be read."""
    comptime READ: UInt8 = 2
    """The read of the list failed."""
    comptime KEEP: UInt8 = 3
    """The list read could not be kept."""

    var kind: UInt8
    var why: String
    """What `NOT_LIST`, `READ` and `KEEP` carry: the reason. Empty for `EMPTY`."""

    def __init__(out self, kind: UInt8, why: String):
        self.kind = kind
        self.why = why.copy()

    @staticmethod
    def empty() -> Self:
        """`EMPTY`: no entry could be read."""
        return Self(Self.EMPTY, "")

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NOT_LIST:
            writer.write("the list is not a JSON array of releases: ", self.why)
        elif self.kind == Self.EMPTY:
            writer.write("the list holds no entry with a version, a build, a release type and a macOS")
        elif self.kind == Self.READ:
            writer.write("the list could not be read: ", self.why)
        else:
            writer.write("the list could not be kept: ", self.why)


struct Parsed(Copyable, Movable):
    """What `parse` read of a list."""

    var releases: List[XcodeRelease]
    """The entries read, newest first, each once."""
    var skipped: Int
    """How many entries were left out: one without a field `parse` takes, with a field it cannot read, or with a release type
    it does not know."""

    def __init__(out self, var releases: List[XcodeRelease], skipped: Int):
        self.releases = releases^
        self.skipped = skipped


def _fits(text: String) -> Bool:
    """Whether `text` is 1 to 32 bytes of letters, digits and dots: a build or a macOS version the alerts may show."""
    var bytes = text.as_bytes()
    if len(bytes) == 0 or len(bytes) > 32:
        return False
    for i in range(len(bytes)):
        var b = Int(bytes[i])
        var alphanumeric = (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122)
        if not alphanumeric and b != 46:
            return False
    return True


def _entry(entry: JsonValue) raises -> Optional[XcodeRelease]:
    """The entry `entry` as a release: none when a field is missing, its release type is not exactly one this build knows, or
    a field fails a check; raises for a field of the wrong type (which the caller reads as none too)."""
    var version = present(entry, "version", False)
    if not version:
        return Optional[XcodeRelease]()
    expect_object(version.value(), "struct EntryVersion")
    var number = present(version.value(), "number", False)
    var build = present(version.value(), "build", False)
    var kinds = present(version.value(), "release", False)
    var requires = present(entry, "requires", False)
    if not number or not build or not kinds or not requires:
        return Optional[XcodeRelease]()
    var parsed = XcodeVersion.parse(String(read_string(number.value()).strip()))
    var build_text = String(read_string(build.value()).strip())
    expect_object(kinds.value(), "a map")
    var names = List[String]()
    for i in range(kinds.value().num_members()):
        var name = kinds.value().key_at(i)
        var seen = False
        for j in range(len(names)):
            if names[j] == name:
                seen = True
        if not seen:
            names.append(name^)
    if len(names) != 1:
        return Optional[XcodeRelease]()
    var channel = Channel.of_feed(names[0])
    if not channel:
        return Optional[XcodeRelease]()
    var requires_text = String(read_string(requires.value()).strip())
    if not _fits(build_text) or not _fits(requires_text):
        return Optional[XcodeRelease]()
    return Optional[XcodeRelease](XcodeRelease(XcodeId(parsed^, build_text), channel.value(), requires_text))


def _release_of(entry: JsonValue) -> Optional[XcodeRelease]:
    """`_entry`, with an entry that cannot be read (a field of the wrong type, a version that is no number) as none."""
    try:
        return _entry(entry)
    except:
        return Optional[XcodeRelease]()


def _entries(body: List[UInt8]) raises FeedError -> List[JsonValue]:
    """The entries of the list `body`: a JSON array of objects. Raises `FeedError.NOT_LIST` for anything else."""
    if not is_utf8(body):
        raise FeedError(FeedError.NOT_LIST, "the body is not UTF-8 text")
    try:
        var elements = read_array(parse_document(text_of(body)))
        for i in range(len(elements)):
            expect_object(elements[i], "a map")
        return elements^
    except e:
        raise FeedError(FeedError.NOT_LIST, e.text)


def parse(body: List[UInt8]) raises FeedError -> Parsed:
    """The releases of the list `body` (the Xcode Releases site's `data.json`): of each entry its version's `number`, its
    `build`, the one key of its `release`, and `requires`, and nothing else; each trimmed. A build and a macOS are 1 to 32 of
    letters, digits and dots. An entry that lacks one, or whose release type is not `release`, `beta`, `dp`, `rc`, `gm` or
    `gmSeed`, is left out and counted. The releases are newest first, each once. Raises `FeedError`: `NOT_LIST` when the body is
    not a JSON array of objects, `EMPTY` when no entry could be read."""
    var entries = _entries(body)
    var total = len(entries)
    var releases = List[XcodeRelease]()
    for i in range(total):
        var release = _release_of(entries[i])
        if not release:
            continue
        # Newest first: the insertion point keeps the list ordered, and an entry equal to its neighbour is not kept twice.
        var at = len(releases)
        while at > 0 and releases[at - 1].compare(release.value()) < 0:
            at -= 1
        if at > 0 and releases[at - 1] == release.value():
            continue
        releases.insert(at, release.take())
    var read = len(releases)
    if read == 0:
        raise FeedError.empty()
    return Parsed(releases^, total - read)


def waiting(known: List[XcodeRelease], held: List[XcodeId]) -> Optional[XcodeRelease]:
    """The newest release of `known` (of the channel `Channel.RELEASE`: never a beta or a release candidate) when no Xcode of
    `held` is as new: the one the coordinator waits for the store to hold. None when `known` holds no release, or the store
    holds it or a newer one."""
    var newest = Optional[XcodeRelease]()
    for i in range(len(known)):
        if known[i].channel.kind != Channel.RELEASE:
            continue
        if not newest or known[i].id.compare(newest.value().id) >= 0:
            newest = Optional[XcodeRelease](known[i].copy())
    if not newest:
        return newest^
    for i in range(len(held)):
        if held[i].compare(newest.value().id) >= 0:
            return Optional[XcodeRelease]()
    return newest^


def waiting_message(release: XcodeRelease) -> String:
    """The text of the alert `xcode_release_waiting` for `release`."""
    return (
        String("Xcode ")
        + String(release.id.version)
        + " ("
        + release.id.build
        + "), which requires macOS "
        + release.requires_macos
        + " or later, is released and the coordinator's Xcode store holds no release as new: add it from a Mac signed in to the"
        + " Apple developer account with `hk xcode add "
        + String(release.id.version)
        + "`"
    )


struct FeedUrlError(Copyable, Equatable, Movable, Writable):
    """Why `--xcode-feed-url` is refused."""

    comptime URL: UInt8 = 0
    """Not an `https://` URL of a host, without a user, a query or a fragment."""
    comptime NO_FILE: UInt8 = 1
    """No file at the end of the path."""

    var kind: UInt8
    var text: String
    """The address that was refused."""
    var why: String
    """For `URL`: the text of the `OriginUrlError` the address was refused with."""

    def __init__(out self, kind: UInt8, text: String, why: String):
        self.kind = kind
        self.text = text.copy()
        self.why = why.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.URL:
            writer.write(self.why)
        else:
            writer.write(debug_str(self.text), " names no file: the list's address ends with its file's name")


def _check_origin(checked: String, text: String) raises FeedUrlError:
    """Refuses `text` (the address) unless `checked` (the address, or its base) is an origin's base URL."""
    try:
        _ = OriginUrl.parse(checked)
    except e:
        raise FeedUrlError(FeedUrlError.URL, text, String(e))


struct FeedUrl(Copyable, Equatable, Movable, Writable):
    """The address of the list (`--xcode-feed-url`): an `https://` URL of a file, as the origin client reads it
    (`repository_origin.read_file`): the base and the file."""

    var _base: String
    var _file: String

    def __init__(out self, base: String, file: String):
        self._base = base.copy()
        self._file = file.copy()

    @staticmethod
    def parse(text: String) raises FeedUrlError -> Self:
        """`text` as the list's address: `https://<host>[:<port>]/[<path>/]<file>`. Raises `FeedUrlError`: `URL` for an address
        that is not an `https://` base (a user, a query, a fragment, another scheme, no host), `NO_FILE` for one whose path ends
        with a `/` or is empty."""
        _check_origin(text, text)
        var scheme = text.find("://").or_else(-1)
        var after = String(text[byte = scheme + 3 :])
        var slash = after.find("/").or_else(-1)
        if slash < 0:
            raise FeedUrlError(FeedUrlError.NO_FILE, text, "")
        var path = String(after[byte = slash + 1 :])
        var bytes = path.as_bytes()
        var file = path.copy()
        for i in range(len(bytes)):
            if bytes[len(bytes) - 1 - i] == 47:
                file = String(path[byte = len(bytes) - i :])
                break
        if file.byte_length() == 0:
            raise FeedUrlError(FeedUrlError.NO_FILE, text, "")
        var base = String(text[byte = : text.byte_length() - file.byte_length() - 1])
        _check_origin(base, text)
        return Self(base, file)

    def base(self) -> String:
        """The base URL the origin client reads under."""
        return self._base.copy()

    def file(self) -> String:
        """The file under the base."""
        return self._file.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._base == other._base and self._file == other._file

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._base, "/", self._file)
