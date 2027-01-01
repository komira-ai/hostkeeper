# =============================================================================
# repositories.mojo -- the registry of package repositories the operator keeps on the coordinator.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/repositories.rs, the part the store holds: `Kept` (a repository with the
# registry generation it was last put at) with its hand-written stored form (`to_json`, `from_json`: the keyring and
# the descriptor as standard base64, `access`, `credential_file`, `base_uri` and `descriptor` written only when set, so
# the record of a public repository put without a descriptor is the one the release before wrote), and `Registry` (its
# generation and the repositories by name) with `Registry`'s `new`, which judges a registry read back as a file or a row
# is: at most `MAX_REPOSITORIES`, each entry kept under its own name and at a generation the registry has reached, no
# two entries' channels clashing, and every entry by the rules of `hostkeeper_release`'s `check_repository`.
#
# The refusals of `from_json` and `Registry`'s `new` are Rust's `String` errors, raised as a `JsonError` carrying the text.
#
# Also ported, for the fleet's repository calls: `Registry::put`, `remove`, `get`, `listed`, `private_channels`, `entries_of`,
# `PutError`, `platforms_of`, `put_reason` and `remove_reason`. Not ported: `repositories_path`, `encode_file`, `parse_file`
# (the files backend is not ported).
# =============================================================================

from encoding import base64_decode, base64_encode
from json import JsonValue

from hostkeeper_proto.release import Repository
from hostkeeper_release.descriptor import check_descriptor
from hostkeeper_release.registry import ACCESS_HOSTS, MAX_REPOSITORIES, channels, check_repository, conflict, is_private

from hostkeeper_coordinator_store._debug import debug_str
from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    json_string,
    json_strings,
    json_u64,
    member,
    read_u64,
)
from hostkeeper_coordinator_store.ordered import OrderedMap, OrderedSet, key_less


def _same_repository(a: Repository, b: Repository) -> Bool:
    """Whether the two messages hold the same value in every field."""
    return (
        a.name == b.name
        and a.kind == b.kind
        and a.uri == b.uri
        and a.suites == b.suites
        and a.components == b.components
        and a.fingerprints == b.fingerprints
        and a.keyring == b.keyring
        and a.access == b.access
        and a.credential_file == b.credential_file
        and a.descriptor == b.descriptor
        and a.base_uri == b.base_uri
    )


def _field(obj: JsonValue, key: String) raises JsonError -> Optional[JsonValue]:
    """The member `key` of `obj` (the last when it is named twice), none when `obj` is no object or has none."""
    if not obj.is_object():
        return Optional[JsonValue]()
    return member(obj, key, False)


def _text(stored: JsonValue, key: String) raises JsonError -> String:
    """The string member `key`, or `no <key>` when it is absent or not a string."""
    var found = _field(stored, key)
    if not found or not found.value().is_string():
        raise JsonError(String("no ") + key)
    return found.value().text.copy()


def _optional(stored: JsonValue, key: String) raises JsonError -> String:
    """The string member `key`, empty when absent, or `<key> is not text` when it is not a string."""
    var found = _field(stored, key)
    if not found:
        return String()
    if not found.value().is_string():
        raise JsonError(key + " is not text")
    return found.value().text.copy()


def _texts(stored: JsonValue, key: String) raises JsonError -> List[String]:
    """The array member `key` of strings, or `no <key>` when it is absent or not an array, or
    `<key> holds a value that is not text`."""
    var found = _field(stored, key)
    if not found or not found.value().is_array():
        raise JsonError(String("no ") + key)
    var array = found.take()
    var out = List[String]()
    for i in range(array.array_len()):
        var item = JsonValue.null()
        try:
            item = array.element_at(i)
        except:
            pass
        if not item.is_string():
            raise JsonError(key + " holds a value that is not text")
        out.append(item.text.copy())
    return out^


def _decoded(text: String, what: String) raises JsonError -> List[UInt8]:
    """`text` as standard base64, or `a <what> that is not base64`."""
    try:
        return base64_decode(text)
    except:
        raise JsonError(String("a ") + what + " that is not base64")


