# =============================================================================
# test_types_maintenance.mojo -- the maintenance runs: the names of the enums, the JSON of a run, strict reading.
# =============================================================================
#
# Ports maintenance_runs_tests.rs: kind_names_and_proto, step_names_and_proto, skip_names_and_proto (the names, `parse`
# and the serde form; the proto mapping is not ported), minimal_run_json, full_run_json, sample_round_trips_and_covers,
# unknown_keys_are_refused. Not ported, because they test logic that is not ported (the service logic of the decisions):
# step_in_turn_and_may_start, state_cancelled, state_done, state_window_ended, state_window_ended_with_a_host_in_turn,
# state_halted_and_groups, state_scheduled_and_running, holds_turn_cases, cancel_ends_unstarted_hosts,
# prune_under_the_cap, prune_drops_the_oldest_ended, prune_never_drops_an_unended_run,
# prune_keeps_an_ended_run_that_holds_a_halted_host, new_id_counts_from_one_and_skips_taken,
# a_hosts_order_id_names_its_offer_and_stays_an_order_id, only_a_done_host_under_its_count_bakes,
# a_run_past_its_window_shows_its_unstarted_hosts_not_reached,
# a_cancelled_run_shows_its_unstarted_hosts_not_reached_since_the_cancel,
# a_repair_run_holds_its_host_from_waiting_and_cordons_it_from_the_order.
# Difference: the Rust tests compare serde_json `Value`s, whose keys are sorted; these compare the compact text, whose
# keys are in the struct's declaration order, which is what `serde_json::to_string` writes.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.maintenance_runs import (
    MAX_RUNS,
    Act,
    Kind,
    Run,
    RunHost,
    Skip,
    Step,
    sample_runs,
)


def _refusal_of_run(text: String, strict: Bool = True) -> String:
    """The text of the refusal of reading the run `text`, or `read` when it reads."""
    try:
        _ = Run.from_json(parse_document(text), strict)
    except e:
        return String(e)
    return "read"


def _refusal_of_host(text: String) -> String:
    try:
        _ = RunHost.from_json(parse_document(text))
    except e:
        return String(e)
    return "read"


# Proves every kind has its name, in order, and round-trips through `parse` and the JSON form; a name that is no kind is
# refused by `parse` (case sensitive) and by the reader, saying so. Catches a renamed or reordered kind, and a lenient
# reader.
def test_kind_names_round_trip_and_unknown_names_are_refused() raises:
    var expected: List[String] = ["macos", "xcode", "linux", "reboot", "probe", "repair"]
    var all = Kind.all()
    assert_equal(len(all), len(expected))
    for i in range(len(expected)):
        assert_equal(all[i].as_str(), expected[i])
        assert_equal(String(all[i]), expected[i])
        assert_true(Kind.parse(expected[i]).value() == all[i])
        assert_equal(write_text(all[i].to_json()), String('"') + expected[i] + '"')
        assert_true(Kind.from_json(parse_document(String('"') + expected[i] + '"')) == all[i])
    assert_true(Kind.MACOS == all[0] and Kind.REPAIR == all[5])
    assert_false(Kind.parse("bogus"))
    assert_false(Kind.parse("Macos"))
    var refused = False
    try:
        _ = Kind.from_json(parse_document('"bogus"'))
    except e:
        refused = True
        assert_equal(String(e), '"bogus" is not a Kind')
    assert_true(refused)
    refused = False
    try:
        _ = Kind.from_json(parse_document("5"))
    except e:
        refused = True
        assert_equal(String(e), "invalid type: integer `5`, expected a string")
    assert_true(refused)
    assert_true(Kind.MACOS != Kind.XCODE)


