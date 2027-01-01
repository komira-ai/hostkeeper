# =============================================================================
# test_hardware_records.mojo -- a record of the hardware event log, its tokens, its JSON line, its place in the log's order and the query
# a request makes (hardware_record.mojo, hardware_log.mojo's `query_of`).
# =============================================================================
#
# Ports four tests of crates/hostkeeper-coordinator/src/hardware_log_tests.rs: `the_limit_is_capped_and_zero_is_the_cap`,
# `a_page_token_reads_back_and_a_malformed_one_is_none`, `a_request_becomes_its_query` and
# `every_value_is_kept_as_its_token_and_an_unknown_one_reads_unspecified`. The other tests of that file are in test_hardware_log.mojo
# and test_hardware_calls.mojo.
#
# New (no Rust counterpart):
# - `the_tables_of_tokens_follow_the_numbers_of_the_enums` (the tokens are read from tables where the Rust reads prost's names of the
#   values: the tables are held to the generated enums' numbers);
# - `a_record_is_one_json_line_in_the_order_of_the_struct`, `a_line_of_an_earlier_release_reads_with_defaults_and_a_later_one_with_its_extras_ignored`
#   and `a_line_that_is_not_a_record_is_refused` (the line form of hardware_files.rs, whose own tests are not ported: Decision D5);
# - `places_order_by_time_then_by_the_bytes_of_host_and_event` (the order the database's `COLLATE "C"` keeps).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.hardware import HardwareLogRequest
from hostkeeper_proto.host_health import (
    HardwareComponent,
    HardwareEvent,
    HardwareEventState,
    HardwareSeverity,
)

from hostkeeper_coordinator_alerts.hardware_log import MAX_LOG_PAGE, query_of
from hostkeeper_coordinator_alerts.hardware_record import (
    Place,
    Query,
    Record,
    component_token,
    component_tokens,
    severity_token,
    severity_tokens,
    state_token,
    state_tokens,
)
from hostkeeper_coordinator_alerts.testing_hardware import event, host, record, request
from hostkeeper_coordinator_alerts.testing_health import repeat


def _place(time_unix: UInt64, host: String, event_id: String) -> Place:
    return Place(time_unix, host, event_id)


# Proves: a page asks for at most `MAX_LOG_PAGE` records, for a limit of 0 or above it, and a limit below it is kept; the token of a page
# is the place of its last record.
# Catches: an unbounded page, and a limit of 0 read as none.
def test_the_limit_is_capped_and_zero_is_the_cap() raises:
    var limits: List[UInt32] = [0, 7, 256, 4294967295]
    var asked = [MAX_LOG_PAGE, 7, 256, MAX_LOG_PAGE]
    for i in range(len(limits)):
        var taken = request()
        taken.limit = limits[i]
        assert_equal(query_of(taken).value().limit, asked[i])
    assert_equal(record("host-a", "sel:01@17", 100, "memory", "info").place().token(), "100.host-a.sel:01@17")


# Proves: a page token is read back as the place it names, an `event_id` holding dots and colons included, and every text that is not one
# this coordinator gives is none: no dots, a time that is not decimal digits (empty, signed, past `u64`), a host id that is no node id,
# an empty `event_id` and one over 64 bytes.
# Catches: a token split at the wrong dot, and a malformed token read as the first page.
def test_a_page_token_reads_back_and_a_malformed_one_is_none() raises:
    var place = _place(1_795_662_012, "host-a", "sel:01a4@1790000000.x")
    var read = Place.parse(place.token())
    assert_true(Bool(read))
    assert_equal(read.value(), place)
    assert_true(Bool(Place.parse("1.host-a." + repeat("e", 64))))
    var bad: List[String] = [
        "",
        "100",
        "100.host-a",
        ".host-a.e",
        "+1.host-a.e",
        "18446744073709551616.host-a.e",
        "1.Host_A.e",
        "1..e",
        "1.host-a.",
        "1.host-a." + repeat("e", 65),
    ]
    for i in range(len(bad)):
        assert_false(Bool(Place.parse(bad[i])), bad[i])
    assert_equal(Place.parse("18446744073709551615.host-a.e").value().time_unix, UInt64(18446744073709551615))


