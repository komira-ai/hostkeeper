# =============================================================================
# test_registry_rules.mojo -- the rules of a registry entry and of a set.
# =============================================================================
#
# The port of crates/hostkeeper-release/tests/registry/rules.rs: check_repository,
# check_repository_set and conflict, one case under and over every limit, on
# entries that pass every other rule. A refusal is checked by its kind constant
# and its full text.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.release import Repository
from hostkeeper_release.keyring import KeyringError
from hostkeeper_release.registry import (
    MAX_KEYRING,
    RepositoryError,
    RepositorySetError,
    channels,
    check_repository,
    check_repository_set,
    conflict,
    is_base_uri,
)
from hostkeeper_testkit.release_registry import (
    REAL_PRIMARY,
    REAL_SUBKEY,
    key,
    new_packet,
    old,
    real_keyring,
    repository,
    subkey,
    v4_body,
    v4_print,
    with_keys,
)


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _extend(mut out: List[UInt8], more: List[UInt8]):
    for i in range(len(more)):
        out.append(more[i])


def _one(text: String) -> List[String]:
    var out = List[String]()
    out.append(text)
    return out^


def _two(first: String, second: String) -> List[String]:
    var out = List[String]()
    out.append(first)
    out.append(second)
    return out^


def _numbered(prefix: String, count: Int) -> List[String]:
    """`prefix1` to `prefix<count>`."""
    var out = List[String]()
    for i in range(1, count + 1):
        out.append(prefix + String(i))
    return out^


def _print(n: Int) -> String:
    """A 40 character upper-case hex fingerprint of the digit `n` (1 to 9)."""
    return _repeat("0", 39) + String(n)


def _refused(entry: Repository) raises -> RepositoryError:
    """The error `entry` is refused with; raises when it is accepted."""
    var caught = Optional[RepositoryError]()
    try:
        check_repository(entry)
    except e:
        caught = Optional[RepositoryError](e)
    if not caught:
        raise Error(String("accepted: ") + entry.name)
    return caught.take()


def _is(error: RepositoryError, kind: Int, text: String, label: String = "") raises:
    assert_equal(error.kind, kind, msg=label)
    assert_equal(String(error), text, msg=label)


def _set_refused(entries: List[Repository]) raises -> RepositorySetError:
    var caught = Optional[RepositorySetError]()
    try:
        check_repository_set(entries)
    except e:
        caught = Optional[RepositorySetError](e)
    if not caught:
        raise Error("a set that was accepted")
    return caught.take()


def _set_is(error: RepositorySetError, kind: Int, text: String) raises:
    assert_equal(error.kind, kind)
    assert_equal(String(error), text)


def _set_of(first: Repository) -> List[Repository]:
    var out = List[Repository]()
    out.append(first.copy())
    return out^


def _set_of(first: Repository, second: Repository) -> List[Repository]:
    var out = List[Repository]()
    out.append(first.copy())
    out.append(second.copy())
    return out^


def _named(name: String) raises -> Repository:
    var e = repository("komira")
    e.name = name.copy()
    return e^


def _kinded(kind: String) raises -> Repository:
    var e = repository("komira")
    e.kind = kind.copy()
    return e^


def _at(uri: String) raises -> Repository:
    var e = repository("komira")
    e.uri = uri.copy()
    return e^


def _suited(suites: List[String]) raises -> Repository:
    var e = repository("komira")
    e.suites = suites.copy()
    return e^


def _composed(components: List[String]) raises -> Repository:
    var e = repository("komira")
    e.components = components.copy()
    return e^


def _printed(fingerprints: List[String]) raises -> Repository:
    var e = repository("komira")
    e.fingerprints = fingerprints.copy()
    return e^


def _ringed(keyring: List[UInt8]) raises -> Repository:
    var e = repository("komira")
    e.keyring = keyring.copy()
    return e^


# Proves an entry that follows every rule passes, with the primary key listed,
# with only the subkey listed, and with both. Catches a key whose subkey is the
# only thing listed being refused as unlisted.
def test_a_valid_entry_passes_whichever_of_a_key_and_its_subkey_is_listed() raises:
    check_repository(repository("komira"))
    check_repository(_printed(_one(String(REAL_SUBKEY))))
    check_repository(_printed(_two(String(REAL_PRIMARY), String(REAL_SUBKEY))))


