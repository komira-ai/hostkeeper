# =============================================================================
# test_types_repositories.mojo -- the registry of package repositories, as the store reads and writes its records.
# =============================================================================
#
# The port of the tests of crates/hostkeeper-coordinator/src/repositories_tests.rs that exercise what repositories.mojo
# ports: a_record_is_read_back_as_it_was_stored, a_record_that_does_not_read_is_refused_by_reason,
# a_registry_read_back_is_judged_as_a_put_judges_it, previous_release_parses_a_record_with_descriptor_fields (the
# frozen reader of the release before is written again here; the registry file it also encodes is not ported),
# a_record_without_descriptor_fields_is_byte_identical_to_the_previous_release, and
# a_record_with_a_descriptor_that_does_not_read_is_refused. The keyrings are built by hand as repositories_support.rs
# builds them, the fingerprint is the one `keyring_keys` reads from the keyring.
#
# Also ported, with the put, remove, entries_of, put_reason, remove_reason and platforms_of the fleet's repository calls
# need: a_put_raises_the_generation_and_refuses_a_clash_and_a_seventeenth,
# a_remove_raises_the_generation_and_an_unknown_name_is_none, the_entries_of_a_set_of_names_are_sorted_once_each_and_none_when_one_is_missing,
# the_audit_reasons_name_the_repository_and_what_it_was_put_as, the_platforms_of_an_entry_are_its_descriptors, and two tests
# written for the port: the_private_channels_are_the_channels_of_the_private_entries and the_put_errors_say_what_refused_the_put.
#
# Skipped, because they test logic that is not ported: the_repositories_file_is_written_as_this_text_and_read_back,
# a_repositories_file_that_is_none_is_refused_by_reason (the repositories file).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from encoding import base64_encode
from json import JsonValue

from hostkeeper_proto.release import Repository
from hostkeeper_release.keyring import keyring_keys

from hostkeeper_coordinator_store._json import JsonError, ObjectWriter, json_string, parse_document, write_text
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.repositories import (
    Kept,
    PutError,
    Registry,
    platforms_of,
    put_reason,
    remove_reason,
)


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    var raw = text.as_bytes()
    for i in range(len(raw)):
        out.append(raw[i])
    return out^


def _keyring(seed: UInt8) -> List[UInt8]:
    """A keyring of one public key whose body is made from `seed`: one packet, tag 6, of a version 4 key."""
    var out = List[UInt8]()
    out.append(0xC6)
    out.append(14)
    out.append(4)
    out.append(0)
    out.append(0)
    out.append(0)
    out.append(1)
    out.append(22)
    for _ in range(8):
        out.append(seed)
    return out^


def _fingerprint(keyring: List[UInt8]) raises -> String:
    return keyring_keys(keyring)[0].fingerprint


def _list(*items: String) -> List[String]:
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i])
    return out^


def _repository(name: String, uri: String, suites: List[String], seed: UInt8) raises -> Repository:
    var keyring = _keyring(seed)
    var fingerprints = List[String]()
    fingerprints.append(_fingerprint(keyring))
    return Repository(
        name,
        "apt",
        uri,
        suites.copy(),
        _list("main"),
        fingerprints^,
        keyring^,
        "",
        "",
        List[UInt8](),
        "",
    )


def _komira(seed: UInt8) raises -> Repository:
    return _repository("komira", "https://packages.example.com/apt", _list("testing", "stable"), seed)


def _kept(repository: Repository, generation: UInt64) -> Kept:
    return Kept(repository.copy(), generation)


def _refused(value: JsonValue) raises -> String:
    var why = String("accepted")
    try:
        _ = Kept.from_json(value)
    except e:
        why = String(e)
    return why


def _without(obj: JsonValue, key: String) raises -> JsonValue:
    """`obj` without the member `key`."""
    var out = ObjectWriter(False)
    for i in range(obj.num_members()):
        if obj.key_at(i) != key:
            out.put(obj.key_at(i), obj.value_at(i))
    return out^.build()


