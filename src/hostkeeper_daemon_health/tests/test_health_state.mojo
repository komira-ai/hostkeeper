# =============================================================================
# test_health_state.mojo -- the state file health-state.json: the bytes both builds of the daemon read and write.
# =============================================================================
#
# Not a port of a Rust test file by name: the Rust holds the file's reading and writing in the tests of tests/host_health.rs
# (ported in test_host_health_file.mojo). These tests hold the format itself (docs/design/mojo-hostkeeper.md section 5.1): the
# shared fixture `crates/hostkeeper-daemon/tests/fixtures/shared/health-state.json` (a state with every field set, written by the
# Rust writer's own code and held by a Rust test of its own) reads to the values it was made from and is what this writer renders
# for them, byte for byte; a file a Mac's Rust daemon wrote, its `runs` ring included, survives a Mojo read and write unchanged;
# the escapes of serde_json; the files a reader refuses; the maps in the order of their keys.
#
# Tests: the_shared_state_file_reads_to_the_values_it_was_made_from, the_shared_state_file_is_what_this_writer_renders,
# a_file_with_the_runs_ring_survives_a_read_and_a_write, strings_are_escaped_as_serde_json_escapes_them,
# a_file_that_holds_nothing_reads_as_the_defaults, a_file_that_is_not_the_shape_of_the_state_is_moved_aside,
# a_file_that_is_not_utf_8_is_moved_aside, the_maps_are_read_in_the_order_of_their_keys_the_last_of_a_key_winning and
# a_missing_file_is_absent.
#
# Files read, staged by the BUCK `test_data` of this file: `fixtures/shared/health-state.json` from
# //crates/hostkeeper-daemon:tests/fixtures/shared (the same entry as the daemon's test_facts_file.mojo).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import read_file, read_text

from hostkeeper_daemon_health.health_state import HEALTH_FILE, HEALTH_FILE_ASIDE, HealthFile, Marker
from hostkeeper_daemon_health.health_state_io import Read, WriteGate, parse_health, read, render, write
from hostkeeper_daemon_health.testing_core import put_bytes, put_text
from hostkeeper_daemon_health.testing_core_state import SHARED_STATE, sample_file
from hostkeeper_daemon_health.testing_scratch import Scratch


def _text(bytes: List[UInt8]) -> String:
    return String(unsafe_from_utf8=Span(bytes))


# Proves the shared fixture reads to the values it was made from: every field of the file, the three records with their escapes
# decoded, the two source marks, the runs ring of two services. Catches a field read from the wrong key, or an escape left in a text.
def test_the_shared_state_file_reads_to_the_values_it_was_made_from() raises:
    var file = parse_health(read_text(SHARED_STATE))
    assert_equal(file.machine_id, "m-1")
    assert_equal(file.boot_id, "boot-2")
    assert_equal(file.boot_unix, UInt64(1795000000))
    assert_true(file.marker == Marker.CLEAN)
    assert_true(file.previous_clean)
    assert_equal(file.previous_boot_id, "boot-1")
    assert_equal(file.previous_boot_unix, UInt64(1794000000))
    assert_equal(len(file.held.records), 3)
    assert_equal(file.held.next_seq, UInt64(6))
    ref first = file.held.records[0]
    assert_equal(first.event_id, "sel:7")
    assert_equal(first.time_unix, UInt64(1794999000))
    assert_true(first.of_previous_boot)
    assert_equal(first.component, 1)
    assert_equal(first.subject, "DIMM A1")
    assert_equal(first.severity, 3)
    assert_equal(first.state, 1)
    assert_equal(first.source, "sel")
    assert_equal(first.code, "memory_uncorrectable")
    assert_equal(first.message, 'Uncorrectable ECC at "DIMM A1" é')
    assert_equal(first.raw, "0700\n\t" + chr(1))
    assert_equal(first.about, "")
    assert_equal(first.count, UInt64(1))
    assert_equal(first.seq, UInt64(0))
    assert_equal(file.held.records[1].about, "sel:7")
    assert_false(file.held.records[1].of_previous_boot)
    assert_equal(file.held.records[2].count, UInt64(4))
    assert_equal(file.held.records[2].code, "folded")
    assert_equal(len(file.sources.names), 2)
    assert_equal(file.sources.names[0], "rasdaemon")
    assert_equal(file.sources.marks[0].first_read_unix, UInt64(1794000500))
    assert_equal(file.sources.marks[0].mark, "12")
    assert_equal(file.sources.names[1], "sel")
    assert_equal(file.sources.marks[1].mark, "7@1794999000")
    assert_equal(len(file.runs.services), 2)
    assert_equal(file.runs.services[0].name, "db")
    assert_equal(file.runs.services[1].name, "web")
    assert_equal(len(file.runs.services[1].jobs), 2)
    assert_equal(file.runs.services[1].jobs[0].name, "com.example.web")
    assert_equal(len(file.runs.services[1].jobs[0].samples), 2)
    assert_equal(file.runs.services[1].jobs[0].samples[1].at, UInt64(1795000300))
    assert_equal(file.runs.services[1].jobs[0].samples[1].count, UInt32(4))
    assert_equal(file.runs.services[1].jobs[1].name, "com.example.web-helper")
    assert_equal(file.runs.services[1].jobs[1].samples[0].count, UInt32(0))


