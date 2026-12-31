# =============================================================================
# test_types_releases.mojo -- the release a version was set with, as the store reads and writes it.
# =============================================================================
#
# The port of the tests of crates/hostkeeper-coordinator/src/releases_tests.rs that exercise what releases.mojo ports:
#   a_release_is_read_back_from_its_json_as_it_was, releases_are_equal_by_encoded_targets_and_index_digest (equal by
#   canonical targets here), a_stored_release_that_is_none_is_refused_by_reason, a_field_this_build_does_not_know_is_kept_as_read
#   (without the releases file), the golden entry of the_releases_file_is_written_as_this_text_and_read_back (the release's
#   own JSON, not the file), and a_repository_entry_is_stored_with_its_repository_and_package_version.
# The targets are written by hand as proto3 canonical JSON (Rust builds them from a `TargetList`).
#
# Skipped, because they test logic that is not ported: the releases file (the_releases_file_is_written_as_this_text_and_read_back's
# file text, a_releases_file_that_is_none_is_refused_by_reason, the_releases_file_is_beside_the_state_file), the cap
# (the_oldest_release_past_the_cap_is_dropped, the_release_being_set_is_never_dropped, a_release_kept_by_a_mark_is_not_dropped,
# a_book_built_release_by_release_holds_the_cap), the checks of a set's targets (targets_are_refused_for_a_package_digest_a_service_and_the_rules,
# an_index_set_beside_targets_is_kept_as_its_digest), the audit reason (the_audit_reason_*), and the previous coordinator's
# descriptor (the_previous_coordinators_reader_starts_on_a_releases_file_with_a_repository_entry).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from json import JsonValue

from hostkeeper_coordinator_store._json import JsonError, parse_document, write_text
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.registry import Digest
from hostkeeper_coordinator_store.releases import Book, Books, Release, canonical_json


def _hex(c: String) -> String:
    var out = String()
    for _ in range(64):
        out += c
    return out^


def _digest(c: String) raises -> Digest:
    return Digest.parse(_hex(c))


def _doc(text: String) raises -> JsonValue:
    return parse_document(text)


def _manifest(service: String, package: Bool) -> String:
    var head = String('{"package":"') + service + '",' if package else String("{")
    return (
        head
        + '"hook":{"command":["bin/'
        + service
        + '","update-hook"],"timeoutSecs":{"cutover":"10","verify":"20","rollback":"30","cleanup":"40"},'
        + '"verifyDeadlineSecs":"50"},"run":["'
        + service
        + '.service"],"minHostkeeper":"0.4.0",'
        + '"installerBounds":{"stageSecs":"60","activateSecs":"120","removeSecs":"300"}}'
    )


def _entry(service: String, installer: String, c: String, bytes: Int) -> String:
    var package = installer == "deb"
    return (
        String('{"installer":"')
        + installer
        + '","locations":[{"store":"github","locator":"example-org/'
        + service
        + "/releases/download/v2.0/"
        + service
        + "-"
        + installer
        + '"}],"digest":"'
        + _hex(c)
        + '","bytes":"'
        + String(bytes)
        + '","attestation":{"digest":"'
        + _hex("e")
        + '","bytes":"7311","locations":[{"store":"github","locator":"example-org/'
        + service
        + '/releases/download/v2.0/web.sigstore.json"}]},"manifest":'
        + _manifest(service, package)
        + "}"
    )


def _targets(first: String, second: String) -> String:
    """Targets of `web`: on linux-x86_64 the entries `first` and `second`, on macos-arm64 a tarball."""
    return (
        String('{"linux-x86_64":{"entries":[')
        + first
        + ","
        + second
        + ']},"macos-arm64":{"entries":['
        + _entry("web", "tarball", "d", 2000)
        + "]}}"
    )


def _web() -> String:
    return _targets(_entry("web", "deb", "a", 4000), _entry("web", "tarball", "c", 3000))


def _release(targets: String, index: Optional[Digest]) raises -> Release:
    return Release.new(_doc(targets), index.copy())


def _refused(value: String) raises -> String:
    var why = String("accepted")
    try:
        _ = Release.read(_doc(value))
    except e:
        why = String(e)
    return why


