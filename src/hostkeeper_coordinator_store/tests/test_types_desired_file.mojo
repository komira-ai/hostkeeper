# =============================================================================
# test_types_desired_file.mojo -- the desired-state file's text: parse_file, parse_entry, encode and the pretty writer.
# =============================================================================
#
# Ports the tests of crates/hostkeeper-coordinator/src/desired_tests.rs that exercise the file's text (the stores that
# write and read the file are not ported, so each test reads and writes the text itself):
# while_kbf_is_the_only_service_the_file_is_the_old_format and a_kbf_only_write_is_byte_identical_and_read_by_the_frozen_reader
# (the text of the old structs' `to_string_pretty` is written out in full), a_lone_service_other_than_kbf_is_written_in_the_map_form,
# the_map_form_keeps_each_service_apart_across_a_restart, a_map_file_that_is_not_a_map_of_states_refuses_to_start,
# a_state_file_that_cannot_be_read_back_refuses_to_start (its refusal), a_state_file_of_an_earlier_build_is_kbfs_state,
# a_single_state_file_needs_a_legacy_service_and_a_map_file_does_not and the_single_form_is_the_legacy_services_alone.
# Not ported: every test of `DesiredStore` and the files backend, and of the request.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.desired import Desired, Held
from hostkeeper_coordinator_store.desired_file import encode, parse_entry, parse_file, write_pretty
from hostkeeper_coordinator_store.errors import MAX_COUNT
from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_coordinator_store.registry import Registry

comptime FULL = '{"version":"0.1.9+gabcdefabcdef-2",' '"max_updating":{"frontend":1,"storage":2,"daemon":3,"mac-daemon":4},' '"min_up":{"storage":3,"frontend":2}}'
comptime SMALL = '{"version":"1.0","min_up":{"storage":1,"frontend":1}}'
comptime PARTIAL = '{"version":"1.0","max_updating":{"daemon":7},"min_up":{"storage":1,"frontend":1}}'

comptime HEAD = "the desired state is malformed: "

comptime FULL_PRETTY = """{
  "version": "0.1.9+gabcdefabcdef-2",
  "max_updating": {
    "frontend": 1,
    "storage": 2,
    "daemon": 3,
    "mac-daemon": 4
  },
  "min_up": {
    "storage": 3,
    "frontend": 2
  }
}
"""

comptime PARTIAL_PRETTY = """{
  "version": "1.0",
  "max_updating": {
    "frontend": 1,
    "storage": 1,
    "daemon": 7,
    "mac-daemon": 2
  },
  "min_up": {
    "storage": 1,
    "frontend": 1
  }
}
"""

comptime GROUP = '{"web":{"packages":["tierstore","hostkeeper"],"generation":3,"by":"alice","at_unix":1800000000}}'