# Proves the channels are one per suite, in the suites' order. Catches a sorted
# or reversed list, or a channel without the name.
def test_channels_are_the_names_joined_to_each_suite_in_order() raises:
    var got = channels(repository("komira"))
    assert_equal(len(got), 2)
    assert_equal(got[0], "komira-testing")
    assert_equal(got[1], "komira-stable")


# Proves a name must be a repository name, 1 to 32 bytes, and the kind must be
# apt. Catches an upper-case, underscore, space, empty or 33 byte name taken, and
# a kind of another case or another format taken.
def test_the_name_and_the_kind_are_judged() raises:
    var names = List[String]()
    names.append("")
    names.append("Komira")
    names.append("ko_mira")
    names.append("a b")
    names.append(_repeat("n", 33))
    for i in range(len(names)):
        _is(
            _refused(_named(names[i])),
            RepositoryError.NAME,
            String('the name "') + names[i] + '" is not 1 to 32 bytes of [a-z0-9-]',
        )
    var kinds = List[String]()
    kinds.append("")
    kinds.append("rpm")
    kinds.append("APT")
    for i in range(len(kinds)):
        _is(
            _refused(_kinded(kinds[i])),
            RepositoryError.KIND,
            String('the kind "') + kinds[i] + '" is not "apt"',
        )


# Proves a URI is `https://`, a host, an optional port and an optional path, and
# at most 512 bytes. Catches http, a user, a bad host label, a bad port, a query,
# a fragment or a space taken, a good form refused, and the 512 and 513 byte edge.
def test_the_uri_is_https_a_host_a_port_and_a_path() raises:
    var good = List[String]()
    good.append("https://repo.example.com")
    good.append("https://repo.example.com/")
    good.append("https://repo.example.com:8443")
    good.append("https://repo.example.com:1")
    good.append("https://repo.example.com:65535/a/b_c~d.e-f")
    good.append("https://192.0.2.1/x")
    good.append("https://a-b.example.com")
    for i in range(len(good)):
        try:
            check_repository(_at(good[i]))
        except e:
            raise Error(String("refused: ") + good[i] + ": " + String(e))
    var bad = List[String]()
    bad.append("")
    bad.append("http://repo.example.com")
    bad.append("https://")
    bad.append("https:///path")
    bad.append("https://.example.com")
    bad.append("https://-repo.example.com")
    bad.append("https://repo_x.example.com")
    bad.append("https://user@repo.example.com")
    bad.append("https://repo.example.com:")
    bad.append("https://repo.example.com:123456")
    bad.append("https://repo.example.com:80a")
    bad.append("https://repo.example.com:80:90")
    bad.append("https://repo.example.com/a?b")
    bad.append("https://repo.example.com/a b")
    bad.append("https://repo.example.com/a#b")
    bad.append("https://repo.example.com:80?x/")
    for i in range(len(bad)):
        _is(
            _refused(_at(bad[i])),
            RepositoryError.URI,
            String('the uri "')
            + bad[i]
            + '" is not https://, a host, an optional :port and an optional path',
            bad[i],
        )
    var prefix = "https://example.com/"
    var at_max = prefix + _repeat("a", 512 - len(prefix.as_bytes()))
    assert_equal(len(at_max.as_bytes()), 512)
    check_repository(_at(at_max))
    _is(
        _refused(_at(at_max + "a")),
        RepositoryError.URI_LENGTH,
        "the uri is 513 bytes, at most 512",
    )


