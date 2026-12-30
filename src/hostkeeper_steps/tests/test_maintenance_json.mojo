# =============================================================================
# test_maintenance_json.mojo -- the maintenance record's JSON, both ways: the bytes serde_json writes, and what serde accepts.
# =============================================================================
#
# New in the Mojo port. In Rust the record's JSON is a `#[derive(Serialize, Deserialize)]` and two `with` modules, tested through
# the store (tests/maintenance_run/record.rs, ported in `test_maintenance_record`); komira's `json` has no typed reader, so
# `maintenance_json` writes and reads the members by hand and each row of what the derive does is held here on its own: the
# bytes written, the words of the kinds and steps, serde's refusals in serde's words, and what is read though it is not written.
#
# Files read, staged from //crates/hostkeeper-steps:tests/fixtures/maintenance-record under golden/maintenance-record: full.json
# and fresh.json (written by the Rust crate with `to_vec_pretty`; its own test holds the Rust bytes to them, so they end without a
# line feed) and documented.json (a record of the documented schema with a key of a later release, written by hand).
#
# Tests (each proves, and catches):
#   test_the_pretty_bytes_of_the_full_and_the_fresh_record_are_the_fixtures -- `record_to_pretty` of `full_record()` and
#     `fresh_record()` is, byte for byte, what the Rust crate wrote to the two files, and the files read back to those records.
#     Catches a member order, a layout, a key written for a member that is not set, or a boot id written another way, that the
#     Rust daemon could not read or would write otherwise.
#   test_the_one_line_json_is_in_serde_order -- `record_to_json` of the full and the fresh record is the one line serde_json
#     writes: members in field order, the optional ones last and only when set, `reboot_under_way` after `applied`. Catches a
#     member written out of order.
#   test_a_record_reads_back_from_each_form_it_is_written_in -- the value, the one line and the pretty text of the full record
#     each read back to the record. Catches a writer and a reader that do not agree.
#   test_every_kind_and_step_word_both_ways -- each of the six kinds and six steps is written as its snake_case word and read from
#     it; `names` lists them in order; `from_name` knows no other. Catches a word renamed, which is a change of the format.
#   test_the_unknown_variant_texts -- a kind or a step that is not one is refused with serde's `unknown variant ... expected one
#     of ...`, and one that is not a string is `invalid type`. Catches a refusal that does not say which words there are.
#   test_the_wrong_types_of_the_record_are_refused_in_serdes_words -- a record that is no object, `kinds` that is no array, a kind
#     entry that is no object, a service that is no string, a boolean that is no boolean and a boot id that is no string are each
#     `invalid type` naming what was found. Catches a value of another type read as a default.
#   test_a_number_is_held_to_its_types_range -- `order_try` negative, fractional or beyond 64 bits and `schema` beyond 32 bits are
#     refused as serde refuses them. Catches a count wrapped or truncated.
#   test_a_null_is_an_absent_optional_member -- `deferred`, `halted`, `put_back` and `reboot_under_way` as `null` read as none,
#     like absent ones, and a required member as `null` is refused. Catches `null` read as a text, or a required member defaulted.
#   test_each_missing_member_is_named -- each member the record requires, taken away in turn, is `missing field` naming it.
#     Catches a required member defaulted, which would let a damaged record read.
#   test_unknown_members_are_ignored_at_every_level -- a key a later release adds, in the record and in a kind entry, is ignored.
#     Catches a record of a later release refused (B8).
#   test_a_boot_id_and_a_service_name_that_are_not_ones_are_refused -- a boot id of white space and a service name that breaks
#     the grammar are refused with the error's own text, and a boot id is read trimmed. Catches a record read with an empty boot
#     id, which `Stamp.same_boot` could take for the host's own.
#   test_the_reader_does_not_check_the_rules_of_a_record -- a record with an empty run id reads (the store runs `check` and calls
#     a failure corrupt). Catches the reader and the store each judging, with two texts for one refusal.
#   test_the_newer_schema_is_read_only_where_it_is_a_whole_number_above_this_one -- `maintenance_newer_schema` gives the schema
#     for a whole number above 1 (up to 64 bits) and none for 1, 0, a negative, a fraction, an exponent, a string, `null`, a
#     number beyond 64 bits, a missing one or a value that is no object. Catches a newer record taken for this one, or a damaged
#     one taken for a newer one that is then left unrepaired.
#   test_the_documented_fixture_reads_and_is_the_text_of_the_rig -- the file `documented.json` is the text `documented_json()`
#     gives and reads to the record it holds, its key of a later release ignored. Catches a fixture and the rig's copy drifting.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._json import JsonShape, parse
from hostkeeper_steps._sys import read_file, read_text
from hostkeeper_steps.maintenance_json import (
    kind_from_value,
    kind_to_value,
    maintenance_newer_schema,
    record_from_value,
    record_to_json,
    record_to_pretty,
    record_to_value,
    step_from_value,
    step_to_value,
)
from hostkeeper_steps.maintenance_record import Kind, MaintenanceRecord, RunStep
from hostkeeper_steps.maintenance_rig import documented_json, fresh_record, full_record