# Proves every step has its name, in order, and round-trips through `parse` and the JSON form; an unknown name is refused
# saying so. Catches a renamed step (`putting_back`, `not_back`, `not_reached` are two words).
def test_step_names_round_trip_and_unknown_names_are_refused() raises:
    var expected: List[String] = [
        "waiting",
        "staging",
        "draining",
        "applying",
        "rebooting",
        "checking",
        "putting_back",
        "done",
        "deferred",
        "halted",
        "not_back",
        "not_reached",
        "skipped",
    ]
    var all = Step.all()
    assert_equal(len(all), len(expected))
    for i in range(len(expected)):
        assert_equal(all[i].as_str(), expected[i])
        assert_equal(String(all[i]), expected[i])
        assert_true(Step.parse(expected[i]).value() == all[i])
        assert_equal(write_text(all[i].to_json()), String('"') + expected[i] + '"')
        assert_true(Step.from_json(parse_document(String('"') + expected[i] + '"')) == all[i])
    assert_true(Step.WAITING == all[0] and Step.SKIPPED == all[12] and Step.PUTTING_BACK == all[6])
    assert_false(Step.parse("bogus"))
    var refused = False
    try:
        _ = Step.from_json(parse_document('"bogus"'))
    except e:
        refused = True
        assert_equal(String(e), '"bogus" is not a Step')
    assert_true(refused)
    assert_true(Step.WAITING != Step.DONE)


# Proves every skip reason has its name, in order, and round-trips; an unknown name is refused saying so. Catches a
# renamed reason (`no_maintenance_v1` keeps its digit).
def test_skip_names_round_trip_and_unknown_names_are_refused() raises:
    var expected: List[String] = [
        "no_maintenance_v1", "held", "excluded", "mdm_conflict", "no_update_account", "filevault_not_ready"
    ]
    var all = Skip.all()
    assert_equal(len(all), len(expected))
    for i in range(len(expected)):
        assert_equal(all[i].as_str(), expected[i])
        assert_equal(String(all[i]), expected[i])
        assert_true(Skip.parse(expected[i]).value() == all[i])
        assert_equal(write_text(all[i].to_json()), String('"') + expected[i] + '"')
        assert_true(Skip.from_json(parse_document(String('"') + expected[i] + '"')) == all[i])
    assert_true(Skip.NO_MAINTENANCE_V1 == all[0] and Skip.FILEVAULT_NOT_READY == all[5])
    assert_false(Skip.parse("bogus"))
    var refused = False
    try:
        _ = Skip.from_json(parse_document('"bogus"'))
    except e:
        refused = True
        assert_equal(String(e), '"bogus" is not a Skip')
    assert_true(refused)
    assert_true(Skip.HELD != Skip.EXCLUDED)


# Proves the two acts have their names and round-trip; an unknown name is refused with the Rust text (`a Act`, as
# `stringify!` makes it). Catches a renamed act or a refusal that names another type.
def test_act_names_round_trip_and_unknown_names_are_refused() raises:
    var all = Act.all()
    assert_equal(len(all), 2)
    assert_equal(all[0].as_str(), "retry")
    assert_equal(all[1].as_str(), "put_back")
    assert_equal(String(Act.PUT_BACK), "put_back")
    assert_true(Act.parse("put_back").value() == Act.PUT_BACK)
    assert_false(Act.parse("putback"))
    assert_equal(write_text(Act.RETRY.to_json()), '"retry"')
    assert_true(Act.from_json(parse_document('"retry"')) == Act.RETRY)
    var refused = False
    try:
        _ = Act.from_json(parse_document('"bogus"'))
    except e:
        refused = True
        assert_equal(String(e), '"bogus" is not a Act')
    assert_true(refused)
    assert_true(Act.RETRY != Act.PUT_BACK)


# Proves a run with nothing optional is written with its required keys alone (and an empty `hosts`), and read back from
# them alone, `hosts` absent included. Catches a default written, or a required key made optional.
def test_a_minimal_run_is_written_and_read_with_its_required_keys_alone() raises:
    var minimal = Run("run-1-1", "why", "who", 500)
    minimal.hosts.append(RunHost("host-a", Step.WAITING, 0))
    var text = String(
        '{"id":"run-1-1","reason":"why","by":"who","scheduled_unix":500,'
        '"hosts":[{"host_id":"host-a","step":"waiting","since_unix":0}]}'
    )
    assert_equal(write_text(minimal.to_json()), text)
    assert_true(Run.from_json(parse_document(text)) == minimal)
    var bare = String('{"id":"run-1-1","reason":"why","by":"who","scheduled_unix":500}')
    var read = Run.from_json(parse_document(bare))
    assert_true(read == Run("run-1-1", "why", "who", 500))
    assert_equal(len(read.hosts), 0)
    assert_equal(write_text(read.to_json()), '{"id":"run-1-1","reason":"why","by":"who","scheduled_unix":500,"hosts":[]}')


