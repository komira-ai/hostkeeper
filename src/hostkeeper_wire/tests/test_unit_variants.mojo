# An enum of unit variants read as serde_json reads one: a string, or an object
# of one member, the variant's name, whose value is `null`. The accepted and
# refused spellings of the wire, both ways, are in the shared fixture
# (test_wire_fixtures); these tests hold the refusals' words and every enum's
# reader.

from std.testing import assert_equal, assert_true

from json import JsonValue, parse_json_value

from hostkeeper_wire.wire import Health, Outcome
from hostkeeper_wire.wire_report import Class, CommitState, Phase


def _json(text: String) raises -> JsonValue:
    return parse_json_value(text)


def _refusal(document: String) raises -> String:
    var value = _json(document)
    try:
        _ = Health.from_json(value)
    except e:
        return e.text.copy()
    raise Error("read as a health: " + document)


def test_every_enum_reads_its_name_as_an_object_whose_value_is_null() raises:
    # serde_json reads `{"name":null}` as the unit variant `name`, for every
    # enum the wire carries. Catches one of the readers left on strings alone.
    assert_true(Health.from_json(_json('{"absent":null}')) == Health.ABSENT)
    assert_true(Outcome.from_json(_json('{"failed":null}')) == Outcome.FAILED)
    assert_true(Class.from_json(_json('{"environment":null}')) == Class.ENVIRONMENT)
    assert_true(Phase.from_json(_json('{"halt":null}')) == Phase.HALT)
    assert_true(CommitState.from_json(_json('{"committed":null}')) == CommitState.COMMITTED)
    assert_true(Health.from_json(_json('"healthy"')) == Health.HEALTHY)


def test_an_object_that_is_no_unit_variant_is_refused() raises:
    # An object of no member or of two, a member whose value is not `null`, and
    # a name that is no variant are each refused with serde's words. Catches the
    # first member taken from an object of two, and a variant carrying a value.
    assert_equal(_refusal("{}"), "invalid value: map, expected map with a single key")
    assert_equal(
        _refusal('{"healthy":null,"absent":null}'), "invalid value: map, expected map with a single key"
    )
    assert_equal(_refusal('{"healthy":1}'), "invalid type: integer `1`, expected unit")
    assert_equal(_refusal('{"healthy":{}}'), "invalid type: map, expected unit")
    assert_equal(
        _refusal('{"fine":null}'), "unknown variant `fine`, expected one of `healthy`, `unhealthy`, `absent`"
    )
    assert_equal(_refusal("[]"), "invalid type: sequence, expected a string")
    assert_equal(_refusal("5"), "invalid type: integer `5`, expected a string")


def main() raises:
    test_an_object_that_is_no_unit_variant_is_refused()
    test_every_enum_reads_its_name_as_an_object_whose_value_is_null()
    print("test_unit_variants: PASS")