# Proves 1 to 8 suites are taken, each of `[a-z0-9-]`, none twice, and that
# `<name>-<suite>` must itself be a name of 32 bytes at most. Catches a ninth
# suite or none taken, a bad spelling, a repeated suite, and a channel of 33
# bytes whose suite alone is short enough.
def test_the_suites_are_counted_spelled_and_not_repeated() raises:
    check_repository(_suited(_numbered("s", 8)))
    _is(
        _refused(_suited(_numbered("s", 9))),
        RepositoryError.SUITE_COUNT,
        "9 suites, not 1 to 8",
    )
    _is(
        _refused(_suited(List[String]())),
        RepositoryError.SUITE_COUNT,
        "0 suites, not 1 to 8",
    )
    var bad = List[String]()
    bad.append("")
    bad.append("Stable")
    bad.append("sta ble")
    bad.append("sta_ble")
    bad.append(_repeat("s", 32))
    for i in range(len(bad)):
        _is(
            _refused(_suited(_one(bad[i]))),
            RepositoryError.SUITE,
            String('the suite "') + bad[i] + '" is not 1 to 31 bytes of [a-z0-9-]',
        )
    _is(
        _refused(_suited(_two("a", "a"))),
        RepositoryError.SUITE_TWICE,
        'the suite "a" is listed twice',
    )
    # A name of one byte and a suite of 30 make a channel of 32 bytes; of 31, 33.
    var at_max = _suited(_one(_repeat("s", 30)))
    at_max.name = "k"
    check_repository(at_max)
    var over = _suited(_one(_repeat("s", 31)))
    over.name = "k"
    _is(
        _refused(over),
        RepositoryError.CHANNEL,
        String('the channel "k-') + _repeat("s", 31) + '" is not 1 to 32 bytes of [a-z0-9-]',
    )
    _is(
        _refused(_suited(_one(_repeat("s", 30)))),
        RepositoryError.CHANNEL,
        String('the channel "komira-')
        + _repeat("s", 30)
        + '" is not 1 to 32 bytes of [a-z0-9-]',
    )


# Proves 1 to 16 components are taken, each 1 to 64 bytes of `[A-Za-z0-9._-]`,
# none twice. Catches a seventeenth component or none taken, a space, slash or
# plus taken, a 65 byte component taken, a 64 byte one refused, and a repeat.
def test_the_components_are_counted_spelled_and_not_repeated() raises:
    check_repository(_composed(_numbered("c", 16)))
    _is(
        _refused(_composed(_numbered("c", 17))),
        RepositoryError.COMPONENT_COUNT,
        "17 components, not 1 to 16",
    )
    _is(
        _refused(_composed(List[String]())),
        RepositoryError.COMPONENT_COUNT,
        "0 components, not 1 to 16",
    )
    check_repository(_composed(_one(_repeat("Ab.c_d-9", 8))))
    var bad = List[String]()
    bad.append("")
    bad.append("ma in")
    bad.append("ma/in")
    bad.append("ma+in")
    bad.append(_repeat("c", 65))
    for i in range(len(bad)):
        _is(
            _refused(_composed(_one(bad[i]))),
            RepositoryError.COMPONENT,
            String('the component "')
            + bad[i]
            + '" is not 1 to 64 bytes of [A-Za-z0-9._-]',
        )
    _is(
        _refused(_composed(_two("main", "main"))),
        RepositoryError.COMPONENT_TWICE,
        'the component "main" is listed twice',
    )


# Proves 1 to 8 fingerprints are taken, each 40 or 64 upper-case hex characters,
# none twice, and that a count of 8 passes the count rule (the refusal is then
# the first fingerprint the keyring lacks). Catches a count limit of 7 or 9, a
# lower-case, short, long or non-hex fingerprint taken, and a repeat.
def test_the_fingerprints_are_counted_spelled_and_not_repeated() raises:
    var eight = List[String]()
    for n in range(1, 9):
        eight.append(_print(n))
    _is(
        _refused(_printed(eight)),
        RepositoryError.FINGERPRINT_ABSENT,
        String("the fingerprint ") + _print(1) + " is no key of the keyring",
    )
    var nine = List[String]()
    for n in range(1, 10):
        nine.append(_print(n))
    _is(
        _refused(_printed(nine)),
        RepositoryError.FINGERPRINT_COUNT,
        "9 fingerprints, not 1 to 8",
    )
    _is(
        _refused(_printed(List[String]())),
        RepositoryError.FINGERPRINT_COUNT,
        "0 fingerprints, not 1 to 8",
    )
    var bad = List[String]()
    bad.append(_repeat("A", 39))
    bad.append(_repeat("A", 41))
    bad.append(_repeat("A", 63))
    bad.append(_repeat("A", 65))
    bad.append(_repeat("a", 40))
    bad.append(_repeat("A", 39) + "G")
    bad.append("")
    for i in range(len(bad)):
        _is(
            _refused(_printed(_one(bad[i]))),
            RepositoryError.FINGERPRINT,
            String('the fingerprint "')
            + bad[i]
            + '" is not 40 or 64 upper-case hex characters',
        )
    _is(
        _refused(_printed(_two(_print(1), _print(1)))),
        RepositoryError.FINGERPRINT_TWICE,
        String("the fingerprint ") + _print(1) + " is listed twice",
    )