# Proves this writer renders the values of the fixture to exactly its bytes, which the Rust writer renders them to (the Rust test of
# the same file holds `serde_json::to_vec`): the fields in the order of the structs, no white space, the escapes of serde_json, the
# maps by key. Catches a field out of its place, a space, or an escape the other build does not write.
def test_the_shared_state_file_is_what_this_writer_renders() raises:
    assert_equal(_text(render(sample_file())), read_text(SHARED_STATE))


# Proves a state a Mac's Rust daemon wrote, its `runs` ring included, survives a Mojo read and write unchanged: read from the
# fixture, written to a state directory and read back as bytes. Catches a ring lost or reordered by the other build's daemon.
def test_a_file_with_the_runs_ring_survives_a_read_and_a_write() raises:
    var dir = Scratch.new("state-runs")
    var kept = parse_health(read_text(SHARED_STATE))
    write(dir.path, kept, WriteGate.never())
    assert_true(read_file(dir.join(HEALTH_FILE)) == read_file(SHARED_STATE))
    var again = read(dir.path, "m-1")
    assert_equal(again.kind, Read.READ)
    assert_true(render(again.file) == read_file(SHARED_STATE))
    _ = dir^


# Proves a string is written as serde_json writes it: a quote and a backslash escaped, the controls as `\b`, `\f`, `\n`, `\r`, `\t`
# or `\u00xx` in lower-case hex, and the slash, DEL and a multi-byte character as they are; and the bytes read back to the same text.
# Catches an escape written in upper case, a slash escaped, or a control character written raw.
def test_strings_are_escaped_as_serde_json_escapes_them() raises:
    var file = HealthFile()
    var odd = String('q"b\\s/') + chr(8) + chr(12) + chr(10) + chr(13) + chr(9) + chr(1) + chr(31) + chr(127) + "é"
    file.boot_id = odd.copy()
    var bytes = _text(render(file))
    var escaped = 'q\\"b\\\\s/\\b\\f\\n\\r\\t\\u0001\\u001f' + chr(127) + "é"
    assert_true('"boot_id":"' + escaped + '","boot_unix"' in bytes)
    var back = parse_health(bytes)
    assert_equal(back.boot_id, odd)


# Proves a file that holds nothing, or only `{}`, reads as the defaults: no machine, no boot, the marker `running`, nothing held, no
# source, no runs; a `null` member reads as its default; and the empty file renders to the one line the Rust writes for it. Catches a
# default read as another value.
def test_a_file_that_holds_nothing_reads_as_the_defaults() raises:
    var file = parse_health("{}")
    assert_equal(file.machine_id, "")
    assert_equal(file.boot_unix, UInt64(0))
    assert_true(file.marker == Marker.RUNNING)
    assert_false(file.previous_clean)
    assert_equal(len(file.held.records), 0)
    assert_equal(file.held.next_seq, UInt64(0))
    assert_equal(len(file.sources.names), 0)
    assert_equal(len(file.runs.services), 0)
    var nulls = parse_health('{"machine_id":null,"held":null,"sources":null,"runs":{"services":null},"marker":null}')
    assert_true(nulls.marker == Marker.RUNNING)
    assert_equal(len(nulls.runs.services), 0)
    var bare = parse_health('{"held":{},"runs":{},"sources":{"x":{}},"marker":"unknown"}')
    assert_equal(bare.sources.names[0], "x")
    assert_equal(bare.sources.marks[0].mark, "")
    assert_true(bare.marker == Marker.UNKNOWN)
    assert_equal(bare.marker.text(), "unknown")
    assert_equal(String(bare.marker), "Unknown")
    assert_equal(String(Marker.RUNNING), "Running")
    assert_equal(String(Marker.CLEAN), "Clean")
    var item = parse_health('{"held":{"records":[{}]},"runs":{"services":{"a":{"b":[{}]}}}}')
    assert_equal(item.held.records[0].count, UInt64(0))
    assert_equal(item.runs.services[0].jobs[0].samples[0].count, UInt32(0))
    assert_equal(
        _text(render(HealthFile())),
        '{"machine_id":"","boot_id":"","boot_unix":0,"marker":"running","previous_clean":false,"previous_boot_id":"",'
        + '"previous_boot_unix":0,"held":{"records":[],"next_seq":0},"sources":{},"runs":{"services":{}}}',
    )


