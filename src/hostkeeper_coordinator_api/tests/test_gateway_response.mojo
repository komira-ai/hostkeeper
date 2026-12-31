# =============================================================================
# test_gateway_response.mojo -- the response half of the gateway: a response message as the canonical proto3 JSON a client reads.
# =============================================================================
#
# The port of the response half of crates/hostkeeper-coordinator/src/grpc/tests/gateway.rs, test by test (numbered in the order of gateway.rs):
#
#   13 gateway_converts_between_json_and_messages, the `to_json` half -> test_gateway_converts_between_json_and_messages
#
# What differs from the Rust file, and why:
#
# - Rust `to_json` takes one gRPC frame and returns `None` for bytes that are no frame (`[0, 0, 0]`) and for a frame that is no message
#   (`frame([0xff])`). `response_json` takes the message itself (the frame is `grpc_reply`'s, tested in test_gateway_status), so the
#   two refusals are the message `[0xff]`, and a message cut short, each INTERNAL with no message.
# - Rust compares parsed JSON (`serde_json::from_slice`), whose object key order is free; so does this file, by reading the members of
#   the parsed value, except where an object has one member and its text is the same in any order.
#
# New tests: default scalars, an enum, an `optional` with a default value, a 64-bit number, a `uint32` map and a repeated string are
# written as the canonical JSON writes them; an unknown field of a newer peer is dropped; every method of the table has a response
# that decodes from the empty message.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from json import parse_json_value
from proto_codec import encode_proto

from hostkeeper_proto.console import ConsoleAddress, ConsolePowerResponse, PowerAction, PowerState
from hostkeeper_proto.entry import Actor, AuditEntry as ProtoEntry
from hostkeeper_proto.operator import DesiredState, ExcludeResponse, SetDesiredResponse
from hostkeeper_proto.operator import WriteRecord as ProtoWriteRecord

from hostkeeper_coordinator_api.gateway_methods import is_method, method_count
from hostkeeper_coordinator_api.gateway_response import response_json

comptime EXCLUDE = "/hostkeeper.operator.v1.Hosts/Exclude"
comptime INTERNAL_EMPTY = "grpc-status 13"


def _index(path: String) raises -> Int:
    var found = is_method(path)
    assert_true(Bool(found), path)
    return found.value()


def _entry(
    seq: UInt64, by: Int, action: String, node_id: Optional[String], at_unix: Optional[UInt64]
) -> ProtoEntry:
    """An audit entry with the fields the tests vary; the other optionals are absent."""
    return ProtoEntry(
        seq,
        Actor(by),
        action.copy(),
        Optional[String](),
        node_id.copy(),
        Optional[String](),
        at_unix.copy(),
        Optional[String](),
        Optional[String](),
        Optional[String](),
    )


def _exclude_json(entry: ProtoEntry) raises -> String:
    """The JSON the gateway answers `Hosts/Exclude` with when the handler answers `entry`."""
    var bytes = encode_proto(ExcludeResponse(Optional[ProtoEntry](entry.copy())))
    return response_json(_index(EXCLUDE), Span(bytes))


def _refused(index: Int, bytes: List[UInt8]) -> String:
    """`ok` when `response_json` writes `bytes`, else the status it raises."""
    try:
        _ = response_json(index, Span(bytes))
        return String("ok")
    except e:
        return String(e)


# Catches: a response whose numbers lose their precision (a 64-bit number written as a JSON number), whose enum is written as a number,
# whose default fields are written (a client reads `seq: "0"` and `by: ACTOR_UNSPECIFIED` on every entry), or whose unset `optional` is
# written as its default.
def test_gateway_converts_between_json_and_messages() raises:
    """Proves: the response of `Hosts/Exclude` with an entry of seq 3, action `exclude` and node `h1` is the canonical JSON `{"entry":{"seq":"3","action":"exclude","nodeId":"h1"}}` (64-bit numbers as strings, lower camel names, the default `by` and every absent optional left out); an entry with only an action is `{"entry":{"action":"exclude"}}`; a response with no entry is `{}`."""
    var json = parse_json_value(_exclude_json(_entry(3, Actor.ACTOR_UNSPECIFIED, "exclude", Optional[String]("h1"), Optional[UInt64]())))
    var entry = json.get("entry")
    assert_equal(json.num_members(), 1)
    assert_equal(entry.num_members(), 3)
    assert_equal(entry.get("seq").as_string(), "3")
    assert_equal(entry.get("action").as_string(), "exclude")
    assert_equal(entry.get("nodeId").as_string(), "h1")
    assert_false(entry.has("by"))
    assert_false(entry.has("atUnix"))

    var only_action = _exclude_json(_entry(0, Actor.ACTOR_UNSPECIFIED, "exclude", Optional[String](), Optional[UInt64]()))
    assert_equal(parse_json_value(only_action).serialize(), '{"entry":{"action":"exclude"}}')

    var none = encode_proto(ExcludeResponse(Optional[ProtoEntry]()))
    assert_equal(response_json(_index(EXCLUDE), Span(none)), "{}")

    var all_default = _exclude_json(_entry(0, Actor.ACTOR_UNSPECIFIED, "", Optional[String](), Optional[UInt64]()))
    assert_equal(parse_json_value(all_default).serialize(), '{"entry":{}}')