# Proves a keyring of 1 to 65536 bytes is taken, and an empty one, one over, and
# one that is no keyring are refused as the keyring is, with the keyring's own
# error kept. Catches a size limit off by one, and a keyring fault reported as
# something else.
def test_the_keyring_is_sized_and_parsed() raises:
    _is(
        _refused(_ringed(List[UInt8]())),
        RepositoryError.KEYRING_SIZE,
        "the keyring is 0 bytes, not 1 to 65536",
    )
    var body = v4_body(5, 65536 - 3 - 6)
    var ring = old(6, 2, body)
    assert_equal(len(ring), MAX_KEYRING)
    var prints = _one(v4_print(body))
    check_repository(with_keys("komira", ring, prints))
    var over = ring.copy()
    over.append(0)
    _is(
        _refused(with_keys("komira", over, prints)),
        RepositoryError.KEYRING_SIZE,
        String("the keyring is ") + String(MAX_KEYRING + 1) + " bytes, not 1 to 65536",
    )
    var junk = _refused(_ringed(_bytes("not a keyring")))
    _is(
        junk,
        RepositoryError.KEYRING,
        "the keyring is not valid: byte 0 does not start an OpenPGP packet",
    )
    assert_equal(junk.keyring.value().kind, KeyringError.HEADER)
    assert_equal(junk.keyring.value().at, 0)
    var secret = real_keyring()
    var secret_at = len(secret)
    _extend(secret, new_packet(5, v4_body(1, 1)))
    var refused_secret = _refused(_ringed(secret))
    _is(
        refused_secret,
        RepositoryError.KEYRING,
        String("the keyring is not valid: the keyring holds a secret key at byte ")
        + String(secret_at),
    )
    assert_equal(refused_secret.keyring.value().kind, KeyringError.SECRET)


# Proves every listed fingerprint must be a key or subkey of the keyring, and
# every key must have its own or a subkey's fingerprint listed. Catches a listed
# fingerprint that matches nothing being accepted, and a second key left out of
# the list without notice.
def test_fingerprints_and_keyring_must_agree() raises:
    var other = _print(7)
    _is(
        _refused(_printed(_two(String(REAL_PRIMARY), other))),
        RepositoryError.FINGERPRINT_ABSENT,
        String("the fingerprint ") + other + " is no key of the keyring",
    )
    _is(
        _refused(_printed(_one(other))),
        RepositoryError.FINGERPRINT_ABSENT,
        String("the fingerprint ") + other + " is no key of the keyring",
    )
    var a = v4_body(1, 3)
    var b = v4_body(2, 3)
    var sub = v4_body(3, 3)
    var ring = key(a)
    _extend(ring, subkey(sub))
    _extend(ring, key(b))
    var pa = v4_print(a)
    var pb = v4_print(b)
    var ps = v4_print(sub)
    _is(
        _refused(with_keys("komira", ring, _one(pa))),
        RepositoryError.KEY_UNLISTED,
        String("the key ")
        + pb
        + " of the keyring has neither its own fingerprint nor a subkey's listed",
    )
    _is(
        _refused(with_keys("komira", ring, _one(pb))),
        RepositoryError.KEY_UNLISTED,
        String("the key ")
        + pa
        + " of the keyring has neither its own fingerprint nor a subkey's listed",
    )
    check_repository(with_keys("komira", ring, _two(pa, pb)))
    check_repository(with_keys("komira", ring, _two(ps, pb)))


# Proves only the keyring's faults are the keyring's: the coordinator answers
# those `keyring_invalid`. Catches a count or spelling fault reported as a
# keyring fault, and a missing or unlisted fingerprint reported as something else.
def test_only_a_keyring_fault_is_a_keyring_error() raises:
    var keyring = List[RepositoryError]()
    keyring.append(RepositoryError.keyring_(KeyringError.not_key()))
    keyring.append(RepositoryError.fingerprint_absent("A"))
    keyring.append(RepositoryError.key_unlisted("A"))
    for i in range(len(keyring)):
        assert_true(keyring[i].is_keyring(), msg=String(keyring[i]))
    var other = List[RepositoryError]()
    other.append(RepositoryError.name_("n"))
    other.append(RepositoryError.kind_("k"))
    other.append(RepositoryError.uri_length(1))
    other.append(RepositoryError.uri("u"))
    other.append(RepositoryError.suite_count(1))
    other.append(RepositoryError.suite("s"))
    other.append(RepositoryError.suite_twice("s"))
    other.append(RepositoryError.channel("c"))
    other.append(RepositoryError.component_count(1))
    other.append(RepositoryError.component("c"))
    other.append(RepositoryError.component_twice("c"))
    other.append(RepositoryError.fingerprint_count(1))
    other.append(RepositoryError.fingerprint("f"))
    other.append(RepositoryError.fingerprint_twice("f"))
    other.append(RepositoryError.keyring_size(1))
    for i in range(len(other)):
        assert_false(other[i].is_keyring(), msg=String(other[i]))