def _moved_aside(dir: String, text: String) raises:
    """The state file `text` does not read: it is moved aside and says it does not parse."""
    put_text(dir + "/" + String(HEALTH_FILE), text)
    var state = read(dir, "")
    assert_equal(state.kind, Read.ASIDE, text)
    assert_true(state.why.startswith("it does not parse: "), state.why)
    assert_false(Bool(state.move_error))
    assert_equal(read_text(dir + "/" + String(HEALTH_FILE_ASIDE)), text)


# Proves a file that is not the shape of the state is refused whole, moved aside with the reason: not an object, a number of the wrong
# kind or out of range, a text, a flag, a list or a map of the wrong type, at every depth. Catches a file read as another shape, or a
# number out of range kept.
def test_a_file_that_is_not_the_shape_of_the_state_is_moved_aside() raises:
    var dir = Scratch.new("state-shapes")
    var texts = List[String]()
    texts.append("")
    texts.append("[1]")
    texts.append('{"boot_unix":-1}')
    texts.append('{"boot_unix":1.5}')
    texts.append('{"boot_unix":"1"}')
    texts.append('{"machine_id":5}')
    texts.append('{"previous_clean":"yes"}')
    texts.append('{"marker":3}')
    texts.append('{"held":[]}')
    texts.append('{"held":{"records":3}}')
    texts.append('{"held":{"records":[3]}}')
    texts.append('{"held":{"records":[{"component":99999999999}]}}')
    texts.append('{"held":{"next_seq":-3}}')
    texts.append('{"sources":[]}')
    texts.append('{"sources":{"x":3}}')
    texts.append('{"runs":3}')
    texts.append('{"runs":{"services":3}}')
    texts.append('{"runs":{"services":{"s":3}}}')
    texts.append('{"runs":{"services":{"s":{"j":3}}}}')
    texts.append('{"runs":{"services":{"s":{"j":[3]}}}}')
    texts.append('{"runs":{"services":{"s":{"j":[{"count":99999999999}]}}}}')
    for i in range(len(texts)):
        _moved_aside(dir.path, texts[i])
    _ = dir^


# Proves a file that is not UTF-8 is moved aside as one that does not parse, as serde_json refuses it.
def test_a_file_that_is_not_utf_8_is_moved_aside() raises:
    var dir = Scratch.new("state-utf8")
    var bytes = List[UInt8]()
    bytes.append(UInt8(ord("{")))
    bytes.append(0xFF)
    bytes.append(UInt8(ord("}")))
    put_bytes(dir.join(HEALTH_FILE), bytes)
    var state = read(dir.path, "")
    assert_equal(state.kind, Read.ASIDE)
    assert_equal(state.why, "it does not parse: stream did not contain valid UTF-8")
    _ = dir^


# Proves the maps of the file are read in the order of their keys whatever the order of the file, the last of a key written twice
# winning, as a `BTreeMap` reads them. Catches a map kept in the file's order, so that the next write differs byte for byte.
def test_the_maps_are_read_in_the_order_of_their_keys_the_last_of_a_key_winning() raises:
    var file = parse_health(
        '{"sources":{"b":{"mark":"1"},"a":{"mark":"2"},"b":{"mark":"3"},"B":{"mark":"4"}},'
        + '"runs":{"services":{"z":{"j":[]},"a":{"k":[],"j":[{"at":9,"count":9}],"j":[{"at":1,"count":2}]},"z":{"y":[]}}}}'
    )
    assert_equal(len(file.sources.names), 3)
    assert_equal(file.sources.names[0], "B")
    assert_equal(file.sources.names[1], "a")
    assert_equal(file.sources.names[2], "b")
    assert_equal(file.sources.marks[2].mark, "3")
    assert_equal(len(file.runs.services), 2)
    assert_equal(file.runs.services[0].name, "a")
    assert_equal(file.runs.services[0].jobs[0].name, "j")
    assert_equal(file.runs.services[0].jobs[1].name, "k")
    assert_equal(file.runs.services[0].jobs[0].samples[0].at, UInt64(1))
    assert_equal(file.runs.services[1].name, "z")
    assert_equal(len(file.runs.services[1].jobs), 1)
    assert_equal(file.runs.services[1].jobs[0].name, "y")


# Proves a state directory with no file reads as absent, and one that has it reads it, whatever machine asks when the file names none.
def test_a_missing_file_is_absent() raises:
    var dir = Scratch.new("state-absent")
    assert_equal(read(dir.path, "m-1").kind, Read.ABSENT)
    put_text(dir.join(HEALTH_FILE), '{"machine_id":"m-1"}')
    assert_equal(read(dir.path, "m-1").kind, Read.READ)
    assert_equal(read(dir.path, "").kind, Read.READ)
    _ = dir^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