@fieldwise_init
struct Kept(Copyable, Equatable, Movable):
    """A repository as the registry keeps it."""

    var repository: Repository
    """The repository, with its keyring."""
    var generation: UInt64
    """The registry's generation when it was last put."""

    def to_json(self) -> JsonValue:
        """The record as it is stored: `{"generation": n, "repository": {...}}`, the keyring as standard base64.
        `access`, `credential_file`, `base_uri` and `descriptor` (standard base64) are written only when set."""
        var repository = ObjectWriter(True)
        repository.put("name", json_string(self.repository.name))
        repository.put("kind", json_string(self.repository.kind))
        repository.put("uri", json_string(self.repository.uri))
        repository.put("suites", json_strings(self.repository.suites))
        repository.put("components", json_strings(self.repository.components))
        repository.put("fingerprints", json_strings(self.repository.fingerprints))
        repository.put("keyring", json_string(base64_encode(self.repository.keyring)))
        if self.repository.access.byte_length() > 0:
            repository.put("access", json_string(self.repository.access))
        if self.repository.credential_file.byte_length() > 0:
            repository.put("credential_file", json_string(self.repository.credential_file))
        if self.repository.base_uri.byte_length() > 0:
            repository.put("base_uri", json_string(self.repository.base_uri))
        if len(self.repository.descriptor) > 0:
            repository.put("descriptor", json_string(base64_encode(self.repository.descriptor)))
        var record = ObjectWriter(True)
        record.put("generation", json_u64(self.generation))
        record.put("repository", repository^.build())
        return record^.build()

    @staticmethod
    def from_json(value: JsonValue) raises JsonError -> Self:
        """The record stored as `value`, judged by `check_repository`. `access`, `credential_file`, `base_uri` and
        `descriptor` are optional: absent, they are empty. The error is Rust's text: `no generation`,
        `no repository`, `no <key>`, `<key> is not text`, `<key> holds a value that is not text`,
        `a keyring that is not base64`, `a descriptor that is not base64`, or the rule of the registry the entry
        breaks."""
        var generation = UInt64(0)
        var stored_generation = _field(value, "generation")
        if not stored_generation:
            raise JsonError("no generation")
        try:
            generation = read_u64(stored_generation.take())
        except:
            raise JsonError("no generation")
        var stored = _field(value, "repository")
        if not stored:
            raise JsonError("no repository")
        var found = stored.take()
        var name = _text(found, "name")
        var kind = _text(found, "kind")
        var uri = _text(found, "uri")
        var suites = _texts(found, "suites")
        var components = _texts(found, "components")
        var fingerprints = _texts(found, "fingerprints")
        var keyring = _decoded(_text(found, "keyring"), "keyring")
        var access = _optional(found, "access")
        var credential_file = _optional(found, "credential_file")
        var descriptor = _decoded(_optional(found, "descriptor"), "descriptor")
        var base_uri = _optional(found, "base_uri")
        var repository = Repository(
            name^,
            kind^,
            uri^,
            suites^,
            components^,
            fingerprints^,
            keyring^,
            access^,
            credential_file^,
            descriptor^,
            base_uri^,
        )
        try:
            check_repository(repository)
        except e:
            raise JsonError(String(e))
        return Self(repository^, generation)

    def __eq__(self, other: Self) -> Bool:
        return self.generation == other.generation and _same_repository(self.repository, other.repository)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct PutError(Copyable, Equatable, Movable, Writable):
    """Why a repository cannot be put: `CONFLICT` (one of its channels is another repository's) or `CAPACITY` (the registry
    holds `MAX_REPOSITORIES` and this is a new name)."""

    comptime CONFLICT: UInt8 = 0
    comptime CAPACITY: UInt8 = 1

    var kind: UInt8
    var channel: String
    """For `CONFLICT`, the channel."""

    def __init__(out self, kind: UInt8, var channel: String):
        self.kind = kind
        self.channel = channel^

    @staticmethod
    def conflict(channel: String) -> Self:
        """`the channel <channel:?> is a channel of another repository`."""
        return Self(Self.CONFLICT, channel.copy())

    @staticmethod
    def capacity() -> Self:
        """`the registry holds 16 repositories`."""
        return Self(Self.CAPACITY, String())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.channel == other.channel

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.CONFLICT:
            writer.write("the channel ", debug_str(self.channel), " is a channel of another repository")
        else:
            writer.write("the registry holds ", MAX_REPOSITORIES, " repositories")