def _with(obj: JsonValue, key: String, value: JsonValue) raises -> JsonValue:
    """`obj` with the member `key` set to `value` (added when it had none)."""
    var out = ObjectWriter(True)
    for i in range(obj.num_members()):
        out.put(obj.key_at(i), obj.value_at(i))
    out.put(key, value.copy())
    return out^.build()


def _in_repository(record: JsonValue, key: String, value: Optional[JsonValue]) raises -> JsonValue:
    """`record` with the member `key` of its repository set to `value`, or removed when none."""
    var inner = record.get("repository")
    if value:
        inner = _with(inner, key, value.value())
    else:
        inner = _without(inner, key)
    return _with(record, "repository", inner)


def _descriptor_text(seed: UInt8) raises -> String:
    return (
        String('{"version":1,"channels":["testing","stable"],"key":{"keyring":"apt/key.gpg","fingerprints":["')
        + _fingerprint(_keyring(seed))
        + '"]},"formats":{"apt":{"path":"apt","components":["main"]}}}'
    )


def _described() raises -> Repository:
    """A repository as `Add` makes it from a descriptor: `komira(1)` with its descriptor and base URL."""
    var entry = _komira(1)
    entry.base_uri = "https://packages.example.com"
    entry.descriptor = _bytes(_descriptor_text(1))
    return entry^


def _b64(bytes: List[UInt8]) -> String:
    return base64_encode(bytes)


# Proves a record is stored as its generation and its repository, the keyring as standard base64, and read back
# equal; a record whose entry breaks a rule of the registry is refused with that rule's words.
# Catches a record stored in another shape, a keyring that does not survive the text, an entry read back without the
# checks a `Put` makes.
def test_a_record_is_read_back_as_it_was_stored() raises:
    var stored = _kept(_komira(1), 3)
    var json = stored.to_json()
    assert_equal(json.get("generation").text, "3")
    assert_equal(json.get("repository").get("name").text, "komira")
    assert_equal(json.get("repository").get("suites").array_len(), 2)
    assert_equal(json.get("repository").get("suites").element_at(0).text, "testing")
    assert_equal(json.get("repository").get("suites").element_at(1).text, "stable")
    assert_equal(json.get("repository").get("keyring").text, _b64(_komira(1).keyring))
    assert_true(Kept.from_json(json) == stored)
    assert_false(Kept.from_json(json) != stored)

    var bad = _komira(1)
    bad.kind = "rpm"
    assert_equal(_refused(_kept(bad, 1).to_json()), 'the kind "rpm" is not "apt"')


# Proves each way a stored record can be wrong is refused by its own words: no generation, no repository, a field
# missing, a list holding a number, and a keyring that is not base64.
# Catches a record with a field missing read as a default, which a row could hold after a manual edit.
def test_a_record_that_does_not_read_is_refused_by_reason() raises:
    var good = _kept(_komira(1), 1).to_json()
    assert_equal(_refused(_without(good, "generation")), "no generation")
    assert_equal(_refused(_without(good, "repository")), "no repository")
    var fields = _list("name", "kind", "uri", "suites", "components", "fingerprints", "keyring")
    for i in range(len(fields)):
        assert_equal(_refused(_in_repository(good, fields[i], Optional[JsonValue]())), String("no ") + fields[i])
    assert_equal(
        _refused(_in_repository(good, "components", Optional[JsonValue](parse_document("[1]")))),
        "components holds a value that is not text",
    )
    assert_equal(
        _refused(_in_repository(good, "keyring", Optional[JsonValue](json_string("not base64!")))),
        "a keyring that is not base64",
    )
    # Not an object, a generation that is no u64, a field of the wrong type, an optional field that is not text.
    assert_equal(_refused(parse_document("5")), "no generation")
    assert_equal(_refused(_with(good, "generation", json_string("1"))), "no generation")
    assert_equal(_refused(_with(good, "generation", parse_document("-1"))), "no generation")
    assert_equal(_refused(_with(good, "repository", parse_document("[]"))), "no name")
    assert_equal(
        _refused(_in_repository(good, "name", Optional[JsonValue](parse_document("7")))),
        "no name",
    )
    assert_equal(
        _refused(_in_repository(good, "suites", Optional[JsonValue](json_string("stable")))),
        "no suites",
    )
    assert_equal(
        _refused(_in_repository(good, "access", Optional[JsonValue](parse_document("null")))),
        "access is not text",
    )
    assert_equal(
        _refused(_in_repository(good, "credential_file", Optional[JsonValue](parse_document("1")))),
        "credential_file is not text",
    )
    assert_equal(
        _refused(_in_repository(good, "base_uri", Optional[JsonValue](parse_document("[]")))),
        "base_uri is not text",
    )