# Proves a release survives being stored as JSON and read back: the same targets in the same order, the same index
# digest, and written again as the same JSON; a release with no index has no `release_index_digest` key.
# Catches a release stored in another shape, a digest lost on the way back, a digest written when there is none.
def test_a_release_is_read_back_from_its_json_as_it_was() raises:
    var with_index = _release(_web(), Optional[Digest](_digest("9")))
    var stored = with_index.to_json()
    assert_equal(String(stored.get("release_index_digest").text), _hex("9"))
    assert_equal(
        stored.get("targets").get("linux-x86_64").get("entries").element_at(0).get("installer").text,
        "deb",
    )
    var read = Release.read(stored)
    assert_true(read == with_index)
    assert_true(Bool(read.index_digest))
    assert_equal(read.index_digest.value().as_str(), _hex("9"))
    assert_equal(write_text(read.to_json()), write_text(stored))

    var without = _release(_web(), Optional[Digest]())
    var bare = without.to_json()
    assert_equal(bare.num_members(), 1)
    var back = Release.read(bare)
    assert_false(Bool(back.index_digest))
    assert_true(back == without)


# Proves the JSON of a release is written with every object's members in key order, whatever order it was made in.
# Catches a stored form that depends on the order a writer put its members, which jsonb and serde's `Map` do not.
def test_the_json_of_a_release_is_in_key_order_with_the_golden_text() raises:
    var targets = String(
        '{"linux-x86_64":{"entries":[{"locations":[{"store":"github","locator":"o/r/a"}],"installer":"tarball",'
    )
    targets += String('"digest":"') + _hex("a") + '","bytes":"9"}]}}'
    var release = _release(targets, Optional[Digest](_digest("9")))
    var golden = String('{"release_index_digest":"') + _hex("9")
    golden += '","targets":{"linux-x86_64":{"entries":[{"bytes":"9","digest":"' + _hex("a")
    golden += '","installer":"tarball","locations":[{"locator":"o/r/a","store":"github"}]}]}}}'
    assert_equal(write_text(release.to_json()), golden)


# Proves two releases are one when their targets are the same and they name one index digest; another entry order,
# another digest of an entry, another index digest or an index against none makes another release.
# Catches an equality that ignores the order of a list, an entry's digest, or the index digest.
def test_releases_are_equal_by_canonical_targets_and_index_digest() raises:
    var one = _release(_web(), Optional[Digest](_digest("9")))
    assert_true(one == _release(_web(), Optional[Digest](_digest("9"))))
    assert_false(one != _release(_web(), Optional[Digest](_digest("9"))))
    assert_true(one != _release(_web(), Optional[Digest](_digest("8"))))
    assert_true(one != _release(_web(), Optional[Digest]()))
    assert_true(_release(_web(), Optional[Digest]()) != one)
    var reversed = _targets(_entry("web", "tarball", "c", 3000), _entry("web", "deb", "a", 4000))
    assert_true(one != _release(reversed, Optional[Digest](_digest("9"))))
    var other = _targets(_entry("web", "deb", "f", 4000), _entry("web", "tarball", "c", 3000))
    assert_true(one != _release(other, Optional[Digest](_digest("9"))))
    # The same targets written with their members in another order are the same release.
    var shuffled = String('{"macos-arm64":{"entries":[')
    shuffled += _entry("web", "tarball", "d", 2000) + ']},"linux-x86_64":{"entries":['
    shuffled += _entry("web", "deb", "a", 4000) + "," + _entry("web", "tarball", "c", 3000) + "]}}"
    assert_true(one == _release(shuffled, Optional[Digest](_digest("9"))))


# Proves a stored release that is no release is refused with the reason by exact text: no `targets`, `targets` that
# is no object, a list that does not read (named by its platform), and an index digest that is no digest, whether
# text or not; a release of no platform reads.
# Catches a refusal worded otherwise, a list that does not read taken as empty, a bad digest taken as none.
def test_a_stored_release_that_is_none_is_refused_by_reason() raises:
    assert_equal(_refused("{}"), "no targets")
    assert_equal(_refused('{"targets":[]}'), "no targets")
    assert_equal(_refused("5"), "no targets")
    assert_equal(_refused('{"targets":{"linux-x86_64":5}}'), "the list of linux-x86_64 does not read")
    assert_equal(
        _refused('{"targets":{"linux-x86_64":{"entries":[{"bytes":"many"}]}}}'),
        "the list of linux-x86_64 does not read",
    )
    assert_equal(
        _refused('{"targets":{"macos-arm64":{"entries":3},"linux-arm64":{"entries":[]}}}'),
        "the list of macos-arm64 does not read",
    )
    var bad = List[String]()
    bad.append('"abc"')
    bad.append("5")
    bad.append('"' + _hex("F") + '"')
    for i in range(len(bad)):
        assert_equal(
            _refused(String('{"targets":{},"release_index_digest":') + bad[i] + "}"),
            "a release_index_digest that is no digest",
        )
    var empty = Release.read(_doc('{"targets":{}}'))
    assert_equal(empty.targets.num_members(), 0)