struct Registry(Copyable, Equatable, Movable):
    """The registry: its generation, and the repositories by name."""

    var generation: UInt64
    """0 until the first change; one more at each."""
    var entries: OrderedMap[Kept]
    """The repositories by name."""

    def __init__(out self):
        """The empty registry at generation 0 (`Registry::default`)."""
        self.generation = 0
        self.entries = OrderedMap[Kept]()

    @staticmethod
    def new(generation: UInt64, var entries: OrderedMap[Kept]) raises JsonError -> Self:
        """The registry of `generation` holding `entries`, judged as a file or a row read back is. The error is
        Rust's text: `more than 16 repositories`, `<name> holds the repository <other>`,
        `<name> is at generation <n>, past the registry's <generation>`, or
        `<name>: the channel <channel> is another's too`."""
        if len(entries) > MAX_REPOSITORIES:
            raise JsonError(String("more than ") + String(MAX_REPOSITORIES) + " repositories")
        var all = List[Repository]()
        for i in range(len(entries)):
            all.append(entries.value_at(i).repository.copy())
        for i in range(len(entries)):
            var name = entries.key_at(i)
            var kept = entries.value_at(i)
            if name != kept.repository.name:
                raise JsonError(name + " holds the repository " + kept.repository.name)
            if kept.generation > generation:
                raise JsonError(
                    name + " is at generation " + String(kept.generation) + ", past the registry's " + String(generation)
                )
            var channel = conflict(kept.repository, all)
            if channel:
                raise JsonError(name + ": the channel " + channel.value() + " is another's too")
        var registry = Self()
        registry.generation = generation
        registry.entries = entries^
        return registry^

    def get(self, name: String) -> Optional[Kept]:
        """The repository `name` with its generation, if the registry holds it."""
        return self.entries.get(name)

    def listed(self) -> List[Kept]:
        """Every repository, by name."""
        var out = List[Kept]()
        for i in range(len(self.entries)):
            out.append(self.entries.value_at(i))
        return out^

    def private_channels(self) -> List[String]:
        """The channels of the private repositories, sorted, each once."""
        var seen = OrderedSet()
        for i in range(len(self.entries)):
            var kept = self.entries.value_at(i)
            if not is_private(kept.repository):
                continue
            var own = channels(kept.repository)
            for j in range(len(own)):
                _ = seen.insert(own[j])
        return seen.keys()

    def put(self, var repository: Repository) raises PutError -> Self:
        """The registry with `repository` put, at one generation more: refused when a channel of it is another's, or when
        the registry is full and the name is new."""
        var others = List[Repository]()
        for i in range(len(self.entries)):
            others.append(self.entries.value_at(i).repository.copy())
        var channel = conflict(repository, others)
        if channel:
            raise PutError.conflict(channel.value())
        if len(self.entries) >= MAX_REPOSITORIES and not self.entries.contains(repository.name):
            raise PutError.capacity()
        var next = self.copy()
        next.generation += 1
        var name = repository.name.copy()
        _ = next.entries.insert(name, Kept(repository^, next.generation))
        return next^

    def remove(self, name: String) -> Optional[Self]:
        """The registry without `name`, at one generation more; none when it holds no such repository."""
        var next = self.copy()
        var gone = next.entries.remove(name)
        if not gone:
            return Optional[Self]()
        next.generation += 1
        return Optional[Self](next^)

    def entries_of(self, names: List[String]) -> Optional[List[Repository]]:
        """The repositories named `names`, sorted by name, each once; none when any is not held."""
        var out = List[Repository]()
        for i in range(len(names)):
            var kept = self.entries.get(names[i])
            if not kept:
                return Optional[List[Repository]]()
            var at = len(out)
            var present_ = False
            for j in range(len(out)):
                if out[j].name == names[i]:
                    present_ = True
                    break
                if key_less(names[i], out[j].name):
                    at = j
                    break
            if not present_:
                out.insert(at, kept.value().repository.copy())
        return Optional[List[Repository]](out^)

    def __eq__(self, other: Self) -> Bool:
        return self.generation == other.generation and self.entries == other.entries

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def platforms_of(repository: Repository) -> List[String]:
    """The platforms a repository's descriptor names, a private repository's without the macOS ones; both Linux platforms
    for a descriptor that cannot be read."""
    var platforms = List[String]()
    var parsed: List[String]
    try:
        parsed = check_descriptor(repository.descriptor.copy()).platforms()
    except:
        platforms.append(String("linux-x86_64"))
        platforms.append(String("linux-arm64"))
        return platforms^
    if is_private(repository):
        for i in range(len(parsed)):
            if not parsed[i].startswith("macos-"):
                platforms.append(parsed[i].copy())
        return platforms^
    return parsed^


def put_reason(why: String, repository: Repository) -> String:
    """The audit reason of a put: `<why>: <name> <uri> suites <suites> fingerprints <fingerprints>`, with the access and the
    credential file of a private repository after it."""
    var private = String()
    if is_private(repository):
        private = String(" access ") + ACCESS_HOSTS + " credential " + repository.credential_file
    return (
        why
        + ": "
        + repository.name
        + " "
        + repository.uri
        + " suites "
        + String(",").join(repository.suites)
        + " fingerprints "
        + String(",").join(repository.fingerprints)
        + private
    )


def remove_reason(why: String, name: String) -> String:
    """The audit reason of a remove: `<why>: <name>`."""
    return why + ": " + name