# Proves a run with every key set is written under exactly these keys and values in the Rust struct's order, with a zero
# deadline kept (it means no deadline), the run read back equal from the same text and from the text with its keys sorted
# (what the Rust test reads); a host's bake and its offers after a deferral are written only when not 0. Catches a
# skipped key written, a zero deadline dropped, or a key order that is not the struct's.
def test_a_full_run_is_written_under_exactly_its_keys_and_read_back() raises:
    var runs = sample_runs()
    var first = String(
        '{"id":"run-1900000000-1","kinds":["macos","linux"],'
        '"host_ids":["host-a","host-b","host-c","host-d","host-e","host-e1","host-e2","host-e3"],'
        '"window_start_unix":1900000100,"window_end_unix":1900003600,"batch":2,"drain_deadline_secs":0,'
        '"take_last_host":true,"reason":"kernel patch","by":"operator ana","scheduled_unix":1900000000,"hosts":['
        '{"host_id":"host-a","host_group":"web","step":"waiting","since_unix":0,"kinds":["macos","linux"]},'
        '{"host_id":"host-b","host_group":"web","step":"skipped","since_unix":0,"kinds":["linux"],'
        '"skipped_because":"no_maintenance_v1"},'
        '{"host_id":"host-c","host_group":"db","step":"skipped","since_unix":0,"skipped_because":"held"},'
        '{"host_id":"host-d","step":"skipped","since_unix":0,"skipped_because":"excluded"},'
        '{"host_id":"host-e","host_group":"web","step":"not_reached","since_unix":1900000050,"kinds":["macos"]},'
        '{"host_id":"host-e1","host_group":"web","step":"skipped","since_unix":0,"kinds":["macos"],'
        '"skipped_because":"mdm_conflict"},'
        '{"host_id":"host-e2","host_group":"web","step":"waiting","since_unix":0,"kinds":["xcode"],'
        '"skipped_because":"no_update_account"},'
        '{"host_id":"host-e3","host_group":"web","step":"skipped","since_unix":0,"kinds":["macos"],'
        '"skipped_because":"filevault_not_ready"}]}'
    )
    assert_equal(write_text(runs[0].to_json()), first)
    assert_true(Run.from_json(parse_document(first)) == runs[0])

    var second = String(
        '{"id":"run-1900000050-1","host_group":"web","reason":"put back","by":"token ci",'
        '"scheduled_unix":1900000050,"cancelled_unix":1900000200,"hosts":['
        '{"host_id":"host-f","host_group":"web","step":"done","since_unix":1900000150,'
        '"kinds":["linux","reboot"],"applied":["linux","reboot"],"baked_beats":2},'
        '{"host_id":"host-g","host_group":"web","step":"halted","since_unix":1900000160,"kinds":["linux"],'
        '"reason":"drain failed"},'
        '{"host_id":"host-h","host_group":"web","step":"not_reached","since_unix":1900000200,"kinds":["linux"]}]}'
    )
    assert_equal(write_text(runs[1].to_json()), second)
    var sorted_keys = String(
        '{"by":"token ci","cancelled_unix":1900000200,"host_group":"web","hosts":['
        '{"applied":["linux","reboot"],"baked_beats":2,"host_group":"web","host_id":"host-f","kinds":["linux","reboot"],'
        '"since_unix":1900000150,"step":"done"},'
        '{"host_group":"web","host_id":"host-g","kinds":["linux"],"reason":"drain failed","since_unix":1900000160,'
        '"step":"halted"},'
        '{"host_group":"web","host_id":"host-h","kinds":["linux"],"since_unix":1900000200,"step":"not_reached"}],'
        '"id":"run-1900000050-1","reason":"put back","scheduled_unix":1900000050}'
    )
    assert_true(Run.from_json(parse_document(sorted_keys), False) == runs[1])
    assert_true(Run.from_json(parse_document(second)) == runs[1])

    var third = runs[2].to_json()
    var third_text = write_text(third)
    assert_true('"offered_again":1' in third_text)
    assert_false("baked_beats" in third_text)
    assert_true(String('"xcode_sha256":"') + String("0123456789abcdef") * 4 + '"' in third_text)
    assert_true('"drain_deadline_secs":900' in third_text)
    assert_true('"batch":1' in third_text)
    assert_true(Run.from_json(third) == runs[2])