def _registry_refused(generation: UInt64, var entries: OrderedMap[Kept]) raises -> String:
    var why = String("accepted")
    try:
        _ = Registry.new(generation, entries^)
    except e:
        why = String(e)
    return why


# Proves a registry is refused past 16 repositories, for an entry kept under another name, for an entry at a
# generation past the registry's, and for two entries whose channels clash; one that breaks none is read.
# Catches a registry read back that a `Put` could not have made.
def test_a_registry_read_back_is_judged_as_a_put_judges_it() raises:
    var sixteen = OrderedMap[Kept]()
    for n in range(16):
        var name = String("repo-") + String(n)
        _ = sixteen.insert(name, _kept(_repository(name, "https://packages.example.com/a", _list("stable"), 1), 1))
    var registry = Registry.new(1, sixteen.copy())
    assert_equal(len(registry.entries), 16)
    assert_equal(registry.generation, 1)
    var seventeen = sixteen.copy()
    _ = seventeen.insert(
        "repo-x", _kept(_repository("repo-x", "https://packages.example.com/a", _list("stable"), 1), 1)
    )
    assert_equal(_registry_refused(1, seventeen^), "more than 16 repositories")

    var renamed = OrderedMap[Kept]()
    _ = renamed.insert("other", _kept(_komira(1), 1))
    assert_equal(_registry_refused(1, renamed^), "other holds the repository komira")

    var ahead = OrderedMap[Kept]()
    _ = ahead.insert("komira", _kept(_komira(1), 5))
    assert_equal(_registry_refused(4, ahead^), "komira is at generation 5, past the registry's 4")

    var clash = OrderedMap[Kept]()
    _ = clash.insert("a", _kept(_repository("a", "https://packages.example.com/a", _list("b-c"), 1), 1))
    _ = clash.insert("a-b", _kept(_repository("a-b", "https://packages.example.com/b", _list("c"), 2), 1))
    assert_equal(_registry_refused(1, clash^), "a: the channel a-b-c is another's too")


# Proves the empty registry is generation 0 with no repository, and two registries are equal when their generation
# and their repositories are.
# Catches a default registry that is not empty, an equality that ignores the generation or an entry.
def test_the_empty_registry_and_the_equality_of_registries() raises:
    var empty = Registry()
    assert_equal(empty.generation, 0)
    assert_equal(len(empty.entries), 0)
    var entries = OrderedMap[Kept]()
    _ = entries.insert("komira", _kept(_komira(1), 1))
    var one = Registry.new(1, entries.copy())
    assert_true(one == Registry.new(1, entries.copy()))
    assert_true(one != empty)
    assert_true(one != Registry.new(2, entries.copy()))
    var other = OrderedMap[Kept]()
    _ = other.insert("komira", _kept(_komira(2), 1))
    assert_true(one != Registry.new(1, other^))
    assert_true(_kept(_komira(1), 1) != _kept(_komira(1), 2))
    var changed = _komira(1)
    changed.access = "x"
    assert_true(_kept(_komira(1), 1) != _kept(changed, 1))


