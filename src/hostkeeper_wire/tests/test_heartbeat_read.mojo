# =============================================================================
# test_heartbeat_read.mojo -- how the coordinator reads a heartbeat: the legacy
# service, the names of the facts it drops, the order feature, the size.
# =============================================================================
#
# The port of crates/hostkeeper-wire/src/wire_legacy_tests.rs,
# wire_dropped_facts_tests.rs, wire_size_tests.rs and the heartbeat part of
# wire_order_tests.rs, with tests of `read_heartbeat`'s own rules (the order the
# reasons are joined in, the facts sorted, a fact `null` in a service entry, a
# service name that is no text).
#
# `read_heartbeat` reads a heartbeat strictly and, when that refuses it, reads it
# again with each bad droppable value dropped and the reason kept. `legacy` is
# the coordinator's legacy service, whose state is the top level of a heartbeat.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_wire.heartbeat_read import HeartbeatRead, read_heartbeat
from hostkeeper_wire.wire import Heartbeat, MAX_HEARTBEAT_BYTES
from hostkeeper_wire.wire_report import MAX_SERVICES, ORDER_FEATURE

comptime WHY = "kbf is the top level of a heartbeat, not a service"
comptime TOP = '"platform":"linux-x86_64","version":"1.0","health":"healthy"'


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _bytes_of(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _service(name: String) -> String:
    return String('{"name":"') + name + '","version":"1.0","health":"healthy"}'


def _list(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


def _joined(items: List[String]) -> String:
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += ","
        out += items[i]
    return out^


def _beat(extra: String, services: List[String]) -> String:
    """A heartbeat of the top fields, `updating` 2.0, `extra` (empty, or starting with a comma) and a services list."""
    return (
        String("{")
        + TOP
        + ',"updating":"2.0"'
        + extra
        + ',"services":['
        + _joined(services)
        + "]}"
    )


def _read(text: String, legacy: String) raises -> HeartbeatRead:
    return read_heartbeat(_bytes_of(text), Optional[String](legacy))


def _facts(extra: String, services: List[String]) raises -> List[String]:
    """The names of the facts dropped reading a beat of `extra` and `services` for the legacy service `kbf`."""
    var text = String("{") + TOP + extra
    if len(services) > 0:
        text += String(',"services":[') + _joined(services) + "]"
    text += "}"
    return _read(text, "kbf").extras_dropped_facts.copy()


def _numbered(count: Int) -> List[String]:
    var out = List[String]()
    for i in range(count):
        out.append(String("svc-") + String(i))
    return out^


def test_the_strict_read_reserves_no_name() raises:
    # A list that names `kbf` is a list like any other to `Heartbeat`, whose
    # reader knows no legacy service. Catches the strict read reserving a name.
    var read = Heartbeat.parse_json(_beat("", _list(_service("kbf"), _service("db"))))
    var names = List[String]()
    for i in range(len(read.services.value())):
        names.append(read.services.value()[i].name)
    assert_equal(len(names), 2)
    assert_equal(names[0], "kbf")
    assert_equal(names[1], "db")


def test_a_list_naming_the_legacy_service_is_dropped_with_its_reason() raises:
    # A list that names the legacy service is dropped, the reason is the fixed
    # text naming the legacy service, and the top level is read as sent. Catches
    # a list that names the legacy service kept, which would count its state
    # twice, and the rest of the heartbeat lost with it.
    var read = _read(_beat("", _list(_service("db"), _service("kbf"))), "kbf")
    assert_false(Bool(read.beat.services))
    assert_equal(read.services_dropped.value(), String(WHY))
    assert_false(Bool(read.extras_dropped))
    assert_equal(read.beat.version.as_str(), "1.0")
    assert_equal(read.beat.updating.value().as_str(), "2.0")


def test_without_a_legacy_service_no_name_is_reserved() raises:
    # With no legacy service nothing is reserved, and the list that names `kbf`
    # is kept as it is. Catches the reserved name hard-wired.
    var text = _beat("", _list(_service("kbf"), _service("db")))
    var read = read_heartbeat(_bytes_of(text), Optional[String]())
    assert_false(Bool(read.services_dropped))
    assert_equal(len(read.beat.services.value()), 2)


def test_the_reserved_name_is_the_one_given() raises:
    # The reserved name is the one given, and a list that does not name it is
    # kept. Catches the reserved name being `kbf` whatever the parameter says.
    var text = _beat("", _list(_service("kbf"), _service("db")))
    var read = _read(text, "db")
    assert_false(Bool(read.beat.services))
    assert_equal(read.services_dropped.value(), "db is the top level of a heartbeat, not a service")
    var kept = _read(text, "web")
    assert_false(Bool(kept.services_dropped))
    assert_equal(len(kept.beat.services.value()), 2)


def test_a_heartbeat_with_no_list_drops_nothing() raises:
    # A heartbeat with no list is read as one with none, with or without a
    # legacy service. Catches a heartbeat with no list read as if it had one.
    var text = String("{") + TOP + "}"
    var without = read_heartbeat(_bytes_of(text), Optional[String]())
    assert_false(Bool(without.beat.services))
    assert_false(Bool(without.services_dropped))
    var with_legacy = _read(text, "kbf")
    assert_false(Bool(with_legacy.beat.services))
    assert_false(Bool(with_legacy.services_dropped))


def test_the_loose_read_drops_a_list_naming_the_legacy_service_too() raises:
    # A heartbeat with a bad optional fact goes through the loose read, and its
    # list that names the legacy service is dropped there too, beside the
    # dropped fact, each with its own reason. Catches the legacy check run only
    # on the strict read.
    var read = _read(_beat(',"step":{"name":"verify"}', _list(_service("kbf"))), "kbf")
    assert_false(Bool(read.beat.services))
    assert_false(Bool(read.beat.step))
    assert_equal(read.services_dropped.value(), String(WHY))
    assert_equal(len(read.extras_dropped_facts), 1)
    assert_equal(read.extras_dropped_facts[0], "step")
    assert_equal(read.extras_dropped.value(), "step: missing field `attempt`")


def test_a_list_bad_for_another_reason_keeps_that_reason() raises:
    # A list dropped for being bad is not given a second reason: a list that is
    # bad for its own sake keeps that reason alone. Catches a reason replaced by
    # the legacy one.
    var read = _read(_beat("", _list(_service("kbf"), _service("kbf"))), "kbf")
    assert_false(Bool(read.beat.services))
    assert_equal(read.services_dropped.value(), "a service is listed twice")


def test_each_bad_top_level_fact_is_reported_by_its_name() raises:
    # Each of the six facts, bad at the top level, is the one name reported,
    # with the text of its error. Catches a fact that is dropped but not named,
    # so that it cannot be counted by name.
    var keys = _list("agent_features", "step", "commit", "step_secs", "promotion_pending", "deferred")
    var values = _list(
        '["Bad Name"]',
        '{"name":"verify"}',
        '"maybe"',
        '{"A":1}',
        '"yes"',
        '{"target":"1.2","reason":"Busy","retry_after_secs":1}',
    )
    var whys = _list(
        "agent_features: not a feature name",
        "step: missing field `attempt`",
        "commit: unknown variant `maybe`, expected `uncommitted` or `committed`",
        "step_secs: not a step name: [a-z0-9_], 1 to 16 bytes",
        'promotion_pending: invalid type: string "yes", expected a boolean',
        "deferred: not a token: [a-z0-9_], 1 to 64 bytes",
    )
    for i in range(len(keys)):
        var text = String("{") + TOP + ',"' + keys[i] + '":' + values[i] + "}"
        var read = _read(text, "kbf")
        assert_equal(len(read.extras_dropped_facts), 1, keys[i])
        assert_equal(read.extras_dropped_facts[0], keys[i])
        assert_equal(read.extras_dropped.value(), whys[i])
        assert_false(Bool(read.services_dropped))


def test_the_names_are_sorted_and_each_is_reported_once() raises:
    # Two bad facts are reported sorted, and the same fact bad at the top level
    # and in two service entries is reported once. Catches a name reported once
    # per bad value, or in the order the beat listed them.
    var first = String('{"name":"db","version":"1.0","health":"healthy","step":{"name":"verify"}}')
    var second = String(
        '{"name":"web","version":"1.0","health":"healthy","step":{"name":"verify"},"commit":"maybe"}'
    )
    var got = _facts(',"step":{"name":"verify"},"commit":"maybe"', _list(first, second))
    assert_equal(len(got), 2)
    assert_equal(got[0], "commit")
    assert_equal(got[1], "step")


def test_the_facts_are_sorted_by_their_bytes() raises:
    # Three bad facts met in the order `step`, `commit`, `agent` are reported
    # as `agent`, `commit`, `step`. Catches a sort that keeps the order met or
    # that puts a name in the wrong place.
    var got = _facts(',"agent":7,"step":7,"commit":7', List[String]())
    assert_equal(len(got), 3)
    assert_equal(got[0], "agent")
    assert_equal(got[1], "commit")
    assert_equal(got[2], "step")


def test_the_reasons_are_joined_in_the_order_the_facts_are_met() raises:
    # The reasons of the entries' facts come first, then those of the top
    # level's facts in the order of `agent_features`, `step`, `commit`,
    # `step_secs`, `promotion_pending`, `deferred`, `agent`, joined with `; `.
    # Catches reasons joined in the document's order or with another separator.
    var entry = String('{"name":"db","version":"1.0","health":"healthy","commit":"maybe"}')
    var text = _beat(',"agent":7,"commit":"maybe","step":7', _list(entry))
    var read = _read(text, "kbf")
    assert_equal(
        read.extras_dropped.value(),
        (
            "services[db].commit: unknown variant `maybe`, expected `uncommitted` or `committed`; "
            'step: invalid type: integer `7`, expected struct StepRun; '
            "commit: unknown variant `maybe`, expected `uncommitted` or `committed`; "
            "agent: invalid type: integer `7`, expected struct Agent"
        ),
    )
    assert_false(Bool(read.services_dropped))
    assert_equal(len(read.beat.services.value()), 1)
    assert_false(Bool(read.beat.services.value()[0].commit))


def test_a_good_beat_names_no_fact() raises:
    # A heartbeat that lost nothing names no fact. Catches a name reported for a
    # heartbeat that lost nothing.
    var got = _facts(',"commit":"committed"', _list(_service("db")))
    assert_equal(len(got), 0)


def test_a_null_fact_of_a_service_entry_is_no_bad_fact() raises:
    # A service entry whose new facts are `null` has none of them, and none is
    # dropped; the bad fact elsewhere in the beat is the only one reported.
    # Catches a `null` fact reported as bad.
    var entry = String(
        '{"name":"db","version":"1.0","health":"healthy","step":null,"commit":null,"step_secs":null,'
        '"promotion_pending":null,"deferred":null}'
    )
    var read = _read(_beat(',"commit":"maybe"', _list(entry)), "kbf")
    assert_equal(len(read.extras_dropped_facts), 1)
    assert_equal(read.extras_dropped_facts[0], "commit")
    assert_equal(len(read.beat.services.value()), 1)
    assert_false(Bool(read.beat.services.value()[0].step))
    assert_false(Bool(read.beat.services.value()[0].promotion_pending))


def test_an_entry_that_names_itself_twice_is_named_by_its_last_name() raises:
    # An entry whose `name` is given twice is the entry of its last name, as a
    # `serde_json::Value` keeps it, and a name that is no text is named by
    # nothing in the reason of its bad fact. Catches a reason naming the first
    # name or panicking on a name that is no text.
    var twice = String(
        '{"name":"a","name":"db","version":"1.0","health":"healthy","commit":"maybe"}'
    )
    var read = _read(_beat("", _list(twice)), "kbf")
    assert_equal(
        read.extras_dropped.value(),
        "services[db].commit: unknown variant `maybe`, expected `uncommitted` or `committed`",
    )
    assert_equal(read.beat.services.value()[0].name, "db")
    var unnamed = String('{"name":7,"version":"1.0","health":"healthy","commit":"maybe"}')
    var dropped = _read(_beat("", _list(unnamed)), "kbf")
    assert_equal(
        dropped.extras_dropped.value(),
        "services[].commit: unknown variant `maybe`, expected `uncommitted` or `committed`",
    )
    assert_equal(dropped.services_dropped.value(), "invalid type: integer `7`, expected a string")
    assert_false(Bool(dropped.beat.services))


def test_the_facts_of_an_entry_that_is_no_object_are_left_alone() raises:
    # A services list holding a number is dropped by the structural rule alone:
    # no fact is scrubbed or reported for it. Catches a scrub that reports a
    # fact of an entry that is no object.
    var read = _read(_beat("", _list("3")), "kbf")
    assert_equal(len(read.extras_dropped_facts), 0)
    assert_false(Bool(read.extras_dropped))
    assert_equal(read.services_dropped.value(), "invalid type: integer `3`, expected struct ServiceBeat")


def test_an_order_v1_heartbeat_keeps_a_list_naming_the_legacy_service() raises:
    # A heartbeat whose top level is the agent itself (it announces
    # `order-v1`) keeps its list naming the legacy service; any other agent has
    # the list dropped. Catches the legacy name applied to a heartbeat whose top
    # level is the agent itself, and the name ignored for every other agent.
    var order = String('["') + String(ORDER_FEATURE) + '"]'
    var entries = _list(_service("db"), _service("kbf"))
    var kept = _read(
        String("{") + TOP + ',"agent_features":' + order + ',"services":[' + _joined(entries) + "]}", "kbf"
    )
    assert_equal(len(kept.beat.services.value()), 2)
    assert_equal(kept.beat.services.value()[0].name, "db")
    assert_equal(kept.beat.services.value()[1].name, "kbf")
    assert_false(Bool(kept.services_dropped))
    var others = _list("[]", '["halt-v1"]')
    for i in range(len(others)):
        var text = String("{") + TOP + ',"agent_features":' + others[i] + ',"services":[' + _joined(entries) + "]}"
        var dropped = _read(text, "kbf")
        assert_false(Bool(dropped.beat.services))
        assert_equal(dropped.services_dropped.value(), String(WHY))


def _old_fields() -> String:
    """The old fields of one beat (a service entry, or the top level) at their bounds, without `name`, with the new
    facts' `last_update` carrying a phase, a class and a reason of 64 bytes."""
    var ones = _repeat("1", 128)
    return (
        String('"version":"')
        + ones
        + '","health":"healthy","last_update":{"target":"'
        + ones
        + '","outcome":"failed","phase":"gate_environment","class":"environment","reason":"'
        + _repeat("r", 64)
        + '"},"updating":"'
        + ones
        + '"'
    )


def _new_facts() -> String:
    """The new facts of one beat at their bounds, every number the largest its field holds."""
    var secs = String()
    for i in range(8):
        if i > 0:
            secs += ","
        var name = String("s") + String(i)
        secs += String('"') + name + _repeat("_", 16 - name.byte_length()) + '":18446744073709551615'
    return (
        String(',"step":{"name":"')
        + _repeat("n", 16)
        + '","attempt":4294967295},"commit":"uncommitted","step_secs":{'
        + secs
        + '},"promotion_pending":true,"deferred":{"target":"'
        + _repeat("1", 128)
        + '","reason":"'
        + _repeat("r", 64)
        + '","retry_after_secs":18446744073709551615}'
    )


def _full_size_beat(with_new: Bool) -> String:
    """A heartbeat of kbf and `MAX_SERVICES` services, each with its old fields at their bounds, and the new facts too
    if `with_new`."""
    var entries = List[String]()
    for i in range(MAX_SERVICES):
        var digits = String(i)
        if i < 10:
            var prefixed = String("0") + digits
            digits = prefixed^
        var entry = String('{"name":"') + _repeat("a", 62) + digits + '",' + _old_fields()
        if with_new:
            entry += _new_facts()
        entries.append(entry + "}")
    var top = String('{"platform":"linux-x86_64",') + _old_fields()
    if with_new:
        top += _new_facts()
        var features = List[String]()
        for i in range(8):
            features.append(String('"') + _repeat("r", 30) + "0" + String(i) + '"')
        top += String(',"agent_features":[') + _joined(features) + "]"
    return top + ',"services":[' + _joined(entries) + "]}"


def test_a_beat_with_every_fact_at_its_bounds_is_over_the_cap_and_the_old_fields_alone_are_not() raises:
    # The real worst case: a beat of kbf and sixteen services, every field at its
    # bound and every new fact too, is over `MAX_HEARTBEAT_BYTES` (the
    # coordinator reads no more than that), and the old fields alone are under
    # it; both read. So what keeps a beat under the cap is the agent's own size
    # check, which drops optional facts first, and not the bounds. Catches a
    # bound moved so that the worst case changes.
    var old = _full_size_beat(False)
    var full = _full_size_beat(True)
    assert_true(old.byte_length() < MAX_HEARTBEAT_BYTES, String(old.byte_length()))
    assert_true(full.byte_length() > MAX_HEARTBEAT_BYTES, String(full.byte_length()))
    var read_old = _read(old, "kbf")
    assert_false(Bool(read_old.services_dropped))
    assert_equal(len(read_old.beat.services.value()), MAX_SERVICES)
    var read_full = _read(full, "kbf")
    assert_false(Bool(read_full.services_dropped))
    assert_false(Bool(read_full.extras_dropped))
    assert_equal(len(read_full.beat.services.value()), MAX_SERVICES)


def test_the_new_facts_at_their_bounds_stay_inside_the_budget() raises:
    # The byte budget of the new facts: an old coordinator refuses a heartbeat
    # over 16 KiB, so what an agent adds to one beat is bounded: all of them at
    # their bounds add under 900 bytes to a beat (seventeen beats add under 15
    # KiB). Catches a bound raised until a beat of facts cannot fit.
    var ones = _repeat("1", 128)
    var base = (
        String('{"name":"')
        + _repeat("n", 64)
        + '","version":"'
        + ones
        + '","health":"healthy","last_update":{"target":"'
        + ones
        + '","outcome":"failed"},"updating":"'
        + ones
        + '"}'
    )
    var with_facts = (
        String('{"name":"')
        + _repeat("n", 64)
        + '","version":"'
        + ones
        + '","health":"healthy","last_update":{"target":"'
        + ones
        + '","outcome":"failed","phase":"gate_environment","class":"environment","reason":"'
        + _repeat("r", 64)
        + '"},"updating":"'
        + ones
        + '"'
        + _new_facts()
        + "}"
    )
    var extras = with_facts.byte_length() - base.byte_length()
    assert_true(17 * extras < 15 * 1024, String(extras))
    assert_true(extras < 900, String(extras))


def main() raises:
    test_the_strict_read_reserves_no_name()
    test_a_list_naming_the_legacy_service_is_dropped_with_its_reason()
    test_without_a_legacy_service_no_name_is_reserved()
    test_the_reserved_name_is_the_one_given()
    test_a_heartbeat_with_no_list_drops_nothing()
    test_the_loose_read_drops_a_list_naming_the_legacy_service_too()
    test_a_list_bad_for_another_reason_keeps_that_reason()
    test_each_bad_top_level_fact_is_reported_by_its_name()
    test_the_names_are_sorted_and_each_is_reported_once()
    test_the_facts_are_sorted_by_their_bytes()
    test_the_reasons_are_joined_in_the_order_the_facts_are_met()
    test_a_good_beat_names_no_fact()
    test_a_null_fact_of_a_service_entry_is_no_bad_fact()
    test_an_entry_that_names_itself_twice_is_named_by_its_last_name()
    test_the_facts_of_an_entry_that_is_no_object_are_left_alone()
    test_an_order_v1_heartbeat_keeps_a_list_naming_the_legacy_service()
    test_a_beat_with_every_fact_at_its_bounds_is_over_the_cap_and_the_old_fields_alone_are_not()
    test_the_new_facts_at_their_bounds_stay_inside_the_budget()
    print("test_heartbeat_read: PASS")