# Proves each error names the value that broke the rule: the text of each of the
# eighteen entry errors, from its factory. Catches a message that drops the value
# or states another limit.
def test_entry_errors_name_the_offending_value() raises:
    var errors = List[RepositoryError]()
    var kinds = List[Int]()
    var texts = List[String]()
    errors.append(RepositoryError.name_("X"))
    kinds.append(RepositoryError.NAME)
    texts.append('the name "X" is not 1 to 32 bytes of [a-z0-9-]')
    errors.append(RepositoryError.kind_("rpm"))
    kinds.append(RepositoryError.KIND)
    texts.append('the kind "rpm" is not "apt"')
    errors.append(RepositoryError.uri_length(600))
    kinds.append(RepositoryError.URI_LENGTH)
    texts.append("the uri is 600 bytes, at most 512")
    errors.append(RepositoryError.uri("u"))
    kinds.append(RepositoryError.URI)
    texts.append(
        'the uri "u" is not https://, a host, an optional :port and an optional path'
    )
    errors.append(RepositoryError.suite_count(9))
    kinds.append(RepositoryError.SUITE_COUNT)
    texts.append("9 suites, not 1 to 8")
    errors.append(RepositoryError.suite("S"))
    kinds.append(RepositoryError.SUITE)
    texts.append('the suite "S" is not 1 to 31 bytes of [a-z0-9-]')
    errors.append(RepositoryError.suite_twice("a"))
    kinds.append(RepositoryError.SUITE_TWICE)
    texts.append('the suite "a" is listed twice')
    errors.append(RepositoryError.channel("k-a"))
    kinds.append(RepositoryError.CHANNEL)
    texts.append('the channel "k-a" is not 1 to 32 bytes of [a-z0-9-]')
    errors.append(RepositoryError.component_count(17))
    kinds.append(RepositoryError.COMPONENT_COUNT)
    texts.append("17 components, not 1 to 16")
    errors.append(RepositoryError.component("+"))
    kinds.append(RepositoryError.COMPONENT)
    texts.append('the component "+" is not 1 to 64 bytes of [A-Za-z0-9._-]')
    errors.append(RepositoryError.component_twice("m"))
    kinds.append(RepositoryError.COMPONENT_TWICE)
    texts.append('the component "m" is listed twice')
    errors.append(RepositoryError.fingerprint_count(0))
    kinds.append(RepositoryError.FINGERPRINT_COUNT)
    texts.append("0 fingerprints, not 1 to 8")
    errors.append(RepositoryError.fingerprint("f"))
    kinds.append(RepositoryError.FINGERPRINT)
    texts.append('the fingerprint "f" is not 40 or 64 upper-case hex characters')
    errors.append(RepositoryError.fingerprint_twice("F"))
    kinds.append(RepositoryError.FINGERPRINT_TWICE)
    texts.append("the fingerprint F is listed twice")
    errors.append(RepositoryError.keyring_size(0))
    kinds.append(RepositoryError.KEYRING_SIZE)
    texts.append("the keyring is 0 bytes, not 1 to 65536")
    errors.append(RepositoryError.keyring_(KeyringError.not_key()))
    kinds.append(RepositoryError.KEYRING)
    texts.append("the keyring is not valid: the first packet is not a public key")
    errors.append(RepositoryError.fingerprint_absent("F"))
    kinds.append(RepositoryError.FINGERPRINT_ABSENT)
    texts.append("the fingerprint F is no key of the keyring")
    errors.append(RepositoryError.key_unlisted("F"))
    kinds.append(RepositoryError.KEY_UNLISTED)
    texts.append(
        "the key F of the keyring has neither its own fingerprint nor a subkey's listed"
    )
    for i in range(len(errors)):
        _is(errors[i], kinds[i], texts[i], String(i))


