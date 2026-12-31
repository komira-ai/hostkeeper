# =============================================================================
# test_index_set.mojo -- a set of the desired state over a release index: what the coordinator refuses and leaves unchanged, what
# it keeps of an index that passed (its digest alone: the text is not read), and the conflict of a second release for a version.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/index_set_tests.rs: a_set_over_an_index_it_cannot_take_is_refused_and_changes_nothing,
# an_index_is_kept_as_its_digest_alone, a_second_release_for_a_version_is_a_conflict and
# only_the_refusals_of_an_index_have_a_token.
#
# Not ported: the_state_file_of_the_release_before_is_read_and_a_record_beside_it_is_kept (it reads and writes the desired-state
# file, which the files backend's step ports), the half of each test that posts to `POST /v1/desired` (the route is step H11's) and
# that compares the bytes of the files (the state a refused set must leave is compared as the fake holds it), and
# the_wire_platforms_map_to_the_indexs_spelling (the registry's, test_registry of the store).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.errors import DesiredError, RegistryError
from hostkeeper_coordinator_store.registry import Digest, IndexRecord, Release
from hostkeeper_wire import Version

from hostkeeper_coordinator_groups.service_errors import SetError
from hostkeeper_coordinator_groups.testing_ci import (
    WEB,
    all_platforms,
    ci_world,
    index_body,
    index_text,
    package_digest,
    restart_ci,
    set_digest,
    set_index,
    sha,
    try_set,
)
from hostkeeper_coordinator_groups.testing_host_groups import World


def _set_reason(world: World, body: String) -> String:
    """The reason token of the refusal of CI's set of `body`; empty when it is not refused or has no token."""
    try:
        _ = try_set(world, body)
    except refused:
        return refused.reason().or_else(String("(none)"))
    return String("(accepted)")


def _body(index: String, digest: String, extra: String = "") -> String:
    """The set of `web` 2.0 whose `release_index` and `release_index_digest` are the JSON fragments given (empty: left out)."""
    var out = String('{"service":"web","version":"2.0","min_up":{"storage":0,"frontend":0}')
    if index != "":
        out += String(',"release_index":', index)
    if digest != "":
        out += String(',"release_index_digest":', digest)
    return out + extra + "}"


# Proves: every set that names a release index it cannot take is refused with its token, and changes nothing: the desired state,
# the ops state and the audit are what they were.
# Catches: a tampered index stored, a refusal answered with another token, a pair of keys taken half, and a refused set that writes.
def test_a_set_over_an_index_it_cannot_take_is_refused_and_changes_nothing() raises:
    var world = ci_world()
    set_digest(world, WEB, "1.0", 1)
    var before = world.state()
    var text = index_text(WEB, "2.0", all_platforms())
    var good = sha(text)
    var tampered = text.replace(package_digest(1), package_digest(9))
    var cut = String(text[byte=: len(text.as_bytes()) - 1])
    var bodies = List[String]()
    var tokens = List[String]()
    bodies.append(_body('"' + text.replace('"', '\\"') + '"', ""))
    tokens.append("index_invalid")
    bodies.append(_body("", '"' + good + '"'))
    tokens.append("index_invalid")
    bodies.append(_body('"' + text.replace('"', '\\"') + '"', '"' + good + '"', ',"release_digest":"' + package_digest(1) + '"'))
    tokens.append("index_invalid")
    bodies.append(_body('"' + text.replace('"', '\\"') + '"', '"' + good.upper() + '"'))
    tokens.append("index_invalid")
    bodies.append(_body('"' + text.replace('"', '\\"') + '"', '"' + String(good[byte=:63]) + '"'))
    tokens.append("index_invalid")
    bodies.append(_body('{"digest":"' + good + '","packages":{}}', '"' + good + '"'))
    tokens.append("index_invalid")
    bodies.append(_body('"' + text.replace('"', '\\"') + '"', "5"))
    tokens.append("index_invalid")
    bodies.append(_body('"' + tampered.replace('"', '\\"') + '"', '"' + good + '"'))
    tokens.append("index_digest_mismatch")
    bodies.append(_body('"' + cut.replace('"', '\\"') + '"', '"' + good + '"'))
    tokens.append("index_digest_mismatch")
    for i in range(len(bodies)):
        assert_equal(_set_reason(world, bodies[i]), tokens[i], bodies[i])
        assert_true(world.state().same(before), bodies[i])