def _filled(severity: Int) -> HardwareLogRequest:
    """A request that sets every filter, at the severity `severity`."""
    var out = request()
    out.host_id = Optional[String]("host-a")
    out.serial = Optional[String]("SN-1")
    out.since_unix = 5
    out.component = HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_PCIE)
    out.severity = HardwareSeverity(severity)
    out.limit = 3
    out.page_token = "9.host-b.e"
    return out^


# Proves: the filters of a request become the query's: a host id, a serial, the time, the component's token and every severity at least as
# bad as the one asked (`info` all three, `warning` two, `critical` one), unspecified ones none.
# Catches: a severity filter that lists only the one asked, or the ones below it.
def test_a_request_becomes_its_query() raises:
    var want = Query.of_limit(3)
    want.host_id = Optional[String]("host-a")
    want.serial = Optional[String]("SN-1")
    want.since_unix = 5
    want.component = Optional[String]("pcie")
    want.severities = ["warning", "critical"]
    want.after = Optional[Place](_place(9, "host-b", "e"))
    var query = query_of(_filled(HardwareSeverity.HARDWARE_SEVERITY_WARNING))
    assert_true(Bool(query))
    assert_equal(query.value(), want)
    assert_equal(
        query_of(_filled(HardwareSeverity.HARDWARE_SEVERITY_INFO)).value().severities, ["info", "warning", "critical"]
    )
    assert_equal(query_of(_filled(HardwareSeverity.HARDWARE_SEVERITY_CRITICAL)).value().severities, ["critical"])
    assert_equal(len(query_of(_filled(HardwareSeverity.HARDWARE_SEVERITY_UNSPECIFIED)).value().severities), 0)
    assert_equal(query_of(request()).value(), Query.of_limit(MAX_LOG_PAGE))


def _one(component: Int, severity: Int, state: Int) -> HardwareEvent:
    var out = event("e")
    out.component = HardwareComponent(component)
    out.severity = HardwareSeverity(severity)
    out.state = HardwareEventState(state)
    return out^


# Proves: every component, severity and state the daemon can send is kept as its token and answered as the value it was, and a value this
# release does not know (a later daemon's) is kept as `unspecified`; a token this release does not know (a later coordinator's) is answered
# unspecified, with the record's message.
# Catches: a token that reads back as another value, and a record of a later release refused or dropped instead of shown by its message.
def test_every_value_is_kept_as_its_token_and_an_unknown_one_reads_unspecified() raises:
    var who = host("host-a")
    for component in range(9):
        for severity in range(4):
            for state in range(4):
                var kept = Record.of(who, "", "", 0, _one(component, severity, state))
                var answered = kept.to_proto().event.value().copy()
                assert_equal(Int(answered.component.value), component)
                assert_equal(Int(answered.severity.value), severity)
                assert_equal(Int(answered.state.value), state)
    var known = Record.of(
        who,
        "",
        "",
        0,
        _one(
            HardwareComponent.HARDWARE_COMPONENT_MEMORY,
            HardwareSeverity.HARDWARE_SEVERITY_WARNING,
            HardwareEventState.HARDWARE_EVENT_STATE_ASSERTED,
        ),
    )
    assert_equal(known.component, "memory")
    assert_equal(known.severity, "warning")
    assert_equal(known.state, "asserted")
    var odd = Record.of(who, "", "", 0, _one(42, 42, 42))
    assert_equal(odd.component, "unspecified")
    assert_equal(odd.severity, "unspecified")
    assert_equal(odd.state, "unspecified")
    var later = record("host-a", "e", 1, "memory", "info")
    later.component = "gpu"
    later.severity = "fatal"
    later.state = "flapping"
    var shown = later.to_proto().event.value().copy()
    assert_equal(Int(shown.component.value), 0)
    assert_equal(Int(shown.severity.value), 0)
    assert_equal(Int(shown.state.value), 0)
    assert_equal(shown.message, "e on host-a")
    var loud = record("host-a", "e", 1, "MEMORY", "Critical")
    loud.state = "Asserted"
    var read = loud.to_proto().event.value().copy()
    assert_equal(Int(read.component.value), HardwareComponent.HARDWARE_COMPONENT_MEMORY)
    assert_equal(Int(read.severity.value), HardwareSeverity.HARDWARE_SEVERITY_CRITICAL)
    assert_equal(Int(read.state.value), HardwareEventState.HARDWARE_EVENT_STATE_ASSERTED)