def _previous_text(stored: JsonValue, key: String) raises -> String:
    var found = stored.get(key)
    if not found.is_string():
        raise Error(String("no ") + key)
    return found.text.copy()


def _previous_texts(stored: JsonValue, key: String) raises -> List[String]:
    var out = List[String]()
    var found = stored.get(key)
    for i in range(found.array_len()):
        out.append(found.element_at(i).text.copy())
    return out^


# The release before's reading of a stored record, frozen: the named keys it knows (`name`, `kind`, `uri`, `suites`,
# `components`, `fingerprints`, `keyring`, `access`, `credential_file`) and no other, then the rules of the registry on
# the entry it made. It is what "an older coordinator starts on the data" is judged by.
def _previous_release_reads(record: JsonValue) raises -> Repository:
    from encoding import base64_decode
    from hostkeeper_release.registry import check_repository

    var stored = record.get("repository")
    var access = String()
    if stored.has("access"):
        access = _previous_text(stored, "access")
    var credential_file = String()
    if stored.has("credential_file"):
        credential_file = _previous_text(stored, "credential_file")
    var repository = Repository(
        _previous_text(stored, "name"),
        _previous_text(stored, "kind"),
        _previous_text(stored, "uri"),
        _previous_texts(stored, "suites"),
        _previous_texts(stored, "components"),
        _previous_texts(stored, "fingerprints"),
        base64_decode(_previous_text(stored, "keyring")),
        access^,
        credential_file^,
        List[UInt8](),
        "",
    )
    check_repository(repository)
    return repository^


# Proves a record `to_json` wrote for an entry added from a descriptor (the descriptor as standard base64 and the
# base URL) is read by the release before, which names the keys it knows only: it starts on the data and gets the apt
# entry, as it was before the descriptor; this build reads the record back equal.
# Catches a stored key that would stop the release before from starting (a format change that is not additive), or a
# record this build cannot read back.
def test_previous_release_parses_a_record_with_descriptor_fields() raises:
    var entry = _described()
    var stored = _kept(entry, 4)
    var record = stored.to_json()
    assert_equal(record.get("repository").get("base_uri").text, "https://packages.example.com")
    assert_equal(record.get("repository").get("descriptor").text, _b64(entry.descriptor))
    var older = _previous_release_reads(record)
    var expected = entry.copy()
    expected.descriptor = List[UInt8]()
    expected.base_uri = String()
    assert_true(_kept(older, 4) == _kept(expected, 4))
    assert_true(Kept.from_json(record) == stored)


# Proves the record of an entry put without a descriptor is the one the release before wrote, byte for byte: the
# generation and the nine fields it knew and no `descriptor` or `base_uri` key; a private one adds `access` and
# `credential_file` as before.
# Catches a new key written for every entry, which would make a rollback read a changed file.
def test_a_record_without_descriptor_fields_is_byte_identical_to_the_previous_release() raises:
    var record = _kept(_komira(1), 3).to_json()
    var expected = (
        String('{"generation":3,"repository":{"components":["main"],"fingerprints":["')
        + _fingerprint(_keyring(1))
        + '"],"keyring":"'
        + _b64(_keyring(1))
        + '","kind":"apt","name":"komira","suites":["testing","stable"],"uri":"https://packages.example.com/apt"}}'
    )
    assert_equal(write_text(record), expected)
    var private = _repository("priv", "https://p.example.com/", _list("web"), 2)
    private.access = "hosts"
    private.credential_file = "/etc/cred"
    var written = _kept(private, 1).to_json().get("repository")
    assert_true(written.has("access"))
    assert_true(written.has("credential_file"))
    assert_false(written.has("descriptor"))
    assert_false(written.has("base_uri"))
    assert_true(Kept.from_json(_kept(private, 1).to_json()) == _kept(private, 1))