def _rep(text: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += text
    return out^


def _hex() -> String:
    return _rep("a", 64)


def _d(text: String) raises -> Desired:
    return Desired.parse(text)


def _kbf() -> Optional[String]:
    return Optional[String]("kbf")


def _none() -> Optional[String]:
    return Optional[String]()


def _error(text: String, legacy: Optional[String]) -> String:
    """The refusal of `parse_file(text, legacy)`, or `accepted`."""
    try:
        _ = parse_file(text, legacy)
        return String("accepted")
    except e:
        return String(e)


def _held(*pairs: String) raises -> Held:
    """A hold of the states named: each pair is a service name then the text of its state."""
    var held = Held()
    var i = 0
    while i < len(pairs):
        held.insert(pairs[i], _d(pairs[i + 1]), Registry())
        i += 2
    return held^


# Proves that while the legacy service is the only one and no group is held the file is the single state of earlier
# builds: the state pretty-printed, the format's role order, one newline at the end, no `services` key, and that text
# reads back as the state alone and as the legacy service's hold. Catches a downgrade refusing to start, and a text
# that is not byte for byte what the old writer produced.
def test_while_the_legacy_service_is_the_only_one_the_file_is_the_old_format() raises:
    assert_equal(encode(_held("kbf", FULL), _kbf()), FULL_PRETTY)
    assert_equal(encode(_held("kbf", PARTIAL), _kbf()), PARTIAL_PRETTY)
    var text = encode(_held("kbf", FULL), _kbf())
    assert_false("services" in text)
    assert_true(_d(text) == _d(FULL))
    var back = parse_file(text, _kbf())
    assert_true(back == _held("kbf", FULL))


# Proves the file of a lone service that is not the legacy one is the map form, written as serde pretty-prints a map, and
# that it reads back under its own name and not under the legacy one's. Catches the old single format written for a
# service an earlier build would read as the legacy service's state.
def test_a_lone_service_other_than_the_legacy_one_is_written_in_the_map_form() raises:
    var text = encode(_held("other", SMALL), _kbf())
    assert_equal(
        text,
        """{
  "services": {
    "other": {
      "version": "1.0",
      "max_updating": {
        "frontend": 1,
        "storage": 1,
        "daemon": 2,
        "mac-daemon": 2
      },
      "min_up": {
        "storage": 1,
        "frontend": 1
      }
    }
  }
}
""",
    )
    var back = parse_file(text, _kbf())
    assert_true(back.desired.contains("other"))
    assert_false(back.desired.contains("kbf"))
    assert_true(back == _held("other", SMALL))


# Proves the map form keeps each service apart: two services written in the order of their names read back equal, an
# earlier build's reader (the single state) refuses it, and a set of one leaves the other as it was. Catches a service
# lost when another is written.
def test_the_map_form_keeps_each_service_apart() raises:
    var held = _held("other", SMALL, "kbf", FULL)
    var text = encode(held, _kbf())
    assert_true(text.startswith('{\n  "services": {\n    "kbf": {'))
    assert_true('\n    "other": {' in text)
    assert_equal(String(_single_error(text)), HEAD + "unknown field `services`, expected one of `version`, `max_updating`, `min_up`, `release_digest`, `release_index`")
    var back = parse_file(text, _kbf())
    assert_true(back == held)
    _ = back.desired.insert("kbf", _d('{"version":"3.0","min_up":{"storage":1,"frontend":1}}'))
    assert_equal(len(back.desired), 2)
    assert_true(back.desired.get("other").value() == _d(SMALL))
    assert_equal(back.desired.get("kbf").value().version.as_str(), "3.0")


def _single_error(text: String) -> String:
    try:
        _ = Desired.parse(text)
        return String("accepted")
    except e:
        return String(e)


# Proves a map file read more loosely than the single state is refused: an entry over the count cap, an unknown key
# beside `services` (the first in key order is named), an entry that is no state, an entry that is no object, a
# `services` that is no map, and text that is no JSON. Catches a file accepted that the reader of an earlier build would
# not have taken.
def test_a_map_file_that_is_not_a_map_of_states_is_refused() raises:
    var over = '{"services":{"kbf":{"version":"1.0","min_up":{"storage":' + String(MAX_COUNT + 1) + ',"frontend":1}}}}'
    assert_equal(_error(over, _kbf()), "a count is over 10000")
    assert_equal(_error('{"services":{"kbf":' + SMALL + '},"extra":1}', _kbf()), HEAD + "unknown field `extra`")
    assert_equal(_error('{"services":{},"b":1,"a":2}', _kbf()), HEAD + "unknown field `a`")
    assert_equal(_error('{"services":{"kbf":{}}}', _kbf()), HEAD + "missing field `version`")
    assert_equal(_error('{"services":{"kbf":[]}}', _kbf()), HEAD + "invalid type: sequence, expected a map")
    assert_equal(_error('{"services":[]}', _kbf()), HEAD + "invalid type: sequence, expected a map")
    assert_equal(_error('{"services":null}', _kbf()), HEAD + "invalid type: null, expected a map")
    assert_equal(
        _error('{"services":{"kbf":{"version":"1.0","min_up":{},"url":"x"}}}', _kbf()),
        HEAD + "unknown field `url`, expected one of `version`, `max_updating`, `min_up`, `release_digest`, `release_index`",
    )
    assert_true(_error("not json", _kbf()).startswith(HEAD))
    assert_true(_error("", _kbf()).startswith(HEAD))
    assert_equal(_error("{}", _kbf()), HEAD + "missing field `version`")
    assert_equal(_error("[]", _kbf()), HEAD + "invalid type: sequence, expected a map")
    assert_equal(_error("5", _kbf()), HEAD + "invalid type: integer `5`, expected a map")
    assert_equal(_error('{"services":{}}', _kbf()), "accepted")


# Proves a file of an earlier build, the single state with no map, is the state of the legacy service, read as it was
# written, and of no other. Catches the state read as some other service's or its limits changed.
def test_a_state_file_of_an_earlier_build_is_the_legacy_services_state() raises:
    var held = parse_file(FULL, _kbf())
    assert_equal(len(held.desired), 1)
    assert_true(held.desired.get("kbf").value() == _d(FULL))
    assert_false(held.desired.contains("other"))
    assert_true(held.digests.is_empty())


# Proves a single state file needs a legacy service (`NoLegacyService`, with its text), and a map file does not. Catches
# a state taken for a service that does not exist, and a map refused for the lack of a legacy service.
def test_a_single_state_file_needs_a_legacy_service_and_a_map_file_does_not() raises:
    assert_equal(_error(FULL, _none()), "the file holds one desired state and no legacy service is set")
    var held = parse_file('{"services":{"other":' + SMALL + "}}", _none())
    assert_true(held.desired.contains("other"))


# Proves the single form is the legacy service's alone: with the legacy service `other` its lone state is the single
# form and a lone `kbf` state is the map; with no legacy service every file is the map. Catches the single form written
# for a service the last build would read as the legacy one's.
def test_the_single_form_is_the_legacy_services_alone() raises:
    assert_false('"services"' in encode(_held("other", SMALL), Optional[String]("other")))
    assert_true('"services"' in encode(_held("kbf", SMALL), Optional[String]("other")))
    assert_true('"services"' in encode(_held("kbf", SMALL), _none()))
    assert_equal(encode(Held(), _kbf()), '{\n  "services": {}\n}\n')


# Proves the registry of digests of a service is written after its state, only when it holds a version, and read back
# with the state; an empty `digests` is no registry; a registry that is refused is refused with its own words (before
# the state is read); the single form carries it too. Catches a registry lost by a restart or written empty (an earlier
# build refuses the key).
def test_the_registry_of_digests_is_written_beside_the_state_and_read_back() raises:
    var held = Held()
    held.insert("kbf", _d(SMALL), Registry.read(parse_document('{"1.0":"' + _hex() + '","2.0":{"digest":"' + _hex() + '","packages":{}}}')))
    var text = encode(held, _kbf())
    assert_true(
        text.endswith(
            '  },\n  "digests": {\n    "1.0": "' + _hex() + '",\n    "2.0": {\n      "digest": "' + _hex() + '",\n      "packages": {}\n    }\n  }\n}\n'
        )
    )
    assert_true(parse_file(text, _kbf()) == held)
    var other = encode(held, _none())
    assert_true(other.startswith('{\n  "services": {\n    "kbf": {'))
    assert_true(parse_file(other, _none()) == held)
    var empty = parse_file('{"version":"1.0","min_up":{},"digests":{}}', _kbf())
    assert_true(empty.digests.is_empty())
    assert_equal(
        _error('{"version":"1.0","min_up":{},"digests":5}', _kbf()),
        "digests: invalid type: integer `5`, expected a map",
    )
    assert_equal(_error('{"version":"1.0","min_up":{},"digests":{"x":"AB"}}', _kbf()).startswith("digests: "), True)
    assert_equal(
        _error('{"version":"1.0","digests":5}', _kbf()),
        "digests: invalid type: integer `5`, expected a map",
    )
    assert_equal(_error('{"version":"1.0","min_up":{},"digests":{"x":"' + _hex() + '"}}', _kbf()), 'digests: "x" is not a version')


# Proves the host groups are the map form's top-level key, written after `services` only while a group is held (so a
# lone legacy service is written as the map then), read checked, and refused with their words. Catches a group lost in
# a restart, written empty, or accepted unchecked.
def test_the_host_groups_are_written_only_while_one_is_held() raises:
    var held = _held("kbf", SMALL)
    var plain = encode(held, _kbf())
    assert_false("host_groups" in plain)
    held.host_groups = _groups()
    var text = encode(held, _kbf())
    assert_true(text.startswith('{\n  "services": {\n    "kbf": {'))
    assert_true(
        text.endswith(
            '  "host_groups": {\n    "web": {\n      "packages": [\n        "tierstore",\n        "hostkeeper"\n      ],\n'
            '      "generation": 3,\n      "by": "alice",\n      "at_unix": 1800000000\n    }\n  }\n}\n'
        )
    )
    assert_true(parse_file(text, _kbf()) == held)
    assert_true(parse_file('{"services":{},"host_groups":' + GROUP + "}", _none()).host_groups == _groups())
    assert_equal(
        _error('{"services":{},"host_groups":{"web":{"packages":["tierstore"],"generation":3,"by":"alice","at_unix":0}}}', _kbf()),
        HEAD + "host group web: does not list hostkeeper",
    )
    assert_equal(_error('{"services":{},"host_groups":[]}', _kbf()), HEAD + "host_groups: invalid type: sequence, expected a map")
    assert_equal(_error('{"services":{},"host_groups":null}', _kbf()), HEAD + "host_groups: invalid type: null, expected a map")
    # With no `services` the file is the single state, which has no such key.
    assert_equal(
        _error('{"host_groups":' + GROUP + "}", _kbf()),
        HEAD + "unknown field `host_groups`, expected one of `version`, `max_updating`, `min_up`, `release_digest`, `release_index`",
    )


def _groups() raises -> HostGroups:
    return HostGroups.read(parse_document(GROUP))


# Proves a key written twice is its last value, as the file is read as a `serde_json::Value` first: the last `services`,
# the last entry of a service, the last `digests`. Catches a first-wins read of a file edited by hand.
def test_a_key_written_twice_is_its_last_value() raises:
    var text = '{"services":{"kbf":' + FULL + ',"kbf":' + SMALL + '},"services":{"kbf":' + PARTIAL + "}}"
    var held = parse_file(text, _kbf())
    assert_true(held.desired.get("kbf").value() == _d(PARTIAL))
    var entry = parse_entry(parse_document('{"version":"1.0","version":"2.0","min_up":{}}'))
    assert_equal(entry.desired.version.as_str(), "2.0")
    assert_true(entry.digests.is_empty())


# Proves the pretty writer is serde_json's: two spaces a level, `"key": value`, nested arrays and maps, an empty array
# and an empty map as `[]` and `{}`, strings escaped and numbers as written. Catches the text of the file differing from
# what an earlier build wrote (a downgrade reads it, and the rows are cut from it).
def test_the_pretty_text_is_serde_jsons() raises:
    assert_equal(write_pretty(parse_document('{"a":[],"b":{},"c":[1,[2,{"d":null}],"x\\n\\"y"],"e":true}')),
        '{\n  "a": [],\n  "b": {},\n  "c": [\n    1,\n    [\n      2,\n      {\n        "d": null\n      }\n    ],\n    "x\\n\\"y"\n  ],\n  "e": true\n}',
    )
    assert_equal(write_pretty(parse_document("[]")), "[]")
    assert_equal(write_pretty(parse_document("5")), "5")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
