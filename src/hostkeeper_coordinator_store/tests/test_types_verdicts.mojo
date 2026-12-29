# =============================================================================
# test_types_verdicts.mojo -- the stored verdicts: the JSON they are written as and the strict reader.
# =============================================================================
#
# Ports verdict_file_tests.rs: a_key_this_build_does_not_know_is_skipped, a_file_that_does_not_read_stops_the_start (the
# texts without serde_json's ` at line L column C`, and `not json` asserted by its path prefix and advice because its text
# is komira's), and the read-back half of a_recorded_verdict_is_in_the_file_and_read_back. Not ported, because they test
# logic that is not ported (the file store, the heartbeat's acks): the_file_is_beside_the_state_file,
# no_file_is_no_verdict, a_change_that_is_not_written_is_not_kept, a_record_that_changes_nothing_writes_nothing,
# the_last_verdict_heard_stands, a_counted_set_replaces_its_services_and_an_empty_service_leaves_the_file,
# a_file_that_cannot_be_read_stops_the_start, a_volatile_store_keeps_its_verdicts_in_memory,
# an_ack_is_the_same_in_the_proto, superseding_a_service_with_no_verdict_changes_nothing.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.errors import VerdictsError
from hostkeeper_coordinator_store.verdicts import Counted, Held, Kept, parse

comptime ADVICE = "; the coordinator does not guess which verdicts it acknowledged, so fix or remove the file to start"
comptime REPORT = '{"target":"2.0","outcome":"failed"}'
comptime FAILED = '{"target":"2.0","outcome":"failed","order_id":"o-1","order_try":1}'


def _s(
    a: String,
    b: String = "",
    c: String = "",
    d: String = "",
    e: String = "",
    f: String = "",
    g: String = "",
    h: String = "",
    i: String = "",
    j: String = "",
) -> String:
    """The parts joined: a string literal on the left of `+` does not make a `String`, so a text is built here."""
    return a + b + c + d + e + f + g + h + i + j


def _refusal(text: String) raises -> String:
    """The text of the refusal of `text`, or `read` when it reads."""
    try:
        _ = parse("verdicts", text)
    except e:
        assert_true(e.kind == VerdictsError.INVALID)
        return String(e)
    return "read"


# Proves a text that holds a key this build does not know (at the top, in a service, in a verdict, in a counted entry) is
# read as it knows it, and an empty object is no service. Catches a start refused on a file a later release wrote, which
# backing out to this release would not survive.
def test_a_key_this_build_does_not_know_is_skipped() raises:
    var text = _s(
        '{"later":1,"services":{"kbf":{"later":[],',
        '"standing":{"d1":{"target":"2.0","outcome":"failed","order_id":"o-1","order_try":1,"later":true}},',
        '"counted":[{"node_id":"d1","later":0,"report":',
        FAILED,
        "}]}}}",
    )
    var held = parse("verdicts", text)
    assert_equal(len(held.services), 1)
    var kept = held.services.get("kbf").value().copy()
    assert_equal(len(kept.standing), 1)
    assert_equal(kept.standing.key_at(0), "d1")
    assert_equal(kept.standing.value_at(0).order_try.value(), UInt64(1))
    assert_equal(len(kept.counted), 1)
    assert_equal(kept.counted[0].node_id.as_str(), "d1")
    assert_equal(kept.counted[0].report.order_try.value(), UInt64(1))
    assert_equal(len(parse("verdicts", "{}").services), 0)


# Proves the verdicts are written as the Rust writes them (`services` always, `standing` and `counted` only when not
# empty, the services and the hosts in key order whatever the order they were read in) and read back equal, a service with
# nothing held kept as `{}`. Catches an order that follows the file, a skip written, or a lost entry.
def test_held_is_written_in_key_order_and_read_back() raises:
    var text = _s(
        '{"services":{"zed":{"counted":[{"node_id":"d2","report":',
        FAILED,
        '}]},"kbf":{"standing":{"d2":',
        REPORT,
        ',"d1":',
        FAILED,
        '},"counted":[{"node_id":"d1","report":',
        FAILED,
        '},{"node_id":"d2","report":',
        REPORT,
    ) + '}]},"none":{}}}'
    var held = parse("verdicts", text)
    var written = write_text(held.to_json())
    var expected = _s(
        '{"services":{"kbf":{"standing":{"d1":',
        FAILED,
        ',"d2":',
        REPORT,
        '},"counted":[{"node_id":"d1","report":',
        FAILED,
        '},{"node_id":"d2","report":',
        REPORT,
    ) + _s('}]},"none":{},"zed":{"counted":[{"node_id":"d2","report":', FAILED, "}]}}}")
    assert_equal(written, expected)
    var again = parse("verdicts", written)
    assert_true(again == held)
    assert_true(held.services.get("none").value().is_empty())
    assert_false(held.services.get("kbf").value().is_empty())
    assert_false(held.services.get("zed").value().is_empty())
    assert_equal(write_text(Held().to_json()), '{"services":{}}')
    assert_true(Kept().is_empty())
    assert_false(Held() != Held())
    assert_false(Kept() != Kept())
    var c = held.services.get("kbf").value().counted[0].copy()
    assert_true(c == Counted(c.node_id.copy(), c.report.copy()))
    assert_false(c != Counted(c.node_id.copy(), c.report.copy()))
    assert_false(held == Held())