# Proves a field of a stored list this build does not know is accepted and the release is written back exactly as it
# was read, so a coordinator rolled back keeps what a newer one wrote.
# Catches a reader that refuses an unknown field, or one that drops it on the way back.
def test_a_field_this_build_does_not_know_is_kept_as_read() raises:
    var stored = _release(_web(), Optional[Digest](_digest("9"))).to_json()
    var text = write_text(stored)
    var future = text.replace(
        '"linux-x86_64":{"entries":[{',
        '"linux-x86_64":{"future_list_field":{"a":[1,2]},"entries":[{"future":"later",',
    )
    assert_true(future != text)
    var read = Release.read(_doc(future))
    assert_equal(write_text(read.to_json()), write_text(canonical_json(_doc(future))))
    assert_true(write_text(read.to_json()).find("future_list_field").or_else(-1) >= 0)
    assert_true(write_text(read.to_json()).find('"future":"later"').or_else(-1) >= 0)
    # The same release without the extra fields is another release in this build (Rust ignores them in its comparison).
    assert_true(read != Release.read(stored))


# Proves a repository entry is stored with its `repository` and `packageVersion` keys and reads back, in either
# spelling of the field name; a field given in both spellings is refused.
# Catches either field refused by the reader, or the snake case spelling a coordinator before A16 wrote refused.
def test_a_repository_entry_is_stored_with_its_repository_and_package_version() raises:
    var entry = (
        String('{"installer":"apt","digest":"')
        + _hex("a")
        + '","manifest":{"package":"web","run":["web.service"]},"repository":"komira-testing",'
        + '"packageVersion":"1:1.6.0-1"}'
    )
    var targets = String('{"linux-x86_64":{"entries":[') + entry + "]}}"
    var release = _release(targets, Optional[Digest]())
    var first = release.to_json().get("targets").get("linux-x86_64").get("entries").element_at(0)
    assert_equal(first.get("repository").text, "komira-testing")
    assert_equal(first.get("packageVersion").text, "1:1.6.0-1")
    assert_true(Release.read(release.to_json()) == release)
    var snake = targets.replace("packageVersion", "package_version")
    assert_equal(_refused(String('{"targets":') + snake + "}"), "accepted")
    var twice = targets.replace('"packageVersion":"1:1.6.0-1"', '"packageVersion":"1","package_version":"2"')
    assert_equal(
        _refused(String('{"targets":') + twice + "}"),
        "the list of linux-x86_64 does not read",
    )


def _list_with(entry: String) -> String:
    return String('{"targets":{"p":{"entries":[') + entry + "]}}}"


