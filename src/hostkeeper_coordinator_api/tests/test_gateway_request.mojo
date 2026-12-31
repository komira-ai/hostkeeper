# =============================================================================
# test_gateway_request.mojo -- the request half of the gateway: how large a body each method reads, the null step of `Releases.SetDesired`,
# and the JSON a method's request is read from.
# =============================================================================
#
# The port of the request-side tests of crates/hostkeeper-coordinator/src/grpc/tests, test by test:
#
#   gateway.rs (gateway.md 5.1 test 8) gateway_body_is_bounded                          -> test_gateway_body_is_bounded
#   gateway.rs (test 13) gateway_converts_between_json_and_messages, the request half   -> test_gateway_converts_between_json_and_messages
#   gateway.rs (test 7) gateway_refuses_bad_json_and_unknown_fields                     -> test_gateway_refuses_bad_json_and_unknown_fields
#   targets.rs the_null_step_passes_every_body_it_has_nothing_to_drop_from_unchanged    -> test_the_null_step_passes_every_body_it_has_nothing_to_drop_from_unchanged
#   targets.rs the_null_step_drops_the_null_platforms_and_nothing_else                  -> test_the_null_step_drops_the_null_platforms_and_nothing_else
#   targets.rs the_null_step_refuses_targets_that_name_no_platform                      -> test_the_null_step_refuses_targets_that_name_no_platform
#
# What differs from the Rust file, and why:
#
# - Rust test 8 sends the body padded to 4096 and 4097 bytes through `route` and watches the state files; the read of the body is the
#   pipeline's (`test_gateway_vectors`, G10 asserts the end-to-end 4096/4097 rows). Here the limit each method reads is asserted by
#   `operator_limit`, the number the pipeline compares the body with, for every method of the table.
# - Rust test 7 asserts a refused body leaves the state files unchanged; `request_message` has no state, so what is asserted is that each
#   body is refused as INVALID_ARGUMENT `invalid_request` and nothing else (the unchanged state is G10's).
# - Rust `to_message` returns a prost `DynamicMessage`; `request_message` returns the encoded protobuf bytes, decoded here with
#   `decode_proto` into the method's request type.
#
# Differences of komira's strict JSON decoder from prost-reflect (gateway.md 3.1), pinned here and not hidden: a document that states
# one field in both spellings (`nodeId` and `node_id`) is refused (Rust takes the last); both are 400 `invalid_request` for a real client.
#
# New tests: the body each method reads for every method of the table, the spellings and the null of a field, enum names and numbers,
# the oneof, a nested unknown field, a null target before the null step, bytes that are not UTF-8, the nesting limit, the last of two
# `targets` members, a request that every method of the table refuses with an unknown field and accepts empty.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from json import parse_json_value
from proto_codec import decode_proto

from hostkeeper_proto.console import ConsolePowerRequest, PowerAction
from hostkeeper_proto.operator import ExcludeRequest, ForceRequest, SetDesiredRequest

from hostkeeper_coordinator_api.gateway_methods import is_method, method_at, method_count
from hostkeeper_coordinator_api.gateway_request import operator_limit, request_message, without_null_targets
from hostkeeper_coordinator_api.grpc_status import GRPC_INVALID_ARGUMENT, GrpcStatus

comptime EXCLUDE = "/hostkeeper.operator.v1.Hosts/Exclude"
comptime SET_DESIRED = "/hostkeeper.operator.v1.Releases/SetDesired"
comptime EXCLUDE_BODY = '{"service":"kbf","nodeId":"h1","reason":"gone"}'
comptime SET_BODY = '{"service":"kbf","desired":{"version":"2.0","minUp":{"storage":1,"frontend":0}}}'
comptime INVALID = "grpc-status 3: invalid_request"
comptime TARGET_INVALID = "grpc-status 3: target_invalid"


def _index(path: String) raises -> Int:
    """The index of the gateway method at `path`."""
    var found = is_method(path)
    assert_true(Bool(found), path)
    return found.value()