# Proves a set of 8 passes, an empty set passes, 9 is too many, and the first
# broken entry is named with its fault. Catches a set limit of 7 or 9, and a
# refusal that does not say which repository broke the rule.
def test_a_set_is_counted_and_each_entry_judged() raises:
    var eight = List[Repository]()
    for i in range(1, 9):
        eight.append(repository(String("r") + String(i)))
    check_repository_set(eight)
    check_repository_set(List[Repository]())
    var nine = List[Repository]()
    for i in range(1, 10):
        nine.append(repository(String("r") + String(i)))
    var too_many = _set_refused(nine)
    _set_is(too_many, RepositorySetError.TOO_MANY, "9 repositories, at most 8")
    assert_equal(too_many.count, 9)
    var err = _set_refused(_set_of(repository("a"), _kinded("rpm")))
    _set_is(
        err,
        RepositorySetError.ENTRY,
        'repository "komira": the kind "rpm" is not "apt"',
    )
    assert_equal(err.name, "komira")
    assert_equal(err.entry.value().kind, RepositoryError.KIND)
    assert_equal(String(err.entry.value()), 'the kind "rpm" is not "apt"')


# Proves two entries of one name, and two entries whose channels meet, are
# refused, each with its own text. Catches a duplicate name taken, and two
# channels that meet through different splits of name and suite (`a-b` + `c`,
# `a` + `b-c`) taken.
def test_a_set_names_and_channels_are_unique() raises:
    _set_is(
        _set_refused(_set_of(repository("a"), repository("a"))),
        RepositorySetError.NAME_TWICE,
        'the name "a" is used by two repositories',
    )
    # `a-b` with suite `c` and `a` with suite `b-c` both make the channel `a-b-c`.
    var first = repository("a-b")
    first.suites = _one("c")
    var second = repository("a")
    second.suites = _one("b-c")
    _set_is(
        _set_refused(_set_of(first, second)),
        RepositorySetError.CHANNEL_TWICE,
        'the channel "a-b-c" is used by two repositories',
    )
    _set_is(
        RepositorySetError.too_many(9),
        RepositorySetError.TOO_MANY,
        "9 repositories, at most 8",
    )
    _set_is(
        RepositorySetError.name_twice("a"),
        RepositorySetError.NAME_TWICE,
        'the name "a" is used by two repositories',
    )
    _set_is(
        RepositorySetError.channel_twice("a-b-c"),
        RepositorySetError.CHANNEL_TWICE,
        'the channel "a-b-c" is used by two repositories',
    )


# Proves `conflict` names the first channel of the entry that another entry has,
# and ignores the entry's own name. Catches the wrong channel named, a conflict
# with an unrelated entry, and an entry in conflict with itself.
def test_a_conflict_is_the_first_channel_another_entry_has() raises:
    var a = repository("a-b")
    a.suites = List[String]()
    a.suites.append("x")
    a.suites.append("c")
    a.suites.append("d")
    var b = repository("a")
    b.suites = _two("b-d", "b-c")
    var found = conflict(a, _set_of(b))
    assert_true(Bool(found))
    assert_equal(found.value(), "a-b-c")
    assert_false(Bool(conflict(a, List[Repository]())))
    assert_false(Bool(conflict(a, _set_of(repository("other")))))
    # The entry's own name, as registered, is not another entry.
    assert_false(Bool(conflict(a, _set_of(a))))
    var both = conflict(a, _set_of(a, b))
    assert_true(Bool(both))
    assert_equal(both.value(), "a-b-c")


# Proves a base URL is a valid URI of at most 512 bytes with no trailing slash, a
# path allowed. Catches a trailing slash, http, or a 512 byte path taken.
def test_a_base_uri_is_an_https_uri_without_a_trailing_slash() raises:
    assert_true(is_base_uri("https://packages.example.com"))
    assert_true(is_base_uri("https://packages.example.com:8443/org/repo"))
    assert_false(is_base_uri("https://packages.example.com/"))
    assert_false(is_base_uri("http://packages.example.com"))
    assert_false(is_base_uri("https://example.com/" + _repeat("a", 512)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