# Proves: the token of each value of the three enums is the name of the value without its prefix, in lower case: the tables sit at the
# numbers of the generated enums' values, and a number past them has the token `unspecified`.
# Catches: a table out of step with the proto (a value added or reordered), which would write a record under another part's token.
def test_the_tables_of_tokens_follow_the_numbers_of_the_enums() raises:
    assert_equal(component_token(HardwareComponent.HARDWARE_COMPONENT_UNSPECIFIED), "unspecified")
    assert_equal(component_token(HardwareComponent.HARDWARE_COMPONENT_MEMORY), "memory")
    assert_equal(component_token(HardwareComponent.HARDWARE_COMPONENT_CPU), "cpu")
    assert_equal(component_token(HardwareComponent.HARDWARE_COMPONENT_PCIE), "pcie")
    assert_equal(component_token(HardwareComponent.HARDWARE_COMPONENT_DISK), "disk")
    assert_equal(component_token(HardwareComponent.HARDWARE_COMPONENT_THERMAL), "thermal")
    assert_equal(component_token(HardwareComponent.HARDWARE_COMPONENT_POWER), "power")
    assert_equal(component_token(HardwareComponent.HARDWARE_COMPONENT_BOARD), "board")
    assert_equal(component_token(HardwareComponent.HARDWARE_COMPONENT_HOST), "host")
    assert_equal(len(component_tokens()), HardwareComponent.HARDWARE_COMPONENT_HOST + 1)
    assert_equal(severity_token(HardwareSeverity.HARDWARE_SEVERITY_UNSPECIFIED), "unspecified")
    assert_equal(severity_token(HardwareSeverity.HARDWARE_SEVERITY_INFO), "info")
    assert_equal(severity_token(HardwareSeverity.HARDWARE_SEVERITY_WARNING), "warning")
    assert_equal(severity_token(HardwareSeverity.HARDWARE_SEVERITY_CRITICAL), "critical")
    assert_equal(len(severity_tokens()), HardwareSeverity.HARDWARE_SEVERITY_CRITICAL + 1)
    assert_equal(state_token(HardwareEventState.HARDWARE_EVENT_STATE_UNSPECIFIED), "unspecified")
    assert_equal(state_token(HardwareEventState.HARDWARE_EVENT_STATE_EVENT), "event")
    assert_equal(state_token(HardwareEventState.HARDWARE_EVENT_STATE_ASSERTED), "asserted")
    assert_equal(state_token(HardwareEventState.HARDWARE_EVENT_STATE_DEASSERTED), "deasserted")
    assert_equal(len(state_tokens()), HardwareEventState.HARDWARE_EVENT_STATE_DEASSERTED + 1)
    assert_equal(component_token(9), "unspecified")
    assert_equal(component_token(-1), "unspecified")
    assert_equal(severity_token(4), "unspecified")
    assert_equal(state_token(4), "unspecified")