# Proves a record whose descriptor is not base64, is not text, or disagrees with its entry is refused by its own
# words, and one holding a base URL and no descriptor too.
# Catches a stored descriptor that is read as empty, which would drop a repository's macOS source silently.
def test_a_record_with_a_descriptor_that_does_not_read_is_refused() raises:
    var good = _kept(_described(), 1).to_json()
    assert_equal(_refused(good), "accepted")
    assert_equal(
        _refused(_in_repository(good, "descriptor", Optional[JsonValue](json_string("not base64!")))),
        "a descriptor that is not base64",
    )
    assert_equal(
        _refused(_in_repository(good, "descriptor", Optional[JsonValue](parse_document("7")))),
        "descriptor is not text",
    )
    assert_equal(
        _refused(_in_repository(good, "uri", Optional[JsonValue](json_string("https://packages.example.com/other")))),
        "the uri of the entry is not the descriptor's",
    )
    assert_equal(
        _refused(_in_repository(good, "descriptor", Optional[JsonValue]())),
        "the entry names a base_uri and no descriptor",
    )


def _names(entries: List[Repository]) -> String:
    var out = List[String]()
    for i in range(len(entries)):
        out.append(entries[i].name)
    return String(",").join(out)


def _put_failure(registry: Registry, entry: Repository) -> Optional[PutError]:
    try:
        _ = registry.put(entry.copy())
    except why:
        return Optional[PutError](why^)
    return Optional[PutError]()


# Proves: a put gives a registry at one generation more that holds the entry at that generation and leaves the registry it was
# made on as it was; a put of a name already held replaces it; a put of an entry whose channel is another entry's is a conflict
# that names the channel; a full registry takes no new name and takes a replacement of one.
# Catches: a put that changes the registry it was made on, and a seventeenth repository accepted.
def test_a_put_raises_the_generation_and_refuses_a_clash_and_a_seventeenth() raises:
    var empty = Registry()
    var first = empty.put(_komira(1))
    assert_equal(first.generation, 1)
    assert_equal(first.get("komira").value().generation, 1)
    assert_true(empty == Registry())

    var other = _repository("other", "https://packages.example.com/o", _list("stable"), 2)
    var two = first.put(other.copy())
    var replaced = two.put(_komira(3))
    assert_equal(replaced.generation, 3)
    assert_true(replaced.get("komira").value() == _kept(_komira(3), 3))
    assert_true(replaced.get("other").value() == _kept(other, 2))
    assert_false(Bool(replaced.get("absent")))

    var a = _repository("a", "https://packages.example.com/a", _list("b-c"), 4)
    var a_b = _repository("a-b", "https://packages.example.com/b", _list("c"), 5)
    var with_a = replaced.put(a^)
    var clash = _put_failure(with_a, a_b)
    assert_true(clash.value() == PutError.conflict("a-b-c"))

    var full = Registry()
    for n in range(16):
        var name = String("repo-") + String(n)
        full = full.put(_repository(name, "https://packages.example.com/a", _list(String("s") + String(n)), 1))
    var new = _repository("repo-new", "https://packages.example.com/a", _list("new"), 1)
    assert_true(_put_failure(full, new).value() == PutError.capacity())
    var again = _repository("repo-3", "https://packages.example.com/b", _list("s3"), 9)
    assert_false(Bool(_put_failure(full, again)))


# Proves: the refusals of a put say, in the Rust words, which channel clashed and that the registry is full.
# Catches: an error text that tells an operator nothing of what to change.
def test_the_put_errors_say_what_refused_the_put() raises:
    assert_equal(String(PutError.conflict("a-b-c")), 'the channel "a-b-c" is a channel of another repository')
    assert_equal(String(PutError.capacity()), "the registry holds 16 repositories")
    assert_true(PutError.capacity() != PutError.conflict("x"))


