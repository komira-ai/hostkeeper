# =============================================================================
# test_service_beat.mojo -- one service's entry of a heartbeat: its health
# reason, its record try and the halt it holds of its own.
# =============================================================================
#
# The port of crates/hostkeeper-wire/src/wire_health_reason_tests.rs,
# wire_local_halt_tests.rs (the entry and the top level; the halted refusal is
# in test_update_result.mojo) and the record-try tests of wire_try_tests.rs,
# with tests of the entry's own reader and `as_heartbeat`.
#
# `health_reason`, `record_try` and `local_halt` are read leniently: a value that
# is not what the field holds reads as none, and costs the host nothing.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import parse_json_value

from hostkeeper_wire.heartbeat_read import read_heartbeat
from hostkeeper_wire.names import Platform
from hostkeeper_wire.wire import Health, Heartbeat, ServiceBeat
from hostkeeper_wire.wire_report import CommitState, LocalHalt, Token

comptime TOP = '"platform":"linux-x86_64","version":"1.0","health":"healthy"'
comptime ENTRY = (
    '{"name":"db","version":"2.0","health":"unhealthy","last_update":{"target":"2.0","outcome":"failed"},'
    '"updating":"3.0","step":{"name":"verify","attempt":1},"commit":"committed","step_secs":{"cutover":4},'
    '"promotion_pending":true,"deferred":{"target":"2.1","reason":"busy","retry_after_secs":9},"record_try":5,'
    '"local_halt":{"reason":"disk_bad","generation":2,"age_secs":7},"health_reason":"status_non_2xx"}'
)