def _read(path: String, text: String) -> String:
    """`ok` when `request_message` of the method at `path` accepts the JSON `text`, else the status it raises."""
    try:
        _ = request_message(is_method(path).value(), text.as_bytes())
        return String("ok")
    except e:
        return String(e)


def _read_bytes(path: String, bytes: List[UInt8]) -> String:
    """`ok` when `request_message` accepts the bytes, else the status it raises."""
    try:
        _ = request_message(is_method(path).value(), Span(bytes))
        return String("ok")
    except e:
        return String(e)


def _null_step(text: String) -> String:
    """What `without_null_targets` makes of `text`: the text it gives back, or `refused <status>`."""
    try:
        return without_null_targets(text)
    except e:
        return String("refused ", e)


# Catches: a limit that moved (the 256 KiB of a release lost to the 4 KiB of every other method, a 64 KiB host-group body cut to 4 KiB),
# or a method that reads more than it should (a body of the size the gateway promises to refuse).
def test_gateway_body_is_bounded() raises:
    """Proves: `operator_limit` is 4096 for `Hosts/Exclude` and for every method of the table but three, 262144 for `Releases/SetDesired` and `Repositories/Put`, and 65536 for `HostGroups/Put`; a body of exactly the limit is within it and one byte more is not."""
    var exclude = operator_limit(_index(EXCLUDE))
    assert_equal(exclude, 4096)
    assert_true(4096 <= exclude)
    assert_false(4097 <= exclude)
    var set_desired = operator_limit(_index(SET_DESIRED))
    assert_equal(set_desired, 262144)
    assert_true(262144 <= set_desired)
    assert_false(262145 <= set_desired)
    assert_equal(operator_limit(_index("/hostkeeper.operator.v1.Repositories/Put")), 262144)
    var groups = operator_limit(_index("/hostkeeper.operator.v1.HostGroups/Put"))
    assert_equal(groups, 65536)
    assert_true(65536 <= groups)
    assert_false(65537 <= groups)
    var others = List[String]()
    others.append("/hostkeeper.operator.v1.Hosts/List")
    others.append("/hostkeeper.operator.v1.Services/Put")
    others.append("/hostkeeper.operator.v1.Audit/List")
    others.append("/hostkeeper.operator.v1.Layout/Get")
    others.append("/hostkeeper.operator.v1.Ssh/SignUserCert")
    others.append("/hostkeeper.operator.v1.HostGroups/Get")
    others.append("/hostkeeper.operator.v1.Releases/Converge")
    for i in range(len(others)):
        assert_equal(operator_limit(_index(others[i])), 4096, others[i])
    var larger = 0
    for i in range(method_count()):
        if operator_limit(i) != 4096:
            larger += 1
    assert_equal(larger, 3)


# Catches: a request read leniently (a second document, trailing text, a field the message does not have, a value of the wrong type, a
# document that is not an object) where the gateway must answer `invalid_request` and call nothing.
def test_gateway_refuses_bad_json_and_unknown_fields() raises:
    """Proves: for `Hosts/Exclude`, a text that is not JSON, a document followed by `x`, two documents, an unknown field, a number where a string is wanted, an array and an empty body are each refused INVALID_ARGUMENT `invalid_request` and nothing else."""
    var bodies = List[String]()
    bodies.append("this is not json")
    bodies.append('{"service":"kbf","nodeId":"h1","reason":"gone"} x')
    bodies.append('{"service":"kbf"}{"service":"kbf"}')
    bodies.append('{"service":"kbf","nodeId":"h1","reason":"gone","bogus":1}')
    bodies.append('{"service":5,"nodeId":"h1","reason":"gone"}')
    bodies.append('["kbf"]')
    bodies.append("")
    bodies.append("{")
    bodies.append("{} {}")
    bodies.append('{"bogus":1}')
    for i in range(len(bodies)):
        assert_equal(_read(EXCLUDE, bodies[i]), INVALID, bodies[i])


