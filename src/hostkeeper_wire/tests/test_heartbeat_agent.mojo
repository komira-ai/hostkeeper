# =============================================================================
# test_heartbeat_agent.mojo -- the agent, the host's clock and certificate
# facts, and the maintenance report of a heartbeat.
# =============================================================================
#
# The port of crates/hostkeeper-wire/src/wire_agent_tests.rs,
# wire_cert_state_tests.rs and wire_maintenance_tests.rs, with the tests of the
# duplicate-field rule for the fields a heartbeat reads leniently.
#
# The `agent` is absent from an agent that predates it (counted as the legacy
# agent), present from one that names itself, and dropped on its own when it is
# bad. `sent_unix`, `cert_not_after_unix`, `last_renew_error` and `maintenance`
# are optional, and a bad value of one reads as absent.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

from hostkeeper_wire.heartbeat_read import read_heartbeat
from hostkeeper_wire.names import Platform
from hostkeeper_wire.version import Version
from hostkeeper_wire.wire import (
    Agent,
    AgentName,
    Heartbeat,
    LEGACY_AGENT_NAME,
    MAX_RENEW_ERROR,
    ServiceBeat,
    clip_renew_error,
)
from hostkeeper_wire.wire_report import MAX_SERVICE_NAME

comptime BASE = '"platform":"linux-arm64","version":"1.0","health":"healthy"'
comptime OLD_BEAT = '{"platform":"linux-x86_64","version":"1.0","health":"healthy"}'
comptime NEW_BEAT = (
    '{"platform":"linux-x86_64","version":"1.0","health":"healthy","sent_unix":2000000000,'
    '"cert_not_after_unix":2000600000,"last_renew_error":"renewal refused: unknown host"}'
)
comptime TEXT = "CgR0ZXN0"