def _bytes_of(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _beat_with(service: String, extra: String) -> String:
    """A heartbeat of one service entry and `extra`, which is empty or starts with a comma."""
    return String("{") + TOP + ',"services":[' + service + "]" + extra + "}"


def _web(member: String) -> String:
    """The entry of `web`, health `unhealthy`, and `member` (empty, or starting with a comma)."""
    return String('{"name":"web","version":"1.0","health":"unhealthy"') + member + "}"


def _read_service(member: String) raises -> ServiceBeat:
    """The entry of `web` with `member`, read by `read_heartbeat`, which drops nothing."""
    var read = read_heartbeat(_bytes_of(_beat_with(_web(member), "")), Optional[String]())
    assert_false(Bool(read.services_dropped))
    assert_false(Bool(read.extras_dropped))
    return read.beat.services.value()[0].copy()


def _halt(reason: String, generation: UInt64, age_secs: Optional[UInt64]) -> LocalHalt:
    """A local halt; `reason` that is no token is none."""
    return LocalHalt(Token.parse(reason), generation, age_secs)


def _age(secs: Int) -> Optional[UInt64]:
    return Optional[UInt64](UInt64(secs))


def test_a_services_health_reason_is_read_and_carried() raises:
    # A service entry's `health_reason` is read as given and written back as it
    # was read. Catches a reason lost on reading or on writing back.
    var one = _read_service(',"health_reason":"status_non_2xx"')
    assert_equal(one.health_reason.value(), "status_non_2xx")
    var written = one.to_json().serialize()
    assert_true(written.endswith(',"health_reason":"status_non_2xx"}'))
    assert_true(ServiceBeat.from_json(parse_json_value(written)) == one)


def test_a_missing_or_bad_health_reason_reads_as_none_and_costs_nothing() raises:
    # An entry with no reason, a null one or one that is no text reads as none,
    # and the beat is still read whole: nothing is dropped. Catches a bad
    # reason costing the host a fact or its list.
    var cases = List[String]()
    cases.append("")
    cases.append(',"health_reason":null')
    cases.append(',"health_reason":7')
    cases.append(',"health_reason":["a"]')
    for i in range(len(cases)):
        var one = _read_service(cases[i])
        assert_false(Bool(one.health_reason), cases[i])


def test_no_health_reason_writes_no_key() raises:
    # An entry with no reason is written without the key, byte for byte. Catches
    # a key written for none.
    var one = _read_service("")
    assert_equal(
        one.to_json().serialize(),
        '{"name":"web","version":"1.0","health":"unhealthy","last_update":null,"updating":null}',
    )


def test_a_services_full_local_halt_is_read_and_carried() raises:
    # A full local halt in a service entry is read with its reason, generation
    # and age, copied into the service's heartbeat, and written back as it was
    # read. Catches a halt lost on reading, on copying or on writing back.
    var one = _read_service(',"local_halt":{"reason":"disk_bad","generation":3,"age_secs":90}')
    var want = _halt("disk_bad", UInt64(3), _age(90))
    assert_true(one.local_halt.value() == want)
    assert_true(one.as_heartbeat(Platform.LINUX_X86_64).local_halt.value() == want)
    var written = one.to_json().serialize()
    assert_true(written.endswith(',"local_halt":{"reason":"disk_bad","generation":3,"age_secs":90}}'))
    assert_true(ServiceBeat.from_json(parse_json_value(written)) == one)


def test_a_local_halt_without_a_usable_reason_keeps_the_halt() raises:
    # A local halt whose reason is absent, null or no token is still a halt: the
    # reason reads as none, the generation and age are kept. Catches a halt lost
    # with its reason.
    var cases = List[String]()
    cases.append('{"generation":2,"age_secs":5}')
    cases.append('{"reason":null,"generation":2,"age_secs":5}')
    cases.append('{"reason":"Disk Bad","generation":2,"age_secs":5}')
    cases.append('{"reason":7,"generation":2,"age_secs":5}')
    for i in range(len(cases)):
        var one = _read_service(String(',"local_halt":') + cases[i])
        assert_true(one.local_halt.value() == _halt("", UInt64(2), _age(5)), cases[i])


def test_a_local_halt_without_a_usable_age_keeps_the_halt() raises:
    # An age that is absent or no whole number reads as none while the halt and
    # its generation are kept. Catches a halt lost with its age.
    var cases = List[String]()
    cases.append('{"generation":4}')
    cases.append('{"generation":4,"age_secs":-1}')
    cases.append('{"generation":4,"age_secs":"soon"}')
    for i in range(len(cases)):
        var one = _read_service(String(',"local_halt":') + cases[i])
        assert_true(one.local_halt.value() == _halt("", UInt64(4), Optional[UInt64]()), cases[i])


def test_a_bad_local_halt_reads_as_none_and_costs_nothing() raises:
    # A local halt that is no object, or whose generation is a text, a negative
    # or missing, reads as none, and the beat is still read with its other facts
    # and drops nothing. Catches a bad halt costing the host its list.
    var cases = List[String]()
    cases.append('"halted"')
    cases.append("7")
    cases.append("[1]")
    cases.append('{"generation":"3"}')
    cases.append('{"generation":-3}')
    cases.append('{"reason":"disk_bad"}')
    for i in range(len(cases)):
        var one = _web(String(',"local_halt":') + cases[i] + ',"record_try":6')
        var text = _beat_with(one, String(',"local_halt":') + cases[i])
        var read = read_heartbeat(_bytes_of(text), Optional[String]())
        assert_false(Bool(read.services_dropped), cases[i])
        assert_false(Bool(read.extras_dropped), cases[i])
        assert_false(Bool(read.beat.local_halt), cases[i])
        var services = read.beat.services.value().copy()
        assert_equal(len(services), 1)
        assert_equal(services[0].name, "web")
        assert_false(Bool(services[0].local_halt), cases[i])
        assert_equal(services[0].record_try.value(), UInt64(6))


def test_no_local_halt_writes_no_key() raises:
    # A service with no local halt is written without the key, byte for byte,
    # and so is its heartbeat. Catches a key written for none.
    var one = _read_service("")
    assert_false(Bool(one.local_halt))
    assert_equal(
        one.to_json().serialize(),
        '{"name":"web","version":"1.0","health":"unhealthy","last_update":null,"updating":null}',
    )
    assert_equal(
        one.as_heartbeat(Platform.LINUX_X86_64).write(),
        '{"platform":"linux-x86_64","version":"1.0","health":"unhealthy","last_update":null,"updating":null}',
    )


def test_a_top_level_local_halt_survives_a_dropped_fact() raises:
    # A top-level local halt is kept when the heartbeat is read again without a
    # bad optional fact (the loose read), as it is on the strict read. Catches a
    # halt lost by the loose read.
    var top = ',"local_halt":{"reason":"disk_bad","generation":9,"age_secs":1}'
    var strict = read_heartbeat(_bytes_of(_beat_with(_web(""), top)), Optional[String]())
    assert_true(strict.beat.local_halt.value() == _halt("disk_bad", UInt64(9), _age(1)))
    var loose = read_heartbeat(_bytes_of(_beat_with(_web(""), top + ',"commit":"maybe"')), Optional[String]())
    assert_true(Bool(loose.extras_dropped), "the bad fact is dropped")
    assert_true(loose.beat.local_halt.value() == _halt("disk_bad", UInt64(9), _age(1)))


def test_a_services_record_try_is_read_leniently() raises:
    # A record try of 4 reads 4, is carried into the service's heartbeat and
    # writes back as 4; absent, a text, a negative and a fraction read as none,
    # drop nothing, and leave the key out when written. Catches a record try that
    # is not read, not carried, written when absent, or that costs the host its
    # services when it is no whole number.
    var members = List[String]()
    var wants = List[Optional[UInt64]]()
    members.append(',"record_try":4')
    wants.append(Optional[UInt64](UInt64(4)))
    members.append("")
    wants.append(Optional[UInt64]())
    members.append(',"record_try":"four"')
    wants.append(Optional[UInt64]())
    members.append(',"record_try":-1')
    wants.append(Optional[UInt64]())
    members.append(',"record_try":1.5')
    wants.append(Optional[UInt64]())
    for i in range(len(members)):
        var one = _read_service(members[i])
        assert_equal(Bool(one.record_try), Bool(wants[i]), members[i])
        assert_equal(Bool(one.as_heartbeat(Platform.LINUX_X86_64).record_try), Bool(wants[i]))
        var written = one.to_json().serialize()
        if wants[i]:
            assert_equal(one.record_try.value(), wants[i].value())
            assert_equal(one.as_heartbeat(Platform.LINUX_X86_64).record_try.value(), wants[i].value())
            assert_true(written.endswith(',"record_try":4}'))
        else:
            assert_equal(written.find("record_try").or_else(-1), -1)
        assert_true(ServiceBeat.from_json(parse_json_value(written)) == one)


def test_a_top_level_record_try_survives_a_dropped_fact() raises:
    # A top-level record try is kept when the heartbeat is read again without a
    # bad optional fact (the loose read), as the reader keeps the top level's
    # other facts. Catches a top-level record try lost by the loose read.
    var strict = read_heartbeat(_bytes_of(_beat_with(_web(""), ',"record_try":7')), Optional[String]())
    assert_equal(strict.beat.record_try.value(), UInt64(7))
    var loose = read_heartbeat(_bytes_of(_beat_with(_web(""), ',"record_try":7,"commit":"maybe"')), Optional[String]())
    assert_true(Bool(loose.extras_dropped), "the bad fact is dropped")
    assert_equal(loose.beat.record_try.value(), UInt64(7))


def test_a_service_entry_is_read_with_every_fact_and_turned_into_a_heartbeat() raises:
    # An entry with every fact is read, written back byte for byte, and turned
    # into a heartbeat of a platform that carries each of its facts and none of
    # a top level's own (no services, features, agent, clock, certificate,
    # renewal error or maintenance). Catches a fact the entry reads and the
    # heartbeat does not carry, or a top-level fact invented for it.
    var one = ServiceBeat.from_json(parse_json_value(ENTRY))
    assert_equal(one.to_json().serialize(), String(ENTRY))
    var beat = one.as_heartbeat(Platform.DARWIN_ARM64)
    assert_true(beat.platform == Platform.DARWIN_ARM64)
    assert_equal(beat.version.as_str(), "2.0")
    assert_true(beat.health == Health.UNHEALTHY)
    assert_true(beat.last_update.value() == one.last_update.value())
    assert_equal(beat.updating.value().as_str(), "3.0")
    assert_equal(beat.step.value().name.as_str(), "verify")
    assert_true(beat.commit.value() == CommitState.COMMITTED)
    assert_equal(len(beat.step_secs), 1)
    assert_true(beat.promotion_pending)
    assert_equal(beat.deferred.value().retry_after_secs, UInt64(9))
    assert_equal(beat.record_try.value(), UInt64(5))
    assert_equal(beat.local_halt.value().generation, UInt64(2))
    assert_false(Bool(beat.services))
    assert_equal(len(beat.agent_features), 0)
    assert_false(Bool(beat.agent))
    assert_false(Bool(beat.sent_unix))
    assert_false(Bool(beat.cert_not_after_unix))
    assert_false(Bool(beat.last_renew_error))
    assert_false(Bool(beat.maintenance))
    assert_equal(Heartbeat.parse_json(beat.write()).write(), beat.write())


def test_a_service_entry_is_refused_as_serde_refuses_it() raises:
    # An entry that is no object, one missing a required field, one that names a
    # field twice, and one with a bad new fact are each refused with serde's text,
    # while the non-strict read (the read of a value) keeps the last of a field
    # named twice. Catches an entry read more loosely or more strictly than serde
    # reads it.
    var cases = List[String]()
    var whys = List[String]()
    cases.append("3")
    whys.append("invalid type: integer `3`, expected struct ServiceBeat")
    cases.append('{"version":"1.0","health":"healthy"}')
    whys.append("missing field `name`")
    cases.append('{"name":"a","health":"healthy"}')
    whys.append("missing field `version`")
    cases.append('{"name":"a","version":"1.0"}')
    whys.append("missing field `health`")
    cases.append('{"name":7,"version":"1.0","health":"healthy"}')
    whys.append("invalid type: integer `7`, expected a string")
    cases.append('{"name":"a","name":"b","version":"1.0","health":"healthy"}')
    whys.append("duplicate field `name`")
    cases.append('{"name":"a","version":"1.0","health":"healthy","commit":"maybe"}')
    whys.append("unknown variant `maybe`, expected `uncommitted` or `committed`")
    cases.append('{"name":"a","version":"1.0","health":"healthy","promotion_pending":"yes"}')
    whys.append('invalid type: string "yes", expected a boolean')
    for i in range(len(cases)):
        var message = Optional[String]()
        var document = parse_json_value(cases[i])
        try:
            _ = ServiceBeat.from_json(document)
        except e:
            message = Optional[String](e.text.copy())
        assert_equal(message.value(), whys[i], cases[i])
    var last = ServiceBeat.from_json(parse_json_value(cases[5]), False)
    assert_equal(last.name, "b")
    var null_facts = ServiceBeat.from_json(
        parse_json_value('{"name":"a","version":"1.0","health":"healthy","promotion_pending":null,"step_secs":null}')
    )
    assert_false(null_facts.promotion_pending)
    assert_true(null_facts.step_secs.is_empty())


def main() raises:
    test_a_services_health_reason_is_read_and_carried()
    test_a_missing_or_bad_health_reason_reads_as_none_and_costs_nothing()
    test_no_health_reason_writes_no_key()
    test_a_services_full_local_halt_is_read_and_carried()
    test_a_local_halt_without_a_usable_reason_keeps_the_halt()
    test_a_local_halt_without_a_usable_age_keeps_the_halt()
    test_a_bad_local_halt_reads_as_none_and_costs_nothing()
    test_no_local_halt_writes_no_key()
    test_a_top_level_local_halt_survives_a_dropped_fact()
    test_a_services_record_try_is_read_leniently()
    test_a_top_level_record_try_survives_a_dropped_fact()
    test_a_service_entry_is_read_with_every_fact_and_turned_into_a_heartbeat()
    test_a_service_entry_is_refused_as_serde_refuses_it()
    print("test_service_beat: PASS")