def _base() -> String:
    """The one-line text of `fresh_record()`."""
    return String(
        '{"schema":1,"run_id":"run-1","order_id":"order-1","order_try":1,'
        '"kinds":[{"kind":"linux","applied":false}],"services":["a"],"drained":[],"step":"stage","running":false}'
    )


def _same_bytes(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _text_of(bytes: List[UInt8]) -> String:
    return String(unsafe_from_utf8=Span(bytes))


def _read(text: String) raises -> MaintenanceRecord:
    """The record `text` holds."""
    var value = parse(text)
    return record_from_value(value)


def _bad(text: String) raises -> String:
    """The message the record `text` is refused with; empty when it reads."""
    var value = parse(text)
    try:
        _ = record_from_value(value)
    except e:
        return String(e)
    return String()


def _kind_bad(text: String) raises -> String:
    """The message the kind `text` (a JSON text) is refused with; empty when it reads."""
    var value = parse(text)
    try:
        _ = kind_from_value(value)
    except e:
        return String(e)
    return String()


def _step_bad(text: String) raises -> String:
    """The message the step `text` (a JSON text) is refused with; empty when it reads."""
    var value = parse(text)
    try:
        _ = step_from_value(value)
    except e:
        return String(e)
    return String()


# Proves the bytes of the writer are those the Rust crate wrote for the record with every member set and for a new one, and that
# each file reads back to its record. Catches a member order, a layout, a key written for a member that is not set, or a boot id
# written another way, that the Rust daemon could not read or would write otherwise.
def test_the_pretty_bytes_of_the_full_and_the_fresh_record_are_the_fixtures() raises:
    var full = full_record()
    var fresh = fresh_record()
    var full_file = read_file("golden/maintenance-record/full.json")
    var fresh_file = read_file("golden/maintenance-record/fresh.json")
    assert_true(_same_bytes(record_to_pretty(full), full_file), _text_of(record_to_pretty(full)))
    assert_true(_same_bytes(record_to_pretty(fresh), fresh_file), _text_of(record_to_pretty(fresh)))
    assert_true(_read(_text_of(full_file)) == full)
    assert_true(_read(_text_of(fresh_file)) == fresh)


# Proves the one-line text is in serde's order: the required members in field order, `reboot_under_way` after `applied`, and
# `deferred`, `halted` and `put_back` last, each only when set. Catches a member written out of order.
def test_the_one_line_json_is_in_serde_order() raises:
    assert_equal(record_to_json(fresh_record()), _base())
    assert_equal(
        record_to_json(full_record()),
        String(
            '{"schema":1,"run_id":"run-1","order_id":"order-1","order_try":7,'
            '"kinds":[{"kind":"linux","applied":true,"reboot_under_way":"boot-1"},{"kind":"reboot","applied":false}],'
            '"services":["a","b","c"],"drained":["a","b"],"step":"apply","running":true,'
            '"deferred":"d","halted":"h","put_back":"p"}'
        ),
    )


# Proves the value, the one line and the pretty text of the full record each read back to the record. Catches a writer and a
# reader that do not agree.
def test_a_record_reads_back_from_each_form_it_is_written_in() raises:
    var full = full_record()
    assert_true(record_from_value(record_to_value(full)) == full)
    assert_true(_read(record_to_json(full)) == full)
    assert_true(_read(_text_of(record_to_pretty(full))) == full)
    var fresh = fresh_record()
    assert_true(record_from_value(record_to_value(fresh)) == fresh)
    assert_true(_read(_text_of(record_to_pretty(fresh))) == fresh)


# Proves each kind and each step is written as its snake_case word and read from it, that `names` gives the words in order, and
# that `from_name` knows no other. Catches a word renamed, which is a change of the format (B8).
def test_every_kind_and_step_word_both_ways() raises:
    var kinds: List[String] = ["macos", "xcode", "linux", "reboot", "probe", "repair"]
    assert_equal(len(Kind.names()), 6)
    for i in range(len(kinds)):
        var kind = Kind(i)
        assert_equal(kind.name(), kinds[i])
        assert_equal(Kind.names()[i], kinds[i])
        assert_equal(kind_to_value(kind).serialize(), '"' + kinds[i] + '"')
        assert_true(kind_from_value(parse('"' + kinds[i] + '"')) == kind)
        assert_true(Kind.from_name(kinds[i]).value() == kind)
    assert_false(Bool(Kind.from_name("windows")))
    assert_false(Bool(Kind.from_name("Linux")))
    assert_false(Bool(Kind.from_name("")))
    var steps: List[String] = ["stage", "drain", "apply", "check", "put_back", "done"]
    assert_equal(len(RunStep.names()), 6)
    for i in range(len(steps)):
        var step = RunStep(i)
        assert_equal(step.name(), steps[i])
        assert_equal(RunStep.names()[i], steps[i])
        assert_equal(step_to_value(step).serialize(), '"' + steps[i] + '"')
        assert_true(step_from_value(parse('"' + steps[i] + '"')) == step)
        assert_true(RunStep.from_name(steps[i]).value() == step)
    assert_false(Bool(RunStep.from_name("rollback")))
    assert_false(Bool(RunStep.from_name("putback")))


# Proves a kind or a step that is not one is refused as serde refuses an enum variant, naming the words there are, and a value
# that is not a string is `invalid type`. Catches a refusal that does not say which words there are, and a number read as a word.
def test_the_unknown_variant_texts() raises:
    assert_equal(
        _kind_bad('"windows"'),
        "unknown variant `windows`, expected one of `macos`, `xcode`, `linux`, `reboot`, `probe`, `repair`",
    )
    assert_equal(
        _step_bad('"rollback"'),
        "unknown variant `rollback`, expected one of `stage`, `drain`, `apply`, `check`, `put_back`, `done`",
    )
    assert_true(_kind_bad("7").startswith("invalid type: integer `7`, expected"), _kind_bad("7"))
    assert_true(_kind_bad("null").startswith("invalid type: null, expected"), _kind_bad("null"))
    assert_true(_step_bad("true").startswith("invalid type: boolean `true`, expected"), _step_bad("true"))
    assert_true(_step_bad("[]").startswith("invalid type: sequence, expected"), _step_bad("[]"))
    assert_equal(_kind_bad('"linux"'), "")
    assert_equal(_step_bad('"done"'), "")
    assert_true("`rollback`" in _bad(_base().replace('"stage"', '"rollback"')))
    assert_true("`windows`" in _bad(_base().replace('"linux"', '"windows"')))


# Proves a value of the wrong type is refused naming what was found: a record that is no object, `kinds` that is no array, a
# kind entry that is no object, a service that is no string, `running` that is no boolean, a boot id that is no string. Catches a
# value of another type read as a default.
def test_the_wrong_types_of_the_record_are_refused_in_serdes_words() raises:
    assert_true(_bad("[]").startswith("invalid type: sequence, expected"), _bad("[]"))
    assert_true(_bad("7").startswith("invalid type: integer `7`, expected"), _bad("7"))
    assert_true(_bad('"record"').startswith('invalid type: string "record", expected'), _bad('"record"'))
    assert_equal(
        _bad(_base().replace('[{"kind":"linux","applied":false}]', "7")), "invalid type: integer `7`, expected a sequence"
    )
    assert_equal(
        _bad(_base().replace('[{"kind":"linux","applied":false}]', '{"kind":"linux"}')),
        "invalid type: map, expected a sequence",
    )
    assert_true(
        _bad(_base().replace('[{"kind":"linux","applied":false}]', "[7]")).startswith(
            "invalid type: integer `7`, expected struct KindProgress"
        ),
        _bad(_base().replace('[{"kind":"linux","applied":false}]', "[7]")),
    )
    assert_equal(_bad(_base().replace('["a"]', "[7]")), "invalid type: integer `7`, expected a string")
    assert_equal(_bad(_base().replace('["a"]', '"a"')), 'invalid type: string "a", expected a sequence')
    assert_equal(_bad(_base().replace('"running":false', '"running":0')), "invalid type: integer `0`, expected a boolean")
    assert_equal(_bad(_base().replace('"applied":false', '"applied":"no"')), 'invalid type: string "no", expected a boolean')
    assert_equal(_bad(_base().replace('"run_id":"run-1"', '"run_id":7')), "invalid type: integer `7`, expected a string")
    assert_equal(
        _bad(_base().replace('"applied":false}', '"applied":false,"reboot_under_way":7}')),
        "invalid type: integer `7`, expected a string",
    )
    assert_equal(
        _bad(_base().replace('"running":false', '"running":false,"deferred":7')), "invalid type: integer `7`, expected a string"
    )


# Proves a number is held to the type of its member: `order_try` is a u64 (a negative is an invalid value, a fraction and a
# number beyond 64 bits an invalid type) and `schema` a u32 (a number beyond 32 bits is an invalid value); the largest of each
# reads. Catches a count wrapped or truncated.
def test_a_number_is_held_to_its_types_range() raises:
    assert_equal(_bad(_base().replace('"order_try":1', '"order_try":-1')), "invalid value: integer `-1`, expected u64")
    assert_equal(
        _bad(_base().replace('"order_try":1', '"order_try":1.5')), "invalid type: floating point `1.5`, expected u64"
    )
    assert_equal(
        _bad(_base().replace('"order_try":1', '"order_try":18446744073709551616')),
        "invalid type: floating point `18446744073709551616.0`, expected u64",
    )
    assert_equal(_bad(_base().replace('"order_try":1', '"order_try":"1"')), 'invalid type: string "1", expected u64')
    assert_equal(
        _bad(_base().replace('"schema":1', '"schema":4294967296')), "invalid value: integer `4294967296`, expected u32"
    )
    assert_equal(_bad(_base().replace('"schema":1', '"schema":-1')), "invalid value: integer `-1`, expected u32")
    assert_equal(_read(_base().replace('"order_try":1', '"order_try":18446744073709551615')).order_try, ~UInt64(0))
    assert_equal(_read(_base().replace('"schema":1', '"schema":4294967295')).schema, UInt32(4294967295))
    assert_equal(_read(_base().replace('"schema":1', '"schema":0')).schema, UInt32(0))


# Proves a `null` is the same as an absent optional member (`deferred`, `halted`, `put_back`, `reboot_under_way`), and that a
# required member as `null` is refused. Catches `null` read as a text, or a required member defaulted.
def test_a_null_is_an_absent_optional_member() raises:
    var nulls = _base().replace('"running":false', '"running":false,"deferred":null,"halted":null,"put_back":null')
    nulls = nulls.replace('"applied":false}', '"applied":false,"reboot_under_way":null}')
    var rec = _read(nulls)
    assert_false(Bool(rec.deferred))
    assert_false(Bool(rec.halted))
    assert_false(Bool(rec.put_back))
    assert_false(Bool(rec.kinds[0].reboot_under_way))
    assert_true(rec == fresh_record())
    assert_equal(_bad(_base().replace('"running":false', '"running":null')), "invalid type: null, expected a boolean")
    assert_equal(_bad(_base().replace('"run_id":"run-1"', '"run_id":null')), "invalid type: null, expected a string")
    assert_equal(_bad(_base().replace('["a"]', "null")), "invalid type: null, expected a sequence")


# Proves each member the record requires, taken away in turn, is refused with `missing field` and its name. Catches a required
# member defaulted, which would let a damaged record read as a sound one.
def test_each_missing_member_is_named() raises:
    var cuts = List[String]()
    var members = List[String]()
    cuts.append('"schema":1,')
    members.append("schema")
    cuts.append('"run_id":"run-1",')
    members.append("run_id")
    cuts.append('"order_id":"order-1",')
    members.append("order_id")
    cuts.append('"order_try":1,')
    members.append("order_try")
    cuts.append('"kinds":[{"kind":"linux","applied":false}],')
    members.append("kinds")
    cuts.append('"services":["a"],')
    members.append("services")
    cuts.append('"drained":[],')
    members.append("drained")
    cuts.append('"step":"stage",')
    members.append("step")
    cuts.append(',"running":false')
    members.append("running")
    for i in range(len(cuts)):
        assert_true(cuts[i] in _base(), cuts[i])
        assert_equal(_bad(_base().replace(cuts[i], "")), "missing field `" + members[i] + "`")
    assert_equal(_bad(_base().replace('"kind":"linux",', "")), "missing field `kind`")
    assert_equal(_bad(_base().replace(',"applied":false', "")), "missing field `applied`")
    assert_equal(_bad("{}"), "missing field `schema`")


# Proves a key a later release adds is ignored, in the record and in a kind entry. Catches a record of a later release refused
# (B8: formats change additively).
def test_unknown_members_are_ignored_at_every_level() raises:
    var more = _base().replace('"schema":1', '"schema":1,"a_key_of_a_later_release":{"x":[1,2]}')
    more = more.replace('"applied":false}', '"applied":false,"another":null}')
    assert_true(_read(more) == fresh_record())


# Proves a boot id of white space and a service name that breaks the grammar are refused with the error's own text, that a boot
# id is read trimmed, and that a service name with a `/` is refused. Catches a record read with an empty boot id, which
# `Stamp.same_boot` could take for the host's own, and a service name that is a path.
def test_a_boot_id_and_a_service_name_that_are_not_ones_are_refused() raises:
    assert_equal(
        _bad(_base().replace('"applied":false}', '"applied":false,"reboot_under_way":"  "}')),
        "the boot id read from the maintenance record is empty",
    )
    assert_equal(
        _bad(_base().replace('"applied":false}', '"applied":false,"reboot_under_way":""}')),
        "the boot id read from the maintenance record is empty",
    )
    var trimmed = _read(_base().replace('"applied":false}', '"applied":false,"reboot_under_way":" boot-9 "}'))
    assert_equal(trimmed.kinds[0].reboot_under_way.value().as_str(), "boot-9")
    assert_true("-js-agent" in _bad(_base().replace('["a"]', '["-js-agent"]')))
    assert_true("a/b" in _bad(_base().replace('["a"]', '["a/b"]')))
    assert_true("is not a service name" in _bad(_base().replace('["a"]', '[""]')))
    assert_true("-x" in _bad(_base().replace('"drained":[]', '"drained":["-x"]')))


# Proves the reader does not check the rules of a record: an empty run id, no kind, a service twice and a drained service that is
# not planned each read (the store runs `check` and calls a failure corrupt). Catches the reader and the store each judging.
def test_the_reader_does_not_check_the_rules_of_a_record() raises:
    assert_equal(_read(_base().replace('"run-1"', '""')).run_id, "")
    assert_equal(len(_read(_base().replace('[{"kind":"linux","applied":false}]', "[]")).kinds), 0)
    assert_equal(len(_read(_base().replace('["a"]', '["a","a"]')).services), 2)
    assert_equal(len(_read(_base().replace('"drained":[]', '"drained":["z"]')).drained), 1)


# Proves `maintenance_newer_schema` gives the schema of an object whose `schema` is a whole number above this one (up to 64
# bits) and none for this one, an older one, a negative, a fraction, an exponent, a string, `null`, a number beyond 64 bits, a
# missing one and a value that is no object. Catches a newer record taken for this one, or a damaged one taken for a newer one.
def test_the_newer_schema_is_read_only_where_it_is_a_whole_number_above_this_one() raises:
    assert_equal(maintenance_newer_schema(parse('{"schema":2}')).value(), UInt64(2))
    assert_equal(maintenance_newer_schema(parse('{"schema":99,"run_id":7}')).value(), UInt64(99))
    assert_equal(maintenance_newer_schema(parse('{"schema":4294967296}')).value(), UInt64(4294967296))
    assert_equal(maintenance_newer_schema(parse('{"schema":18446744073709551615}')).value(), ~UInt64(0))
    assert_false(Bool(maintenance_newer_schema(parse('{"schema":1}'))))
    assert_false(Bool(maintenance_newer_schema(parse('{"schema":0}'))))
    assert_false(Bool(maintenance_newer_schema(parse('{"schema":-1}'))))
    assert_false(Bool(maintenance_newer_schema(parse('{"schema":-2}'))))
    assert_false(Bool(maintenance_newer_schema(parse('{"schema":1.5}'))))
    assert_false(Bool(maintenance_newer_schema(parse('{"schema":2.5}'))))
    assert_false(Bool(maintenance_newer_schema(parse('{"schema":1e3}'))))
    assert_false(Bool(maintenance_newer_schema(parse('{"schema":"x"}'))))
    assert_false(Bool(maintenance_newer_schema(parse('{"schema":"7"}'))))
    assert_false(Bool(maintenance_newer_schema(parse('{"schema":null}'))))
    assert_false(Bool(maintenance_newer_schema(parse('{"schema":18446744073709551616}'))))
    assert_false(Bool(maintenance_newer_schema(parse('{"run_id":"x"}'))))
    assert_false(Bool(maintenance_newer_schema(parse("[]"))))
    assert_false(Bool(maintenance_newer_schema(parse("7"))))
    assert_false(Bool(maintenance_newer_schema(parse("null"))))


# Proves `documented.json` is the text `documented_json()` gives and reads to the record it holds (required members only, a key
# of a later release ignored). Catches a fixture and the rig's copy of it drifting apart.
def test_the_documented_fixture_reads_and_is_the_text_of_the_rig() raises:
    var text = read_text("golden/maintenance-record/documented.json")
    assert_equal(text, documented_json())
    var rec = _read(text)
    assert_equal(rec.schema, UInt32(1))
    assert_equal(rec.run_id, "run-7")
    assert_equal(rec.order_id, "order-12")
    assert_equal(rec.order_try, UInt64(2))
    assert_equal(len(rec.kinds), 2)
    assert_true(rec.kinds[0].kind == Kind.linux())
    assert_true(rec.kinds[0].applied)
    assert_true(rec.kinds[1].kind == Kind.reboot())
    assert_false(rec.kinds[1].applied)
    assert_false(Bool(rec.kinds[1].reboot_under_way))
    assert_equal(len(rec.services), 2)
    assert_equal(len(rec.drained), 1)
    assert_true(rec.step == RunStep.check())
    assert_false(rec.running)
    assert_false(Bool(rec.deferred))
    assert_false(Bool(rec.halted))
    assert_false(Bool(rec.put_back))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