# Catches: a request read into the wrong message, a field name lost on the way (`nodeId` read as empty), or a body the JSON of a client
# (`hk`, the web app) sends that the gateway refuses.
def test_gateway_converts_between_json_and_messages() raises:
    """Proves: the request of `Hosts/Exclude` is read from its canonical JSON into service `kbf`, node `h1`, reason `gone`, `abandon` false; the original proto spelling `node_id`, white space around the document and a `null` field are read as well, a `null` leaving the field at its default; `Releases/SetDesired` reads its desired state and the minimum of each role."""
    var read = decode_proto[ExcludeRequest](request_message(_index(EXCLUDE), String(EXCLUDE_BODY).as_bytes()))
    assert_equal(read.service, "kbf")
    assert_equal(read.node_id, "h1")
    assert_equal(read.reason, "gone")
    assert_false(read.abandon)

    var snake = decode_proto[ExcludeRequest](
        request_message(_index(EXCLUDE), String('{"service":"kbf","node_id":"h1","reason":"gone"}').as_bytes())
    )
    assert_equal(snake.node_id, "h1")
    var spaced = decode_proto[ExcludeRequest](
        request_message(_index(EXCLUDE), String(' \n\t{"service" : "kbf" , "nodeId":"h1","abandon":true}\r\n ').as_bytes())
    )
    assert_equal(spaced.service, "kbf")
    assert_true(spaced.abandon)
    var nulled = decode_proto[ExcludeRequest](
        request_message(_index(EXCLUDE), String('{"service":"kbf","nodeId":null,"reason":"gone"}').as_bytes())
    )
    assert_equal(nulled.node_id, "")
    assert_equal(nulled.reason, "gone")
    var empty = decode_proto[ExcludeRequest](request_message(_index(EXCLUDE), String("{}").as_bytes()))
    assert_equal(empty.service, "")

    var set_request = decode_proto[SetDesiredRequest](request_message(_index(SET_DESIRED), String(SET_BODY).as_bytes()))
    assert_equal(set_request.service, "kbf")
    assert_equal(set_request.desired.value().version, "2.0")
    assert_equal(Int(set_request.desired.value().min_up["storage"]), 1)
    assert_equal(Int(set_request.desired.value().min_up["frontend"]), 0)
    assert_equal(len(set_request.desired.value().min_up), 2)
    assert_equal(len(set_request.targets), 0)


# Catches: an enum read by a name it does not have (the generated zero value in its place), a number refused, or both fields of a oneof read.
def test_enums_oneofs_and_nested_messages_are_read_strictly() raises:
    """Proves: an enum is read by its proto name or its number and a name the enum lacks, a name in lower case and a non-scalar are refused; two arms of a `oneof` in one document are refused and one arm is read; an unknown field inside a nested message is refused, and a message field set to `null` is left unset."""
    var power = "/hostkeeper.operator.v1.Console/Power"
    var by_name = decode_proto[ConsolePowerRequest](
        request_message(_index(power), String('{"hostId":"h1","action":"POWER_ACTION_ON"}').as_bytes())
    )
    assert_equal(by_name.action.value, PowerAction.POWER_ACTION_ON)
    var by_number = decode_proto[ConsolePowerRequest](
        request_message(_index(power), String('{"hostId":"h1","action":5}').as_bytes())
    )
    assert_equal(by_number.action.value, PowerAction.POWER_ACTION_CYCLE)
    assert_equal(_read(power, '{"hostId":"h1","action":"POWER_ACTION_NOPE"}'), INVALID)
    assert_equal(_read(power, '{"hostId":"h1","action":"power_action_on"}'), INVALID)
    assert_equal(_read(power, '{"hostId":"h1","action":[]}'), INVALID)

    var force = "/hostkeeper.operator.v1.Releases/Force"
    assert_equal(_read(force, '{"service":"kbf","version":"1.0","reason":"r","role":"web"}'), "ok")
    assert_equal(_read(force, '{"service":"kbf","version":"1.0","reason":"r","fleet":{"confirmService":"kbf"}}'), "ok")
    assert_equal(_read(force, '{"service":"kbf","version":"1.0","reason":"r","role":"web","fleet":{"confirmService":"kbf"}}'), INVALID)
    var one = decode_proto[ForceRequest](
        request_message(_index(force), String('{"service":"kbf","version":"1.0","reason":"r","role":"web"}').as_bytes())
    )
    assert_equal(one.role.value(), "web")
    assert_false(Bool(one.fleet))

    assert_equal(_read(SET_DESIRED, '{"service":"kbf","desired":{"version":"2.0","bogus":1}}'), INVALID)
    assert_equal(_read(SET_DESIRED, '{"service":"kbf","desired":null}'), "ok")
    assert_equal(_read(SET_DESIRED, '{"service":"kbf","desired":"2.0"}'), INVALID)