def _v(text: String) raises -> Version:
    return Version.parse(text)


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _bytes_of(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _with(extra: String) -> String:
    """A heartbeat of the base fields and `extra`, which starts with a comma or is empty."""
    return String("{") + BASE + extra + "}"


def _refusal(text: String) raises -> String:
    """The message the JSON `text` is refused with as a heartbeat; raises when it is read."""
    var message = Optional[String]()
    try:
        _ = Heartbeat.parse_json(text)
    except e:
        message = Optional[String](e.text.copy())
    if not message:
        raise Error(String("read as a heartbeat: ") + text)
    return message.take()


def _agent_refusal(text: String) raises -> String:
    """The message the JSON `text` is refused with as an agent; raises when it is read."""
    var message = Optional[String]()
    var document = parse_json_value(text)
    try:
        _ = Agent.from_json(document)
    except e:
        message = Optional[String](e.text.copy())
    if not message:
        raise Error(String("read as an agent: ") + text)
    return message.take()


def test_a_heartbeat_without_agent_counts_as_the_legacy_agent() raises:
    # A heartbeat from an agent that predates the field counts as the legacy
    # agent, has no version, and is written back without an `agent` key.
    # Catches a heartbeat counted as nobody, or an `agent` key written for none.
    var beat = Heartbeat.parse_json(_with(""))
    assert_false(Bool(beat.agent))
    assert_equal(beat.agent_name(), "kbf-updater")
    assert_equal(beat.agent_name(), String(LEGACY_AGENT_NAME))
    assert_false(Bool(beat.agent_version()))
    assert_equal(beat.write().find('"agent"').or_else(-1), -1)


def test_a_named_agent_is_read_and_written_back() raises:
    # An agent that is named is read, counted under its name and version,
    # written back as it was read, and kept by the coordinator's reader.
    # Catches an agent that is named but not read, or not written back as it was
    # read.
    var agent = '{"name":"hostkeeper-updater","version":"0.3.1"}'
    var beat = Heartbeat.parse_json(_with(String(',"agent":') + agent))
    assert_equal(beat.agent_name(), "hostkeeper-updater")
    assert_equal(beat.agent_version().value().as_str(), "0.3.1")
    assert_true(beat.agent.value() == Agent(AgentName.parse("hostkeeper-updater").value().copy(), _v("0.3.1")))
    assert_true(beat.agent.value() != Agent(AgentName.parse("other").value().copy(), _v("0.3.1")))
    assert_true(beat.agent.value() != Agent(AgentName.parse("hostkeeper-updater").value().copy(), _v("0.3.2")))
    assert_true(beat.write().endswith(String('"updating":null,"agent":') + agent + "}"))
    var read = read_heartbeat(_bytes_of(_with(String(',"agent":') + agent)), Optional[String]())
    assert_true(read.beat == beat)
    assert_false(Bool(read.extras_dropped))
    assert_equal(len(read.extras_dropped_facts), 0)


def test_a_bad_agent_is_dropped_as_the_fact_agent() raises:
    # Every kind of bad `agent` is dropped on its own, named `agent`, and the
    # heartbeat is read as one from the legacy agent; the strict read refuses
    # it. Catches a bad `agent` costing the host its heartbeat.
    var bad = List[String]()
    bad.append('{"name":"Bad Name","version":"1.0"}')
    bad.append('{"name":"","version":"1.0"}')
    bad.append('{"name":"agent","version":"not a version"}')
    bad.append('{"name":"agent"}')
    bad.append('{"name":"agent","version":"1.0","extra":1}')
    bad.append('"agent"')
    bad.append("7")
    for i in range(len(bad)):
        var text = _with(String(',"agent":') + bad[i])
        var failed = False
        try:
            _ = Heartbeat.parse_json(text)
        except:
            failed = True
        assert_true(failed, bad[i])
        var read = read_heartbeat(_bytes_of(text), Optional[String]())
        assert_false(Bool(read.beat.agent), bad[i])
        assert_equal(read.beat.agent_name(), String(LEGACY_AGENT_NAME))
        assert_equal(len(read.extras_dropped_facts), 1)
        assert_equal(read.extras_dropped_facts[0], "agent")
        assert_true(read.extras_dropped.value().startswith("agent: "), bad[i])
        assert_false(Bool(read.services_dropped))


def test_the_refusal_of_a_bad_agent_says_why() raises:
    # The text of each way an `agent` is no agent: a name that breaks the rule,
    # a missing version, an unknown field, a value that is not an object.
    # Catches a refusal that names the wrong rule or loses the Rust text.
    assert_equal(
        _agent_refusal('{"name":"Bad Name","version":"1.0"}'),
        "not an agent name: 1 to 64 bytes of a-z, 0-9 and -",
    )
    assert_equal(_agent_refusal('{"name":"agent"}'), "missing field `version`")
    assert_equal(_agent_refusal('{"version":"1.0"}'), "missing field `name`")
    assert_equal(
        _agent_refusal('{"name":"agent","version":"1.0","extra":1}'),
        "unknown field `extra`, expected `name` or `version`",
    )
    assert_equal(_agent_refusal('"agent"'), 'invalid type: string "agent", expected struct Agent')
    assert_equal(_agent_refusal('{"name":7,"version":"1.0"}'), "invalid type: integer `7`, expected a string")
    assert_equal(_agent_refusal('{"name":"a","name":"b","version":"1.0"}'), "duplicate field `name`")
    var read = Agent.from_json(parse_json_value('{"name":"a","name":"b","version":"1.0"}'), False)
    assert_equal(read.name.as_str(), "b")


def test_a_null_agent_is_no_agent() raises:
    # A `null` agent is none and is not counted as a bad one. Catches a `null`
    # `agent` dropped as a fact.
    var read = read_heartbeat(_bytes_of(_with(',"agent":null')), Optional[String]())
    assert_false(Bool(read.beat.agent))
    assert_equal(len(read.extras_dropped_facts), 0)
    assert_false(Bool(read.extras_dropped))


def test_an_agent_name_follows_the_service_name_rule() raises:
    # The agent name grammar is the service name rule: 1 to 64 bytes of
    # lowercase letters, digits and `-`, and the refusal says so; names order by
    # their text. Catches a grammar that drifted from the service name rule.
    var longest = _repeat("a", MAX_SERVICE_NAME)
    var good = List[String]()
    good.append("a")
    good.append("kbf-updater")
    good.append("x1-2")
    good.append(longest)
    for i in range(len(good)):
        var name = AgentName.parse(good[i]).value().copy()
        assert_equal(name.as_str(), good[i])
        assert_equal(String(name), good[i])
        assert_equal(AgentName.from_json(JsonValue.from_string(good[i])).as_str(), good[i])
        assert_equal(name.to_json().serialize(), String('"') + good[i] + '"')
    var bad = List[String]()
    bad.append("")
    bad.append("Agent")
    bad.append("a b")
    bad.append("a_b")
    bad.append("a/b")
    bad.append(_repeat("a", MAX_SERVICE_NAME + 1))
    for i in range(len(bad)):
        assert_false(Bool(AgentName.parse(bad[i])), bad[i])
        var message = String()
        try:
            _ = AgentName.from_json(JsonValue.from_string(bad[i]))
        except e:
            message = e.text.copy()
        assert_equal(message, "not an agent name: 1 to 64 bytes of a-z, 0-9 and -")
    var alpha = AgentName.parse("alpha").value().copy()
    var beta = AgentName.parse("beta").value().copy()
    assert_true(alpha < beta)
    assert_true(alpha <= beta)
    assert_true(beta > alpha)
    assert_true(beta >= alpha)
    assert_true(alpha != beta)
    assert_false(alpha == beta)
    assert_false(alpha > beta)


def test_a_service_beat_as_a_heartbeat_names_no_agent() raises:
    # A service entry's state turned into a heartbeat names no agent and keeps
    # the platform it is given, the entry's version and target, and no list of
    # services. Catches an entry turned into a heartbeat that claims an agent,
    # or a platform other than the one given.
    var entry = ServiceBeat.from_json(
        parse_json_value('{"name":"db","version":"2.0","health":"unhealthy","updating":"3.0"}')
    )
    var beat = entry.as_heartbeat(Platform.DARWIN_ARM64)
    assert_false(Bool(beat.agent))
    assert_equal(beat.agent_name(), String(LEGACY_AGENT_NAME))
    assert_true(beat.platform == Platform.DARWIN_ARM64)
    assert_equal(beat.version.as_str(), "2.0")
    assert_equal(beat.updating.value().as_str(), "3.0")
    assert_false(Bool(beat.services))


def test_a_heartbeat_with_the_three_fields_is_written_and_read_back_as_it_was() raises:
    # `sent_unix`, `cert_not_after_unix` and `last_renew_error` are read and
    # written back, in the order of the struct. Catches a field lost on reading
    # or on writing back.
    var read = Heartbeat.parse_json(NEW_BEAT)
    assert_equal(read.sent_unix.value(), UInt64(2000000000))
    assert_equal(read.cert_not_after_unix.value(), UInt64(2000600000))
    assert_equal(read.last_renew_error.value(), "renewal refused: unknown host")
    var written = read.write()
    assert_equal(
        written,
        (
            '{"platform":"linux-x86_64","version":"1.0","health":"healthy","last_update":null,"updating":null,'
            '"sent_unix":2000000000,"cert_not_after_unix":2000600000,"last_renew_error":"renewal refused: unknown host"}'
        ),
    )
    assert_true(Heartbeat.parse_json(written) == read)


def test_a_heartbeat_without_them_reads_with_all_three_absent_and_is_written_without_them() raises:
    # An old heartbeat reads with the three fields none and is written with
    # none of their keys. Catches a key written when its field is absent.
    var read = Heartbeat.parse_json(OLD_BEAT)
    assert_false(Bool(read.sent_unix))
    assert_false(Bool(read.cert_not_after_unix))
    assert_false(Bool(read.last_renew_error))
    var written = read.write()
    assert_equal(written.find("sent_unix").or_else(-1), -1)
    assert_equal(written.find("cert_not_after_unix").or_else(-1), -1)
    assert_equal(written.find("last_renew_error").or_else(-1), -1)


def test_the_previous_release_reads_a_heartbeat_with_the_three_fields() raises:
    # The reader of the release before the three fields knows `platform`,
    # `version` and `health` and ignores the rest; here its fields are read from
    # the document's members. Catches a new field an old coordinator cannot read
    # past.
    var document = parse_json_value(NEW_BEAT)
    assert_equal(document.get("platform").as_string(), "linux-x86_64")
    assert_equal(document.get("version").as_string(), "1.0")
    assert_equal(document.get("health").as_string(), "healthy")


def test_a_bad_value_of_one_of_them_reads_as_absent_and_the_heartbeat_is_kept() raises:
    # A text for `sent_unix`, a negative `cert_not_after_unix` and a number for
    # `last_renew_error` each read as absent; a `null` and an empty error read
    # as absent too. Catches a bad value refusing the heartbeat, or an empty
    # text counted as an error.
    var bad = Heartbeat.parse_json(
        _with(',"sent_unix":"soon","cert_not_after_unix":-1,"last_renew_error":42')
    )
    assert_false(Bool(bad.sent_unix))
    assert_false(Bool(bad.cert_not_after_unix))
    assert_false(Bool(bad.last_renew_error))
    var null = Heartbeat.parse_json(_with(',"sent_unix":null,"last_renew_error":""'))
    assert_false(Bool(null.sent_unix))
    assert_false(Bool(null.last_renew_error), "an empty text is no error")


def test_a_long_renew_error_is_cut_to_the_bound_at_a_character_boundary() raises:
    # One byte, then two-byte characters: the bound falls inside one of them, so
    # the text is cut before it; a text at the bound is kept whole. Catches a
    # cut that splits a character, or a text at the bound that is cut.
    var long = String("a") + _repeat("é", 200)
    var clipped = clip_renew_error(long)
    assert_equal(clipped, String("a") + _repeat("é", 127))
    assert_equal(clipped.byte_length(), MAX_RENEW_ERROR - 1)
    var exact = _repeat("b", MAX_RENEW_ERROR)
    assert_equal(clip_renew_error(exact), exact)
    assert_equal(clip_renew_error("short"), "short")
    var read = Heartbeat.parse_json(_with(String(',"last_renew_error":"') + long + '"'))
    assert_equal(read.last_renew_error.value(), clipped)


def test_the_loose_read_of_a_heartbeat_with_a_bad_fact_keeps_the_three_fields() raises:
    # A heartbeat with a bad `step` goes through the loose read, which keeps
    # `sent_unix`, `cert_not_after_unix` and `last_renew_error`. Catches the
    # loose read losing the three fields.
    var text = _with(
        ',"step":7,"sent_unix":2000000000,"cert_not_after_unix":2000600000,"last_renew_error":"down"'
    )
    var read = read_heartbeat(_bytes_of(text), Optional[String]())
    assert_equal(len(read.extras_dropped_facts), 1)
    assert_equal(read.extras_dropped_facts[0], "step")
    assert_equal(read.beat.sent_unix.value(), UInt64(2000000000))
    assert_equal(read.beat.cert_not_after_unix.value(), UInt64(2000600000))
    assert_equal(read.beat.last_renew_error.value(), "down")


def test_an_absent_maintenance_reads_as_none_and_is_not_written() raises:
    # A heartbeat with no `maintenance` reads it as none, drops nothing and
    # writes no such key. Catches a key written for none.
    var read = read_heartbeat(_bytes_of(_with("")), Optional[String]())
    assert_false(Bool(read.extras_dropped))
    assert_false(Bool(read.beat.maintenance))
    assert_equal(read.beat.write().find("maintenance").or_else(-1), -1)


def test_a_maintenance_text_is_kept_and_written_back_unchanged() raises:
    # A maintenance text is kept as it is and written back unchanged, and the
    # strict reader reads it back equal. Catches a text decoded, altered or lost.
    var read = read_heartbeat(_bytes_of(_with(String(',"maintenance":"') + TEXT + '"')), Optional[String]())
    assert_false(Bool(read.extras_dropped))
    assert_equal(read.beat.maintenance.value(), TEXT)
    var written = read.beat.write()
    assert_true(written.endswith(String(',"maintenance":"') + TEXT + '"}'))
    assert_true(Heartbeat.parse_json(written) == read.beat)


def test_a_maintenance_that_is_no_text_reads_as_none_and_costs_nothing() raises:
    # A `maintenance` that is a number, a list, an object, a boolean or `null`
    # reads as none and the rest of the beat is read, dropping nothing. Catches
    # a bad `maintenance` costing the host a fact or a list.
    var cases = List[String]()
    cases.append("7")
    cases.append("[1]")
    cases.append('{"a":1}')
    cases.append("true")
    cases.append("null")
    for i in range(len(cases)):
        var text = _with(String(',"maintenance":') + cases[i] + ',"record_try":4')
        var read = read_heartbeat(_bytes_of(text), Optional[String]())
        assert_false(Bool(read.services_dropped), cases[i])
        assert_false(Bool(read.extras_dropped), cases[i])
        assert_false(Bool(read.beat.maintenance), cases[i])
        assert_equal(read.beat.record_try.value(), UInt64(4))


def test_a_beat_with_its_services_dropped_keeps_its_maintenance() raises:
    # A beat whose services list is dropped by the loose reader keeps its
    # maintenance text. Catches the loose read losing the report.
    var text = _with(
        String(',"services":[{"name":"web","version":"1.0","health":"healthy"},')
        + '{"name":"web","version":"1.0","health":"healthy"}],"maintenance":"'
        + TEXT
        + '"'
    )
    var read = read_heartbeat(_bytes_of(text), Optional[String]())
    assert_true(Bool(read.services_dropped))
    assert_false(Bool(read.beat.services))
    assert_equal(read.beat.maintenance.value(), TEXT)


def test_a_field_named_twice_is_refused_even_when_it_is_read_leniently() raises:
    # serde refuses a field named twice before it reads the field's value, so a
    # lenient field named twice at the top level is refused; inside a lenient
    # value (read as a `serde_json::Value`) the last of a key named twice wins.
    # Catches a lenient field that takes the first or the last of two, and a
    # nested duplicate that is refused where serde keeps the last.
    assert_equal(_refusal(_with(',"sent_unix":1,"sent_unix":2')), "duplicate field `sent_unix`")
    assert_equal(_refusal(_with(',"maintenance":"a","maintenance":"b"')), "duplicate field `maintenance`")
    assert_equal(_refusal(_with(',"last_renew_error":"a","last_renew_error":"b"')), "duplicate field `last_renew_error`")
    assert_equal(_refusal(_with(',"local_halt":{"generation":1},"local_halt":{"generation":2}')), "duplicate field `local_halt`")
    var nested = Heartbeat.parse_json(_with(',"local_halt":{"generation":1,"generation":2}'))
    assert_equal(nested.local_halt.value().generation, UInt64(2))
    assert_equal(
        _refusal(_with(',"last_update":{"target":"1.0","target":"2.0","outcome":"failed"}')),
        "duplicate field `target`",
    )


def test_a_name_twice_inside_the_agent_is_refused_unless_a_fact_is_dropped() raises:
    # The strict read refuses an agent that names a key twice. The coordinator's
    # reader finds nothing dropped, so it refuses the heartbeat with the strict
    # read's error; but when another fact is dropped, the loose read reads the
    # agent as a `serde_json::Value`, whose last key wins. Catches the loose
    # read refusing what it reads as a value, or excusing what it must refuse.
    var agent = ',"agent":{"name":"a","name":"b","version":"1.0"}'
    var message = Optional[String]()
    try:
        _ = read_heartbeat(_bytes_of(_with(agent)), Optional[String]())
    except e:
        message = Optional[String](e.text.copy())
    assert_equal(message.value(), "duplicate field `name`")
    var read = read_heartbeat(_bytes_of(_with(agent + ',"commit":"maybe"')), Optional[String]())
    assert_equal(read.beat.agent_name(), "b")
    assert_equal(len(read.extras_dropped_facts), 1)
    assert_equal(read.extras_dropped_facts[0], "commit")


def main() raises:
    test_a_heartbeat_without_agent_counts_as_the_legacy_agent()
    test_a_named_agent_is_read_and_written_back()
    test_a_bad_agent_is_dropped_as_the_fact_agent()
    test_the_refusal_of_a_bad_agent_says_why()
    test_a_null_agent_is_no_agent()
    test_an_agent_name_follows_the_service_name_rule()
    test_a_service_beat_as_a_heartbeat_names_no_agent()
    test_a_heartbeat_with_the_three_fields_is_written_and_read_back_as_it_was()
    test_a_heartbeat_without_them_reads_with_all_three_absent_and_is_written_without_them()
    test_the_previous_release_reads_a_heartbeat_with_the_three_fields()
    test_a_bad_value_of_one_of_them_reads_as_absent_and_the_heartbeat_is_kept()
    test_a_long_renew_error_is_cut_to_the_bound_at_a_character_boundary()
    test_the_loose_read_of_a_heartbeat_with_a_bad_fact_keeps_the_three_fields()
    test_an_absent_maintenance_reads_as_none_and_is_not_written()
    test_a_maintenance_text_is_kept_and_written_back_unchanged()
    test_a_maintenance_that_is_no_text_reads_as_none_and_costs_nothing()
    test_a_beat_with_its_services_dropped_keeps_its_maintenance()
    test_a_field_named_twice_is_refused_even_when_it_is_read_leniently()
    test_a_name_twice_inside_the_agent_is_refused_unless_a_fact_is_dropped()
    print("test_heartbeat_agent: PASS")