# Proves a host's queued act and order try are written when set and read back, and that a turn offered again, baked, queued
# and tried round-trips whole. Catches a field the sample does not hold being dropped on the way.
def test_a_hosts_queued_act_and_order_try_round_trip() raises:
    var host = RunHost("host-k", Step.HALTED, 7)
    host.queued = Optional[Act](Act.PUT_BACK)
    host.order_try = 3
    host.offered_again = 2
    host.baked_beats = 4
    host.skipped_because = Optional[Skip](Skip.HELD)
    host.reason = "why"
    host.applied.append(Kind.LINUX)
    var text = write_text(host.to_json())
    assert_equal(
        text,
        '{"host_id":"host-k","step":"halted","since_unix":7,"applied":["linux"],"skipped_because":"held",'
        '"reason":"why","offered_again":2,"baked_beats":4,"queued":"put_back","order_try":3}',
    )
    var read = RunHost.from_json(parse_document(text))
    assert_true(read == host)
    assert_true(read.queued.value() == Act.PUT_BACK)
    # A `null` Option is none.
    var nulls = RunHost.from_json(
        parse_document('{"host_id":"h","step":"done","since_unix":1,"skipped_because":null,"queued":null}')
    )
    assert_false(nulls.skipped_because)
    assert_false(nulls.queued)


# Proves the sample round-trips through JSON exactly, in order, and covers what the stores' tests rely on: hosts sorted
# by id, every skip reason, an empty group, a reason, applied kinds, a batch, a zero and an absent drain deadline, a
# cancel and a taken last host. Catches a sample that stops covering a field, which would let a store lose it unseen.
def test_the_sample_round_trips_and_covers_every_field() raises:
    var runs = sample_runs()
    assert_equal(len(runs), 4)
    var items = List[String]()
    for i in range(len(runs)):
        items.append(write_text(runs[i].to_json()))
    for i in range(len(runs)):
        assert_true(Run.from_json(parse_document(items[i])) == runs[i])
        var ids = List[String]()
        for j in range(len(runs[i].hosts)):
            ids.append(runs[i].hosts[j].host_id)
        for j in range(len(ids) - 1):
            assert_true(ids[j] < ids[j + 1])
    var skips = Skip.all()
    for k in range(len(skips)):
        var found = False
        for i in range(len(runs)):
            for j in range(len(runs[i].hosts)):
                var because = runs[i].hosts[j].skipped_because
                if because and because.value() == skips[k]:
                    found = True
        assert_true(found)
    var empty_group = False
    var reason = False
    var applied = False
    var waiting = False
    var not_reached = False
    for i in range(len(runs)):
        for j in range(len(runs[i].hosts)):
            ref host = runs[i].hosts[j]
            empty_group = empty_group or host.host_group == ""
            reason = reason or host.reason != ""
            applied = applied or len(host.applied) > 0
            waiting = waiting or host.step == Step.WAITING
            not_reached = not_reached or host.step == Step.NOT_REACHED
    assert_true(empty_group and reason and applied and waiting and not_reached)
    assert_true(runs[0].batch.value() == 2 and not runs[1].batch)
    assert_true(runs[0].drain_deadline_secs.value() == 0 and not runs[1].drain_deadline_secs)
    assert_true(runs[1].cancelled_unix.value() == 1_900_000_200)
    assert_true(runs[0].take_last_host and not runs[1].take_last_host)
    assert_true(len(runs[0].host_ids) > 0 and runs[0].host_group == "")
    assert_true(len(runs[1].host_ids) == 0 and runs[1].host_group == "web")
    assert_true(runs[0].window_end_unix != 0 and runs[1].window_end_unix == 0)
    assert_true(len(runs[1].kinds) == 0 and len(runs[3].kinds) == 1 and runs[3].kinds[0] == Kind.REPAIR)
    assert_equal(MAX_RUNS, 256)