# Proves: an index that passed leaves the coordinator the digest of the index and no package, in the desired state and in the
# registry, and not the index's text; a coordinator started over what the store holds reads the same, and a version registered
# before keeps its row as it was.
# Catches: the index's bytes kept, a package read out of text the coordinator does not parse, a record that does not survive a
# restart, and a row of the registry rewritten.
def test_an_index_is_kept_as_its_digest_alone() raises:
    var world = ci_world()
    set_digest(world, WEB, "1.0", 1)
    var index = set_index(world, WEB, "2.0", all_platforms())
    for round in range(2):
        var held = world.rig.c.core.desired.get(WEB).value().copy()
        assert_equal(held.version.as_str(), "2.0")
        assert_false(Bool(held.release_digest))
        assert_equal(String(held.release_index.value().digest), index)
        assert_equal(len(held.release_index.value().packages), 0)
        var digests = world.rig.c.core.desired.digests(WEB)
        var record = IndexRecord(Digest.parse(index))
        assert_true(digests.get(Version.parse("2.0")).value() == Release.of_index(record^))
        assert_true(digests.get(Version.parse("1.0")).value() == Release.package(Digest.parse(package_digest(1))))
        restart_ci(world)


# Proves: a version already set with a release is not set with another: a second index for it, a package digest for an index and an
# index for a package digest are each `digest_conflict` and change nothing, while the same index again is accepted and changes
# nothing.
# Catches: a version whose packages changed under the same name taken because the digest of the release was compared only for a
# package digest, and a resend refused or rewritten.
def test_a_second_release_for_a_version_is_a_conflict() raises:
    var world = ci_world()
    _ = set_index(world, WEB, "2.0", all_platforms())
    var set_once = world.state()
    _ = set_index(world, WEB, "2.0", all_platforms())
    assert_true(world.state().same(set_once), "the same index again writes nothing")

    set_digest(world, WEB, "3.0", 5)
    var before = world.state()
    var two = List[Tuple[String, Int]]()
    two.append(all_platforms()[0])
    two.append(all_platforms()[1])
    var other = index_text(WEB, "2.0", two)
    var three = index_text(WEB, "3.0", all_platforms())
    var bodies = List[String]()
    bodies.append(index_body(WEB, "2.0", other, sha(other)))
    bodies.append('{"service":"web","version":"2.0","min_up":{},"release_digest":"' + package_digest(1) + '"}')
    bodies.append(index_body(WEB, "3.0", three, sha(three)))
    for i in range(len(bodies)):
        var kind = Optional[Int]()
        try:
            _ = try_set(world, bodies[i])
        except refused:
            kind = Optional[Int](refused.kind)
        assert_true(Bool(kind), "accepted: " + bodies[i])
        assert_equal(kind.value(), SetError.DIGEST_CONFLICT)
        assert_true(world.state().same(before), bodies[i])


# Proves: only the two refusals of an index have a token of their own; every other fault of a body is told as a bad request.
# Catches: a token given to a malformed body, which would tell CI its index was at fault.
def test_only_the_refusals_of_an_index_have_a_token() raises:
    assert_equal(DesiredError.index_invalid("why").reason().value(), "index_invalid")
    assert_equal(SetError.invalid(DesiredError.index_invalid("why")).reason().value(), "index_invalid")
    assert_equal(
        SetError.invalid(DesiredError.index_digest_mismatch()).reason().value(), "index_digest_mismatch"
    )
    var others = List[DesiredError]()
    others.append(DesiredError.malformed("x"))
    others.append(DesiredError.count())
    others.append(DesiredError.unknown_service())
    others.append(DesiredError.no_legacy_service())
    others.append(DesiredError.of_registry(RegistryError(RegistryError.MALFORMED, String("v"))))
    for i in range(len(others)):
        assert_false(Bool(others[i].reason()), String(others[i]))
        assert_false(Bool(SetError.invalid(others[i]).reason()))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
