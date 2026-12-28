# =============================================================================
# test_types_trusted_publishers.mojo -- the serde form of trusted_publishers.rs: TrustedPublisher.
# =============================================================================
#
# trusted_publishers.rs has no unit test of its serde form; the ops file test `FULL` of src/ops_tests.rs holds one entry
# with every field (`ref` named `git_ref` in the struct) and src/store/postgres/state_tests.rs writes the same entry to a
# JSON column. These tests assert that entry's form, what is left out when empty, and the refusals of
# `deny_unknown_fields`. Not ported, because they test logic that is not ported: the admission of a verified token
# (service_tests/publishers_tests.rs), the allow-list import, and the operator calls (grpc/tests/trusted_publishers.rs).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.trusted_publishers import TrustedPublisher


def _refusal(text: String) raises -> String:
    try:
        _ = TrustedPublisher.from_json(parse_document(text))
    except e:
        return String(e)
    return String("read")


def _full() -> TrustedPublisher:
    var called = List[String]()
    called.append("acme/hk/.github/workflows/set.yml@abc")
    var groups = List[String]()
    groups.append("lab")
    return TrustedPublisher(
        "acme/kbf", ".github/workflows/release.yml", "refs/heads/main", "prod", "42", called^,
        Optional[List[String]](groups^),
    )


comptime _FULL_TEXT = (
    '{"repository":"acme/kbf","workflow":".github/workflows/release.yml","ref":"refs/heads/main",'
    '"environment":"prod","repository_id":"42","called_workflows":["acme/hk/.github/workflows/set.yml@abc"],'
    '"host_groups":["lab"]}'
)


# Proves the entry of the ops file's full example reads into its fields (the `ref` member is `git_ref`) and writes back to
# the same text with the members in declaration order. Catches a `ref` written as `git_ref`, or a field dropped.
def test_an_entry_reads_and_writes_its_ref_as_ref() raises:
    var read = TrustedPublisher.from_json(parse_document(String(_FULL_TEXT)))
    assert_equal(read, _full())
    assert_equal(read.git_ref, "refs/heads/main")
    assert_equal(write_text(_full().to_json()), String(_FULL_TEXT))
    assert_true(Bool(read.host_groups))


# Proves an entry that names nothing is written with its three always-written fields, empty, and the other four left out;
# `{}` reads as that entry; an empty host-group list is not none and is written. Catches an empty environment written, or
# a limit to no groups dropped (it means no group may deploy).
def test_an_entry_leaves_out_what_is_empty() raises:
    var empty = TrustedPublisher()
    assert_equal(write_text(empty.to_json()), '{"repository":"","workflow":"","ref":""}')
    assert_equal(TrustedPublisher.from_json(parse_document("{}")), empty)
    assert_false(Bool(empty.host_groups))
    var none_allowed = TrustedPublisher.from_json(parse_document('{"host_groups":[]}'))
    assert_true(Bool(none_allowed.host_groups))
    assert_equal(write_text(none_allowed.to_json()), '{"repository":"","workflow":"","ref":"","host_groups":[]}')
    assert_true(none_allowed != empty)
    var null_groups = TrustedPublisher.from_json(parse_document('{"host_groups":null}'))
    assert_false(Bool(null_groups.host_groups))


# Proves each field set alone makes the entry unequal to the empty one, and the text of an entry names its claims.
# Catches an equality that ignores a field.
def test_every_field_is_part_of_the_entry() raises:
    var empty = TrustedPublisher()
    var names = List[String]()
    names.append("repository")
    names.append("workflow")
    names.append("ref")
    names.append("environment")
    names.append("repository_id")
    for i in range(len(names)):
        var one = TrustedPublisher.from_json(parse_document(String('{"') + names[i] + '":"x"}'))
        assert_true(one != empty)
        assert_equal(TrustedPublisher.from_json(parse_document(write_text(one.to_json()))), one)
    var called = TrustedPublisher.from_json(parse_document('{"called_workflows":["a"]}'))
    assert_true(called != empty)
    assert_equal(
        String(_full()),
        'TrustedPublisher { repository: "acme/kbf", workflow: ".github/workflows/release.yml", git_ref:'
        ' "refs/heads/main", environment: "prod", repository_id: "42", called_workflows:'
        ' ["acme/hk/.github/workflows/set.yml@abc"] }',
    )


# Proves the refusals have serde's words: an unknown member with every field listed (`git_ref` is not a member name), a
# field of the wrong type, a list that is no list, and a field named twice. Catches an entry that skips an unknown key.
def test_an_entry_that_is_not_one_is_refused() raises:
    assert_equal(
        _refusal('{"git_ref":"main"}'),
        "unknown field `git_ref`, expected one of `repository`, `workflow`, `ref`, `environment`, `repository_id`,"
        " `called_workflows`, `host_groups`",
    )
    assert_equal(_refusal('{"repository":1}'), "invalid type: integer `1`, expected a string")
    assert_equal(_refusal('{"repository":null}'), "invalid type: null, expected a string")
    assert_equal(_refusal('{"called_workflows":"a"}'), 'invalid type: string "a", expected a sequence')
    assert_equal(_refusal('{"host_groups":"a"}'), 'invalid type: string "a", expected a sequence')
    assert_equal(_refusal('{"ref":"a","ref":"b"}'), "duplicate field `ref`")
    assert_equal(_refusal('["acme/kbf","w","refs/heads/main"]'), "read")
    assert_equal(_refusal("[]"), "read")
    assert_equal(_refusal("true"), "invalid type: boolean `true`, expected struct TrustedPublisher")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