# Proves: a record is one compact JSON line, its 17 fields in the order of the struct (the order serde writes them), and reads back as
# the record it was; a text is escaped as serde_json escapes it.
# Catches: a field out of order or left out (a line the release before could not read), and a text written without its escapes.
def test_a_record_is_one_json_line_in_the_order_of_the_struct() raises:
    var one = record("host-a", "sel:01", 100, "memory", "critical")
    one.of_previous_boot = False
    one.by = "alice"
    one.about = "sel:00"
    one.raw = 'a "quoted" \\ line\n'
    var line = one.to_json()
    assert_equal(
        line,
        '{"host_id":"host-a","event_id":"sel:01","machine_serial":"SN-host-a","time_unix":100,"observed_unix":160,'
        '"boot_id":"b7c1","of_previous_boot":false,"component":"memory","subject":"DIMM D1","severity":"critical",'
        '"state":"event","source":"sel","code":"memory_uncorrectable","message":"sel:01 on host-a",'
        '"raw":"a \\"quoted\\" \\\\ line\\n","about":"sel:00","by":"alice"}',
    )
    assert_equal(Record.from_json(line), one)
    assert_equal(String(one), "Record " + line)


# Proves: a line an earlier release wrote, which lacks the fields added since (`machine_serial`, `boot_id`, `of_previous_boot`, `subject`,
# `raw`, `about`, `by`), reads with their defaults, and a line of a later release, with fields this one does not know, reads without
# them.
# Catches: a reader that refuses a line for a field added or missing, which would lose a host's log across a release.
def test_a_line_of_an_earlier_release_reads_with_defaults_and_a_later_one_with_its_extras_ignored() raises:
    var earlier = Record.from_json(
        '{"host_id":"h","event_id":"e","time_unix":1,"observed_unix":2,"component":"memory","severity":"info","state":"event",'
        '"source":"sel","code":"c","message":"m"}'
    )
    var want = Record()
    want.host_id = "h"
    want.event_id = "e"
    want.time_unix = 1
    want.observed_unix = 2
    want.component = "memory"
    want.severity = "info"
    want.state = "event"
    want.source = "sel"
    want.code = "c"
    want.message = "m"
    assert_equal(earlier, want)
    var later = Record.from_json(
        '{"host_id":"h","event_id":"e","time_unix":1,"observed_unix":2,"component":"memory","severity":"info","state":"event",'
        '"source":"sel","code":"c","message":"m","gpu_temperature":{"c":90}}'
    )
    assert_equal(later, want)


def _refused(line: String) -> String:
    """Why `line` is not a record."""
    try:
        _ = Record.from_json(line)
    except why:
        return String(why)
    return String()


# Proves: a line that lacks a required field, holds a field of the wrong type, or is not JSON is refused, naming the field where serde does.
# Catches: a line taken as a record with a field made up, which would write a record no daemon sent.
def test_a_line_that_is_not_a_record_is_refused() raises:
    assert_equal(_refused('{"event_id":"e"}'), "missing field `host_id`")
    assert_equal(
        _refused(
            '{"host_id":"h","event_id":"e","time_unix":"1","observed_unix":2,"component":"c","severity":"s","state":"x",'
            '"source":"sel","code":"c","message":"m"}'
        ),
        'invalid type: string "1", expected u64',
    )
    assert_true(_refused("not json").byte_length() > 0)


# Proves: places order by their time, then by the bytes of the host id, then by the bytes of the `event_id`: upper case before lower
# case and `-` before `_`, whatever a language's collation says.
# Catches: an order by a collation the database's `COLLATE "C"` does not keep, so that a page token skips or repeats records.
def test_places_order_by_time_then_by_the_bytes_of_host_and_event() raises:
    assert_true(_place(1, "z", "z").before(_place(2, "a", "a")))
    assert_false(_place(2, "a", "a").before(_place(1, "z", "z")))
    assert_true(_place(1, "host-a", "SEL:9").before(_place(1, "host-a", "sel:02")))
    assert_true(_place(1, "host-a", "sel-10").before(_place(1, "host-a", "sel_10")))
    assert_true(_place(1, "host-a", "e").before(_place(1, "host-b", "a")))
    assert_true(_place(1, "host-a", "e").before(_place(1, "host-a", "e0")))
    assert_false(_place(1, "host-a", "e").before(_place(1, "host-a", "e")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