def _case(mut cases: List[List[String]], text: String, why: String):
    cases.append([text, why])


# Proves a text that does not read stops the read with the file named, the reason and what to do, for a host id that is
# none (standing, counted, and a wrong type of it), a verdict that misses its target, and wrong shapes of each level.
# Catches a bad file read as no verdicts (the coordinator would order again what it acknowledged), or a refusal that
# does not say which value.
def test_a_text_that_does_not_read_is_refused_naming_the_file_and_why() raises:
    var cases = List[List[String]]()
    _case(
        cases,
        _s('{"services":{"kbf":{"standing":{"D 1":', REPORT, "}}}}"),
        'kbf: host "D 1": a host id has a character outside a-z, 0-9 and -',
    )
    _case(
        cases, _s('{"services":{"kbf":{"standing":{"-x":', REPORT, "}}}}"), 'kbf: host "-x": a host id starts or ends with -'
    )
    _case(cases, _s('{"services":{"kbf":{"standing":{"":', REPORT, "}}}}"), 'kbf: host "": a host id is empty')
    _case(
        cases,
        _s('{"services":{"kbf":{"counted":[{"node_id":"-x","report":', REPORT, "}]}}}"),
        'host "-x": a host id starts or ends with -',
    )
    _case(
        cases,
        _s('{"services":{"kbf":{"counted":[{"node_id":5,"report":', REPORT, "}]}}}"),
        "invalid type: integer `5`, expected a string",
    )
    _case(cases, '{"services":{"kbf":{"standing":{"d1":{"outcome":"failed"}}}}}', "missing field `target`")
    _case(
        cases, _s('{"services":{"kbf":{"counted":[{"report":', REPORT, "}]}}}"), "missing field `node_id`"
    )
    _case(cases, '{"services":{"kbf":{"counted":[{"node_id":"d1"}]}}}', "missing field `report`")
    _case(cases, "5", "invalid type: integer `5`, expected struct Held")
    _case(cases, '{"services":[]}', "invalid type: sequence, expected a map")
    _case(cases, '{"services":{"kbf":5}}', "invalid type: integer `5`, expected struct Kept")
    _case(cases, '{"services":{"kbf":{"standing":5}}}', "invalid type: integer `5`, expected a map")
    _case(cases, '{"services":{"kbf":{"counted":5}}}', "invalid type: integer `5`, expected a sequence")
    _case(cases, '{"services":{"kbf":{"counted":[5]}}}', "invalid type: integer `5`, expected struct Counted")
    _case(cases, '{"services":{},"services":{}}', "duplicate field `services`")
    for i in range(len(cases)):
        var text = cases[i][0].copy()
        var refused = False
        try:
            _ = parse("/srv/hk/desired.json.verdicts", text)
        except e:
            refused = True
            assert_true(e.kind == VerdictsError.INVALID)
            assert_equal(String(e), _s("/srv/hk/desired.json.verdicts: ", cases[i][1], ADVICE))
        assert_true(refused)
    # A text that is not JSON names the file and says what to do, in komira's words for the syntax error.
    var refused = _refusal("not json")
    assert_true(refused.startswith("verdicts: "))
    assert_true(refused.endswith(ADVICE))


# Proves a counted verdict and a Kept read from their array form (serde reads a struct from a sequence in field order) and
# write as objects, and an empty array is a Kept with nothing. Catches a reader that takes only objects.
def test_counted_and_kept_read_their_array_form() raises:
    var counted = Counted.from_json(parse_document(_s('["d1",', FAILED, "]")))
    assert_equal(counted.node_id.as_str(), "d1")
    assert_equal(write_text(counted.to_json()), _s('{"node_id":"d1","report":', FAILED, "}"))
    var kept = Kept.from_json(parse_document(_s('[{"d1":', REPORT, '},[{"node_id":"d2","report":', REPORT, "}]]")))
    assert_equal(len(kept.standing), 1)
    assert_equal(len(kept.counted), 1)
    assert_equal(len(Kept.from_json(parse_document("[]")).counted), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