# Proves a run or a host carrying a key it does not know is refused, not read past, with serde's list of the keys it
# knows. Catches a lost `deny_unknown_fields`, which would drop a later release's key on the next write.
def test_unknown_keys_are_refused() raises:
    var run_text = write_text(sample_runs()[0].to_json())
    var surprise = String(run_text[byte = 0 : run_text.byte_length() - 1]) + ',"surprise":1}'
    assert_equal(
        _refusal_of_run(surprise),
        "unknown field `surprise`, expected one of `id`, `kinds`, `host_ids`, `host_group`, `window_start_unix`,"
        " `window_end_unix`, `batch`, `drain_deadline_secs`, `take_last_host`, `reason`, `by`, `scheduled_unix`,"
        " `cancelled_unix`, `xcode_sha256`, `hosts`",
    )
    assert_equal(
        _refusal_of_host('{"host_id":"h","step":"done","since_unix":1,"surprise":1}'),
        "unknown field `surprise`, expected one of `host_id`, `host_group`, `step`, `since_unix`, `kinds`, `applied`,"
        " `skipped_because`, `reason`, `offered_again`, `baked_beats`, `queued`, `order_try`",
    )


# Proves a run or host missing a required key, with a value of the wrong type or form, or that is not an object is
# refused in serde's words. Catches a default taken for a required field, and a lenient number.
def test_a_run_or_host_that_does_not_read_is_refused_in_serdes_words() raises:
    assert_equal(_refusal_of_run("{}"), "missing field `id`")
    assert_equal(_refusal_of_run('{"id":"a"}'), "missing field `reason`")
    assert_equal(_refusal_of_run('{"id":"a","reason":"r"}'), "missing field `by`")
    assert_equal(_refusal_of_run('{"id":"a","reason":"r","by":"b"}'), "missing field `scheduled_unix`")
    assert_equal(_refusal_of_run("5"), "invalid type: integer `5`, expected struct Run")
    assert_equal(
        _refusal_of_run('{"id":"a","reason":"r","by":"b","scheduled_unix":1,"kinds":["bogus"]}'),
        '"bogus" is not a Kind',
    )
    assert_equal(
        _refusal_of_run('{"id":"a","reason":"r","by":"b","scheduled_unix":1,"kinds":5}'),
        "invalid type: integer `5`, expected a sequence",
    )
    assert_equal(
        _refusal_of_run('{"id":"a","reason":"r","by":"b","scheduled_unix":1,"host_ids":[1]}'),
        "invalid type: integer `1`, expected a string",
    )
    assert_equal(
        _refusal_of_run('{"id":"a","reason":"r","by":"b","scheduled_unix":1,"batch":-1}'),
        "invalid value: integer `-1`, expected u32",
    )
    assert_equal(
        _refusal_of_run('{"id":"a","reason":"r","by":"b","scheduled_unix":1,"hosts":[{"host_id":"h"}]}'),
        "missing field `step`",
    )
    assert_equal(
        _refusal_of_run('{"id":"a","id":"b","reason":"r","by":"b","scheduled_unix":1}'),
        "duplicate field `id`",
    )
    assert_true(_refusal_of_run('{"id":"a","id":"b","reason":"r","by":"b","scheduled_unix":1}', False) == "read")
    assert_equal(_refusal_of_host('{"step":"done","since_unix":1}'), "missing field `host_id`")
    assert_equal(_refusal_of_host('{"host_id":"h","step":"done"}'), "missing field `since_unix`")
    assert_equal(_refusal_of_host('{"host_id":"h","since_unix":1}'), "missing field `step`")
    assert_equal(
        _refusal_of_host('{"host_id":"h","step":"nope","since_unix":1}'),
        '"nope" is not a Step',
    )
    assert_equal(
        _refusal_of_host('{"host_id":"h","step":"done","since_unix":1,"queued":"x"}'),
        '"x" is not a Act',
    )
    assert_equal(
        _refusal_of_host('{"host_id":"h","step":"done","since_unix":1,"skipped_because":"x"}'),
        '"x" is not a Skip',
    )
    assert_equal(
        _refusal_of_host('{"host_id":"h","step":"done","since_unix":1,"order_try":-1}'),
        "invalid value: integer `-1`, expected u64",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