# Proves: a remove gives a registry at one generation more without the entry, and a name that is not held is none.
# Catches: a remove of nothing that still raises the generation.
def test_a_remove_raises_the_generation_and_an_unknown_name_is_none() raises:
    var one = Registry().put(_komira(1))
    assert_false(Bool(one.remove("other")))
    var none = one.remove("komira").value().copy()
    assert_equal(none.generation, 2)
    assert_equal(len(none.entries), 0)
    assert_equal(one.generation, 1)


# Proves: the entries of a set of names come sorted by name, each once, and none when one of the names is not held.
# Catches: a duplicated name answered twice, and a missing name skipped so a set is applied short.
def test_the_entries_of_a_set_of_names_are_sorted_once_each_and_none_when_one_is_missing() raises:
    var two = Registry().put(_komira(1)).put(_repository("other", "https://packages.example.com/o", _list("x"), 2))
    var got = two.entries_of(_list("other", "komira", "other")).value().copy()
    assert_equal(_names(got), "komira,other")
    assert_false(Bool(two.entries_of(_list("komira", "absent"))))
    assert_equal(len(two.entries_of(List[String]()).value()), 0)
    assert_equal(len(two.listed()), 2)


# Proves: the channels of the private entries are listed sorted, each once, and a public entry's are not.
# Catches: a public repository's channels shown as private, which would hide them from the hosts that may read them.
def test_the_private_channels_are_the_channels_of_the_private_entries() raises:
    var public = _komira(1)
    var private = _repository("secret", "https://packages.example.com/s", _list("beta", "alpha"), 2)
    private.access = "hosts"
    private.credential_file = "/etc/cred"
    var registry = Registry().put(public^).put(private^)
    assert_equal(String(",").join(registry.private_channels()), "secret-alpha,secret-beta")
    assert_equal(len(Registry().private_channels()), 0)


# Proves: the audit reasons name the repository and what it was put as, with a private one's access and credential file
# after them, and a remove's names the repository.
# Catches: a reason that leaves out which repository, or the credential file a private one reads.
def test_the_audit_reasons_name_the_repository_and_what_it_was_put_as() raises:
    var entry = _komira(1)
    assert_equal(
        put_reason("new key", entry),
        "new key: komira https://packages.example.com/apt suites testing,stable fingerprints " + entry.fingerprints[0],
    )
    entry.access = "hosts"
    entry.credential_file = "/etc/cred"
    assert_equal(
        put_reason("new key", entry),
        "new key: komira https://packages.example.com/apt suites testing,stable fingerprints "
        + entry.fingerprints[0]
        + " access hosts credential /etc/cred",
    )
    assert_equal(remove_reason("retired", "komira"), "retired: komira")


# Proves: the platforms of an entry are its descriptor's, both Linux ones when the descriptor does not read, and a private
# entry's without the macOS ones.
# Catches: a private repository offered to a Mac, which its credential file cannot reach.
def test_the_platforms_of_an_entry_are_its_descriptors() raises:
    var both = "linux-x86_64,linux-arm64"
    assert_equal(String(",").join(platforms_of(_komira(1))), both)
    var unreadable = _komira(1)
    unreadable.descriptor = _bytes("{")
    assert_equal(String(",").join(platforms_of(unreadable)), both)
    var public = _described()
    public.descriptor = _bytes(
        String('{"version":1,"channels":["testing","stable"],"key":{"keyring":"apt/key.gpg","fingerprints":["')
        + _fingerprint(_keyring(1))
        + '"]},"formats":{"apt":{"path":"apt","components":["main"]},'
        + '"macos-pkg":{"path":"pkg","platforms":["macos-arm64"]}}}'
    )
    assert_equal(String(",").join(platforms_of(public)), "linux-x86_64,linux-arm64,macos-arm64")
    var private = public.copy()
    private.access = "hosts"
    private.credential_file = "/etc/cred"
    assert_equal(String(",").join(platforms_of(private)), both)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