# Proves each scalar type of the schema reads as proto3 JSON does: a 64 bit integer as a string of digits or a number,
# a 32 bit integer within its range, a signed one with its sign, a double as a number or as `NaN`, `Infinity` and
# `-Infinity`, a bool as a bool; and what is not of the type is refused.
# Catches a type read too loosely (a negative unsigned, a 33 bit `uint32`, a string for a bool) or too strictly.
def test_each_scalar_type_of_the_schema_reads_as_proto3_json() raises:
    var param = String('{"manifest":{"params":{"a":')
    var tail = "}}}"
    var ok = List[String]()
    ok.append('{"installer":"x","bytes":"18446744073709551615"}')
    ok.append('{"bytes":7}')
    ok.append('{"manifest":{"readiness":{"restartAfterSecs":"5","maxRestartsPerHour":4294967295}}}')
    ok.append('{"manifest":{"readiness":{"max_restarts_per_hour":"7"}}}')
    ok.append(param + '{"integer":"-5"}' + tail)
    ok.append(param + '{"integer":-5}' + tail)
    ok.append(param + '{"float":1.5}' + tail)
    ok.append(param + '{"float":"NaN"}' + tail)
    ok.append(param + '{"float":"Infinity"}' + tail)
    ok.append(param + '{"float":"-Infinity"}' + tail)
    ok.append(param + '{"flag":true}' + tail)
    ok.append(param + '{"text":"t"}' + tail)
    ok.append(param + '{"text":"t","flag":null}' + tail)
    ok.append(
        '{"manifest":{"containers":[{"unit":"u","args":["a"],"ports":[{"host":80,"container":"8080","loopbackOnly":true}],'
        + '"volumes":[{"hostPath":"/a","containerPath":"/b","readOnly":false}]}],'
        + '"places":[],"place":[{"kind":"k","source":"s","path":"p"}],"healthUrl":"http://127.0.0.1/"}}'
    )
    ok.append('{"installer":null,"locations":null,"attestation":null}')
    for i in range(len(ok)):
        assert_equal(_refused(_list_with(ok[i])), "accepted", ok[i])
    var bad = List[String]()
    bad.append('{"bytes":"-1"}')
    bad.append('{"bytes":1.5}')
    bad.append('{"bytes":true}')
    bad.append('{"bytes":"99999999999999999999"}')
    bad.append('{"manifest":{"readiness":{"maxRestartsPerHour":4294967296}}}')
    bad.append('{"installer":5}')
    bad.append(param + '{"integer":"x"}' + tail)
    bad.append(param + '{"integer":"9223372036854775808"}' + tail)
    bad.append(param + '{"float":"fast"}' + tail)
    bad.append(param + '{"float":true}' + tail)
    bad.append(param + '{"flag":"true"}' + tail)
    bad.append(param + '{"text":"t","flag":true}' + tail)
    bad.append('{"manifest":{"params":[]}}')
    bad.append('{"manifest":{"params":{"a":null}}}')
    bad.append('{"manifest":{"params":{"a":5}}}')
    bad.append('{"manifest":5}')
    bad.append('{"locations":{}}')
    bad.append('{"locations":[null]}')
    bad.append('{"locations":[{"store":1}]}')
    bad.append('{"manifest":{"run":["a",2]}}')
    for i in range(len(bad)):
        assert_equal(_refused(_list_with(bad[i])), "the list of p does not read", bad[i])
    # A list given as `null` is no message; an entry that is null is none.
    assert_equal(_refused('{"targets":{"p":null}}'), "the list of p does not read")
    assert_equal(_refused('{"targets":{"p":{"entries":null}}}'), "accepted")


# Proves `Release`'s `new` judges its targets as `read` does: an object whose lists read, else the same words.
# Catches a release built from targets that no reader could read back.
def test_new_refuses_targets_that_do_not_read() raises:
    var no_object = False
    try:
        _ = Release.new(_doc("[]"), Optional[Digest]())
    except e:
        no_object = True
        assert_equal(String(e), "no targets")
    assert_true(no_object)
    var no_list = False
    try:
        _ = Release.new(_doc('{"linux-x86_64":[]}'), Optional[Digest]())
    except e:
        no_list = True
        assert_equal(String(e), "the list of linux-x86_64 does not read")
    assert_true(no_list)
    var keyed = Release(_doc('{"a":{"entries":[]}}'), Optional[Digest]())
    assert_equal(keyed.targets.num_members(), 1)


# Proves the canonical form puts every object's members in key order at every depth, keeps the order of arrays, keeps
# scalars as they are and takes the last of a name written twice.
# Catches a stored form that differs with the order members were written in.
def test_the_canonical_form_orders_members_at_every_depth() raises:
    var canon = canonical_json(_doc('{"b":1,"a":{"d":2.50,"c":[{"z":1,"y":null},true,"s"]},"b":3}'))
    assert_equal(write_text(canon), '{"a":{"c":[{"y":null,"z":1},true,"s"],"d":2.50},"b":3}')


# Proves the books are ordered maps of releases, by service and then by version, equal when their releases are.
# Catches a book type that loses a release or compares by identity.
def test_books_hold_releases_by_service_and_version() raises:
    var books = Books()
    var book = Book()
    _ = book.insert("2.0", _release(_web(), Optional[Digest]()))
    _ = book.insert("1.0", _release('{"p":{"entries":[]}}', Optional[Digest](_digest("1"))))
    _ = books.insert("web", book.copy())
    assert_equal(len(books), 1)
    assert_equal(books.get("web").value().keys()[0], "1.0")
    var same = Books()
    _ = same.insert("web", book.copy())
    assert_true(same == books)
    var other = book.copy()
    _ = other.insert("3.0", _release(_web(), Optional[Digest]()))
    _ = same.insert("web", other^)
    assert_true(same != books)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
