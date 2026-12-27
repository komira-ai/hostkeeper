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
# Not ported (service logic the store does not call): `Registry::put`, `remove`, `get`, `listed`, `private_channels`,
# `entries_of`, `PutError`, `platforms_of`, `repositories_path`, `encode_file`, `parse_file` (the files backend is not
# ported), `put_reason` and `remove_reason`.
# =============================================================================

from encoding import base64_decode, base64_encode
from json import JsonValue

from hostkeeper_proto.release import Repository
from hostkeeper_release.registry import MAX_REPOSITORIES, check_repository, conflict

from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    json_string,
    json_strings,
    json_u64,
    member,
    read_u64,
)
from hostkeeper_coordinator_store.ordered import OrderedMap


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

    def __eq__(self, other: Self) -> Bool:
        return self.generation == other.generation and self.entries == other.entries

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