# Catches: an enum written as a number, an `optional` field set to its default value dropped (presence lost), or a 64-bit number written
# as a JSON number.
def test_enums_presence_and_64_bit_numbers_are_written_as_proto3_json_writes_them() raises:
    """Proves: an enum is its name (`ACTOR_OPERATOR`), an `optional` field set to its default is kept (`"atUnix":"0"`, `"nodeId":""`), and the largest uint64 is the string `18446744073709551615`."""
    var json = parse_json_value(_exclude_json(_entry(UInt64.max, Actor.ACTOR_OPERATOR, "exclude", Optional[String](""), Optional[UInt64](0))))
    var entry = json.get("entry")
    assert_equal(entry.get("seq").as_string(), "18446744073709551615")
    assert_equal(entry.get("by").as_string(), "ACTOR_OPERATOR")
    assert_equal(entry.get("atUnix").as_string(), "0")
    assert_true(entry.has("nodeId"))
    assert_equal(entry.get("nodeId").as_string(), "")
    assert_equal(entry.num_members(), 5)

    var power = encode_proto(ConsolePowerResponse(PowerState(PowerState.POWER_STATE_ON), PowerAction(PowerAction.POWER_ACTION_CYCLE), Optional[ConsoleAddress]()))
    var shown = parse_json_value(response_json(_index("/hostkeeper.operator.v1.Console/Power"), Span(power)))
    assert_equal(shown.num_members(), 2)
    assert_equal(shown.get("state").as_string(), "POWER_STATE_ON")
    assert_equal(shown.get("sent").as_string(), "POWER_ACTION_CYCLE")


# Catches: a `uint32` map value written as a string (the web app reads the `storage` member of `minUp` as a number), a repeated string lost, or a message
# the handler left out written as an empty object.
def test_numbers_maps_and_lists_are_written_as_the_canonical_json_writes_them() raises:
    """Proves: the response of `Releases/SetDesired` writes a `uint32` map as JSON numbers (`"minUp":{"storage":2}`), a repeated string as a list (`"droppedRoles":["search"]`), a version as a string, and leaves out the empty `maxUpdating` map and the absent `record`."""
    var min_up = Dict[String, UInt32]()
    min_up["storage"] = 2
    var desired = DesiredState("1.5", Dict[String, UInt32](), min_up^, Optional[String](), Optional[String]())
    var roles = List[String]()
    roles.append("search")
    var bytes = encode_proto(SetDesiredResponse(Optional[DesiredState](desired^), Optional[ProtoWriteRecord](), roles^))
    var json = parse_json_value(response_json(_index("/hostkeeper.operator.v1.Releases/SetDesired"), Span(bytes)))
    assert_equal(json.num_members(), 2)
    assert_false(json.has("record"))
    var shown = json.get("desired")
    assert_equal(shown.get("version").as_string(), "1.5")
    assert_false(shown.has("maxUpdating"))
    assert_true(shown.get("minUp").get("storage").is_number())
    assert_equal(shown.get("minUp").get("storage").as_int64(), 2)
    assert_equal(shown.get("minUp").num_members(), 1)
    assert_equal(json.get("droppedRoles").array_len(), 1)
    assert_equal(json.get("droppedRoles").element_at(0).as_string(), "search")


# Catches: a response that does not decode answered 200 with a body the client cannot read, an error that carries text of the decoder (a
# path or a byte offset), or a field of a newer peer that reaches the client.
def test_a_response_that_does_not_decode_is_internal_with_no_message_and_an_unknown_field_is_dropped() raises:
    """Proves: a message that is not protobuf (`[0xff]`) and one cut short (a length that runs past its end) are INTERNAL with no message and nothing else; a field the schema does not have, as a newer peer sends, is left out of the JSON."""
    var index = _index(EXCLUDE)
    var garbled: List[UInt8] = [0xFF]
    assert_equal(_refused(index, garbled), INTERNAL_EMPTY)
    var cut: List[UInt8] = [0x0A, 0x05, 0x01]
    assert_equal(_refused(index, cut), INTERNAL_EMPTY)
    var entry = _entry(3, Actor.ACTOR_UNSPECIFIED, "exclude", Optional[String](), Optional[UInt64]())
    var bytes = encode_proto(ExcludeResponse(Optional[ProtoEntry](entry^)))
    bytes.append(0x98)
    bytes.append(0x06)
    bytes.append(0x05)
    var shown = parse_json_value(response_json(index, Span(bytes)))
    assert_equal(shown.num_members(), 1)
    assert_equal(shown.get("entry").get("action").as_string(), "exclude")


# Catches: a method of the table whose response is not written (a hole in the table that answers every success as INTERNAL).
def test_every_method_writes_the_empty_response_as_an_empty_object() raises:
    """Proves: for every method of the table, the empty message is a response and its JSON is `{}`."""
    for i in range(method_count()):
        var nothing = List[UInt8]()
        assert_equal(response_json(i, Span(nothing)), "{}", String("method ", i))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