# Catches: a decoder that is more lenient than the Rust one where the gateway promises a refusal, or stricter where a client's JSON must pass.
def test_the_differences_of_the_json_decoder_from_the_rust_one_are_the_ones_the_gateway_pins() raises:
    """Proves: a field stated in both spellings is refused (Rust takes the last), a text that is not UTF-8 is refused, a document nested deeper than 128 levels, one starting with a byte-order mark and one with an escape that is no escape are refused, and a document nested to the limit inside an unknown field is refused as the unknown field it is."""
    assert_equal(_read(EXCLUDE, '{"service":"kbf","nodeId":"a","node_id":"b"}'), INVALID)
    var broken = List[UInt8](String('{"service":"').as_bytes())
    broken.append(0xFF)
    broken.extend(String('"}').as_bytes())
    assert_equal(_read_bytes(EXCLUDE, broken), INVALID)
    var bom = List[UInt8]()
    bom.append(0xEF)
    bom.append(0xBB)
    bom.append(0xBF)
    bom.extend(String(EXCLUDE_BODY).as_bytes())
    assert_equal(_read_bytes(EXCLUDE, bom), INVALID)
    assert_equal(_read(EXCLUDE, '{"service":"a\\qb"}'), INVALID)
    var deep = String()
    for _ in range(200):
        deep += "["
    for _ in range(200):
        deep += "]"
    assert_equal(_read(EXCLUDE, '{"service":' + deep + "}"), INVALID)
    assert_equal(_read(EXCLUDE, '{"bogus":' + deep + "}"), INVALID)


# Catches: a null `targets` value that reaches the decoder when the null step is skipped, and one that the null step leaves behind.
def test_a_null_target_is_refused_by_the_decoder_and_dropped_by_the_null_step() raises:
    """Proves: `request_message` alone refuses a `targets` map whose value is `null` (the null step exists for that), accepts a map whose values are lists, and reads the null step's output into one platform."""
    var with_null = '{"service":"kbf","targets":{"linux-arm64":null,"macos-arm64":{"entries":[]}}}'
    assert_equal(_read(SET_DESIRED, with_null), INVALID)
    var dropped = without_null_targets(with_null)
    assert_equal(_read(SET_DESIRED, dropped), "ok")
    var read = decode_proto[SetDesiredRequest](request_message(_index(SET_DESIRED), dropped.as_bytes()))
    assert_equal(len(read.targets), 1)
    assert_true("macos-arm64" in read.targets)
    assert_equal(_read(SET_DESIRED, '{"service":"kbf","targets":{"macos-arm64":{"entries":[]}}}'), "ok")


# Catches: a method of the table whose request is not read (a hole in the table that answers every call as `invalid_request`), or one that
# reads what it should refuse.
def test_every_method_reads_an_empty_request_and_refuses_an_unknown_field() raises:
    """Proves: for every method of the table, the empty object is a request, `{"bogus":1}`, an empty body and a body that is not JSON are each INVALID_ARGUMENT `invalid_request`."""
    for i in range(method_count()):
        var path = method_at(i).path.copy()
        try:
            _ = request_message(i, String("{}").as_bytes())
        except e:
            assert_true(False, String(path, " refuses {}: ", e))
        var bad = List[String]()
        bad.append('{"bogus":1}')
        bad.append("")
        bad.append("not json")
        bad.append("[]")
        bad.append("{} {}")
        for j in range(len(bad)):
            assert_equal(_read(path, bad[j]), INVALID, String(path, " ", bad[j]))


# Catches: a null step that rewrites a body it had nothing to drop from (whitespace, key order and numbers must arrive as they came).
def test_the_null_step_passes_every_body_it_has_nothing_to_drop_from_unchanged() raises:
    """Proves: the null step gives back, byte for byte, a body that is not JSON, JSON that is not an object, an object with no `targets`, a `targets` that is not an object, and a `targets` object with no `null`, odd spacing and key order included."""
    var texts = List[String]()
    texts.append("not json")
    texts.append("")
    texts.append("[1, 2]")
    texts.append('{"service": "kbf"}')
    texts.append('{"targets": null}')
    texts.append('{"targets": [null]}')
    texts.append('{"targets":  "linux-x86_64"}')
    texts.append('{ "targets" : { "macos-arm64" : { "entries" : [ ] } } , "service":"kbf" }')
    for i in range(len(texts)):
        assert_equal(_null_step(texts[i]), texts[i], texts[i])


# Catches: a null step that drops more than the null platforms (another null in the body) or less (a platform with a list lost to the
# rewrite).
def test_the_null_step_drops_the_null_platforms_and_nothing_else() raises:
    """Proves: the null step drops the platforms of `targets` whose value is `null` and nothing else: the other platforms, the other members of the body and a `null` outside `targets` are as they were."""
    var given = '{"service":"kbf","targets":{"linux-arm64":null,"macos-arm64":{"entries":[]},"linux-x86_64":null},"desired":{"version":"2.0","note":null}}'
    var out = parse_json_value(without_null_targets(given))
    assert_equal(out.num_members(), 3)
    assert_equal(out.get("service").as_string(), "kbf")
    var targets = out.get("targets")
    assert_equal(targets.num_members(), 1)
    assert_true(targets.has("macos-arm64"))
    assert_equal(targets.get("macos-arm64").get("entries").array_len(), 0)
    var desired = out.get("desired")
    assert_equal(desired.get("version").as_string(), "2.0")
    assert_true(desired.has("note"))
    assert_true(desired.get("note").is_null())


# Catches: a set whose targets name no platform that is accepted, a refusal with another code or token, or a body whose other members
# change the answer.
def test_the_null_step_refuses_targets_that_name_no_platform() raises:
    """Proves: a `targets` object that is empty from the start, or empty once its `null`s are dropped, is refused INVALID_ARGUMENT `target_invalid` and nothing else."""
    var texts = List[String]()
    texts.append('{"targets":{}}')
    texts.append('{"targets":{"linux-x86_64":null}}')
    texts.append('{"service":"kbf","targets":{"linux-arm64":null,"macos-arm64":null}}')
    for i in range(len(texts)):
        assert_equal(_null_step(texts[i]), String("refused ", TARGET_INVALID), texts[i])


# Catches: a duplicated `targets` member read as its first (the Rust reads the last, as serde's map does).
def test_the_null_step_reads_the_last_of_two_targets_members() raises:
    """Proves: with two `targets` members the null step acts on the last, as serde_json's map does: a last with no `null` leaves the body as it came, a last that is empty is `target_invalid`, a last with a `null` drops it."""
    var kept = '{"targets":{"a":null},"targets":{"b":{"entries":[]}}}'
    assert_equal(_null_step(kept), kept)
    assert_equal(
        _null_step('{"targets":{"a":{"entries":[]}},"targets":{}}'),
        String("refused ", TARGET_INVALID),
    )
    var dropped = parse_json_value(without_null_targets('{"targets":{"a":{"entries":[]}},"targets":{"b":null,"c":{"entries":[]}}}'))
    var targets = dropped.get("targets")
    assert_equal(targets.num_members(), 1)
    assert_true(targets.has("c"))
    assert_false(targets.has("a"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
