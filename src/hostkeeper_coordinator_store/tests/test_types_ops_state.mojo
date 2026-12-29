# =============================================================================
# test_types_ops_state.mojo -- the serde form, the default and the emptiness of ops.rs: HostOps, Exclusion, ServiceOps and
# OpsState.
# =============================================================================
#
# Ports, from crates/hostkeeper-coordinator/src/ops_tests.rs: `the_file_reads_and_writes_every_field_of_the_schema` (the
# FULL ops file reads into the state built by hand and is written back as it is, key for key; the halts file's reports
# are tested with the halts), `an_empty_state_writes_the_schema_with_every_table` (a service with nothing set is written
# with explicit nulls and empty lists), `a_missing_file_is_the_empty_state_and_opening_creates_nothing` (the default state
# is empty, one change makes it not) and `an_unknown_key_anywhere_refuses_to_start` (the six places with an unknown key
# and the five texts that are no ops state, each refused). From ops_platform_tests.rs and the inventory tests: an
# inventory record is written only when there is one. The rest of ops_tests.rs, ops_commit_tests.rs, ops_crash_tests.rs,
# ops_downgrade_tests.rs, ops_platform_tests.rs and the other tests of the store over files and of the write orders drive
# `OpsStore` and the files backend (not ported) and are not ported; so are `a_newer_schema_refuses_to_start...` and
# `a_path_that_cannot_be_read_is_an_io_error`, which test `parse` and the file reader.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire.version import Version
from hostkeeper_wire.wire import UpdateResult

from hostkeeper_coordinator_store._json import member, parse_document, write_text
from hostkeeper_coordinator_store.assignment import Entry, ServiceAssignments
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.groups_marks import GroupMarks, GroupsMarks
from hostkeeper_coordinator_store.halts import Halt, HaltAck, HaltOrigin
from hostkeeper_coordinator_store.holds import HoldMark, HoldScope
from hostkeeper_coordinator_store.inventory import InventoryRecord
from hostkeeper_coordinator_store.maintenance_runs import sample_runs
from hostkeeper_coordinator_store.ops_state import (
    Exclusion,
    HostOps,
    OpsState,
    SCHEMA,
    ServiceOps,
)
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.rollouts import Rollout
from hostkeeper_coordinator_store.trusted_publishers import TrustedPublisher

comptime FULL = (
    '{"schema":1,"hosts":{"n1":{"labels":{"zone":"a"}}},"excluded":[{"service":"kbf","node_id":"n2","reason":"disk'
    ' replaced"}],"services":{"kbf":{"halt":{"node_id":"n3","check":"tainted","target":"2.0"},"halt_acked":[{"node_id":"n4","target":"1.5"}],'
    '"last_good":"1.0","bad":["1.9"],"repository":"private","trusted_publishers":[{"repository":"acme/kbf","workflow":'
    '".github/workflows/release.yml","ref":"refs/heads/main","environment":"prod","repository_id":"42",'
    '"called_workflows":["acme/hk/.github/workflows/set.yml@abc"],"host_groups":["lab"]}]}},"audit":[{"seq":7,'
    '"by":"operator","action":"exclude","service":"kbf","node_id":"n2","reason":"disk replaced"}]}'
)


def _v(text: String) raises -> Version:
    return Version.parse(text)


def _hex(pair: String) -> String:
    var out = String()
    for _ in range(32):
        out += pair
    return out^


def _read(text: String) raises -> String:
    """What reading the ops state `text` and writing it back says, or the refusal."""
    try:
        return write_text(OpsState.from_json(parse_document(text), False).to_json())
    except e:
        return String("refused: ") + String(e)


def _service(text: String) raises -> String:
    try:
        return write_text(ServiceOps.from_json(parse_document(text)).to_json())
    except e:
        return String("refused: ") + String(e)


def _exclude(mut state: OpsState, node: String):
    state.excluded.append(Exclusion(String("kbf"), node, String("disk replaced")))


# Proves an ops file holding one of everything its schema had before the halt release reads into the state a test builds
# by hand, and is written back as it is, key for key and in the order the release before reads. Catches a field
# dropped on a round trip, a key written in another order, or a default written where the file had none.
def test_the_file_reads_and_writes_every_field_of_the_schema() raises:
    var state = OpsState.from_json(parse_document(FULL), False)
    var want = OpsState()
    var labels = OrderedMap[String]()
    _ = labels.insert("zone", "a")
    _ = want.hosts.insert("n1", HostOps(labels^))
    _exclude(want, "n2")
    var marks = ServiceOps()
    marks.halt = Optional[Halt](
        Halt(String("n3"), String("tainted"), _v("2.0"), Optional[UpdateResult](), HaltOrigin.HOOK)
    )
    marks.halt_acked.append(HaltAck(String("n4"), _v("1.5"), Optional[UpdateResult]()))
    marks.last_good = Optional[Version](_v("1.0"))
    marks.bad.append(_v("1.9"))
    marks.repository = Optional[String]("private")
    var publishers = List[TrustedPublisher]()
    var called = List[String]()
    called.append("acme/hk/.github/workflows/set.yml@abc")
    var groups = List[String]()
    groups.append("lab")
    publishers.append(
        TrustedPublisher(
            String("acme/kbf"),
            String(".github/workflows/release.yml"),
            String("refs/heads/main"),
            String("prod"),
            String("42"),
            called^,
            Optional[List[String]](groups^),
        )
    )
    marks.trusted_publishers = Optional[List[TrustedPublisher]](publishers^)
    _ = want.services.insert("kbf", marks^)
    var seven = AuditEntry.new(String("operator"), String("exclude"))
    seven.seq = 7
    seven.service = Optional[String]("kbf")
    seven.node_id = Optional[String]("n2")
    seven.reason = Optional[String]("disk replaced")
    want.audit.append(seven^)
    assert_equal(state, want)
    assert_equal(state.schema, SCHEMA)
    assert_equal(write_text(state.to_json()), write_text(parse_document(FULL)))
    assert_equal(OpsState.from_json(parse_document(FULL)), want)
    assert_equal(state.services.get("kbf").value().copy().halt.value().origin, HaltOrigin.HOOK)
    assert_equal(String(want), "OpsState { schema: 1, hosts: 1, excluded: 1, services: 1, audit: 1 }")


# Proves an empty state writes the five keys a reader of the schema looks for, and the marks of a service with nothing
# set are explicit nulls and empty lists. Catches a key the release before needs left out, or a later key written for
# nothing.
def test_an_empty_state_writes_the_schema_with_every_table() raises:
    assert_equal(
        write_text(OpsState().to_json()), '{"schema":1,"hosts":{},"excluded":[],"services":{},"audit":[]}'
    )
    var state = OpsState()
    _ = state.services.insert("kbf", ServiceOps())
    var wrote = state.to_json()
    assert_equal(
        write_text(member(wrote, "services", True).value().copy()),
        '{"kbf":{"halt":null,"halt_acked":[],"last_good":null,"bad":[]}}',
    )
    assert_equal(write_text(member(wrote, "hosts", True).value().copy()), "{}")
    assert_equal(write_text(member(wrote, "excluded", True).value().copy()), "[]")
    assert_equal(write_text(member(wrote, "schema", True).value().copy()), "1")


# Proves the default state is empty and any one change makes it not, whatever it changes: a host, an exclusion, a
# service, the audit ring, a hold, an assignment, an inventory record, a plan position, a group's marks or a maintenance
# run, and the schema too. Catches an `is_empty` that leaves a part out, so that a farm with state reads as new.
def test_the_default_state_is_empty_and_each_part_makes_it_not() raises:
    var state = OpsState()
    assert_true(state.is_empty())
    assert_equal(state.schema, 1)
    _exclude(state, "n1")
    assert_false(state.is_empty())

    var host = OpsState()
    _ = host.hosts.insert("n1", HostOps())
    assert_false(host.is_empty())
    var service = OpsState()
    _ = service.services.insert("kbf", ServiceOps())
    assert_false(service.is_empty())
    var audit = OpsState()
    audit.audit.append(AuditEntry.new(String("operator"), String("exclude")))
    assert_false(audit.is_empty())
    var holds = OpsState()
    holds.holds.append(HoldMark(String("kbf"), HoldScope.fleet(), String("r"), String("b"), 1))
    assert_false(holds.is_empty())
    var assigned = OpsState()
    _ = assigned.assignments.insert("kbf", ServiceAssignments())
    assert_false(assigned.is_empty())
    var inventory = OpsState()
    inventory.inventory.append(
        InventoryRecord.from_json(parse_document('{"host_id":"d1","by":"operator","at_unix":1800000000}'))
    )
    assert_false(inventory.is_empty())
    var plans = OpsState()
    _ = plans.rollouts.insert("kbf", Rollout())
    assert_false(plans.is_empty())
    var grouped = OpsState()
    var packages = OrderedMap[GroupMarks]()
    _ = packages.insert("tierstore", GroupMarks())
    _ = grouped.host_groups.groups.insert("web", packages^)
    assert_false(grouped.is_empty())
    var runs = OpsState()
    runs.maintenance_runs = sample_runs()
    assert_false(runs.is_empty())
    var newer = OpsState()
    newer.schema = 2
    assert_false(newer.is_empty())
    assert_true(state != OpsState())


# Proves a key this build added is written only when it holds something: holds, assignments (and then every service's
# entry, an empty one too), the inventory, the groups' marks and the maintenance runs; the plan positions never. Catches
# a later key written for nothing, which the release before refuses, or a plan position written to the ops state.
def test_the_later_keys_are_written_only_when_they_hold_something() raises:
    var base = OpsState()
    _ = base.rollouts.insert("kbf", Rollout.from_json(parse_document('{"entered":2}')))
    assert_equal(write_text(base.to_json()), '{"schema":1,"hosts":{},"excluded":[],"services":{},"audit":[]}')
    var only_empty = OpsState()
    _ = only_empty.assignments.insert("kbf", ServiceAssignments())
    assert_equal(write_text(only_empty.to_json()), '{"schema":1,"hosts":{},"excluded":[],"services":{},"audit":[]}')
    var some = OpsState()
    var roles = OrderedMap[Entry]()
    _ = roles.insert("storage", Entry.INCLUDE)
    _ = some.assignments.insert("kbf", ServiceAssignments())
    _ = some.assignments.insert(
        "web",
        ServiceAssignments(
            roles^, OrderedMap[Entry](), OrderedMap[Version](), OrderedMap[Version](), OrderedMap[UInt64](), 0
        ),
    )
    assert_equal(
        write_text(some.to_json()),
        '{"schema":1,"hosts":{},"excluded":[],"services":{},"audit":[],"assignments":{"kbf":{},"web":{"roles":{"storage":"include"}}}}',
    )
    var full = OpsState()
    full.holds.append(HoldMark(String("kbf"), HoldScope.host("d1"), String("r"), String("b"), 5))
    full.inventory.append(
        InventoryRecord.from_json(parse_document('{"host_id":"d1","by":"operator","at_unix":1800000000}'))
    )
    var packages = OrderedMap[GroupMarks]()
    var marks = GroupMarks()
    marks.halt_generation = 1
    _ = packages.insert("tierstore", marks^)
    _ = full.host_groups.groups.insert("web", packages^)
    full.maintenance_runs = sample_runs()
    var text = write_text(full.to_json())
    assert_true(
        text.startswith(
            '{"schema":1,"hosts":{},"excluded":[],"services":{},"audit":[],"holds":[{"service":"kbf","scope":{"host":"d1"},'
            '"reason":"r","by":"b","at_unix":5}],"inventory":[{"host_id":"d1","by":"operator","at_unix":1800000000}],'
            '"host_groups":{"web":{"tierstore":{"halt_generation":1}}},"maintenance_runs":[{'
        )
    )
    assert_equal(OpsState.from_json(parse_document(text)), full.without_defaults())
    assert_true(OpsState.from_json(parse_document(text)).rollouts.is_empty())


# Proves a key that is unknown anywhere in the state (at the top, in a host, an exclusion, a service, a halt or an audit
# entry) is refused, and so is a text that is no state (empty marks, a missing schema, a schema that is no number), each
# with serde's words. Catches a reader that skips what it does not know: a coordinator that skipped it could ignore a
# halt.
def test_an_unknown_key_anywhere_is_refused() raises:
    assert_equal(
        _read('{"schema":1,"future":1}'),
        "refused: unknown field `future`, expected one of `schema`, `hosts`, `excluded`, `services`, `audit`, `holds`,"
        " `assignments`, `inventory`, `host_groups`, `maintenance_runs`",
    )
    assert_equal(
        _read('{"schema":1,"hosts":{"n1":{"labels":{},"cordon":true}}}'),
        "refused: unknown field `cordon`, expected `labels`",
    )
    assert_equal(
        _read('{"schema":1,"excluded":[{"service":"kbf","node_id":"n","reason":"r","until":1}]}'),
        "refused: unknown field `until`, expected one of `service`, `node_id`, `reason`",
    )
    assert_equal(
        _read('{"schema":1,"services":{"kbf":{"urgent":true}}}'),
        "refused: unknown field `urgent`, expected one of `halt`, `halt_acked`, `halt_seen`, `halt_generation`,"
        " `last_good`, `bad`, `failure_acked`, `force`, `force_generation`, `bad_by_force`, `repository`,"
        " `trusted_publishers`",
    )
    assert_equal(
        _read('{"schema":1,"services":{"kbf":{"halt":{"node_id":"n","check":"c","target":"1.0","at":1}}}}'),
        "refused: unknown field `at`, expected one of `node_id`, `check`, `target`, `report`, `origin`",
    )
    assert_equal(
        _read('{"schema":1,"audit":[{"seq":1,"by":"b","action":"a","extra":1}]}'),
        "refused: unknown field `extra`, expected one of `seq`, `by`, `action`, `service`, `node_id`, `host_group`,"
        " `reason`",
    )
    assert_equal(_read("[]"), "refused: invalid length 0, expected struct OpsState with 10 elements")
    assert_equal(_read('{"schema":"one"}'), 'refused: invalid type: string "one", expected u32')
    assert_equal(_read('{"hosts":{}}'), "refused: missing field `schema`")
    assert_equal(
        _read('{"schema":1,"rollouts":{}}'),
        "refused: unknown field `rollouts`, expected one of `schema`, `hosts`, `excluded`, `services`, `audit`, `holds`,"
        " `assignments`, `inventory`, `host_groups`, `maintenance_runs`",
    )
    assert_equal(_read('{"schema":1,"schema":2}'), '{"schema":2,"hosts":{},"excluded":[],"services":{},"audit":[]}')
    var refused = False
    try:
        _ = OpsState.from_json(parse_document('{"schema":1,"schema":2}'))
    except e:
        refused = True
        assert_equal(String(e), "duplicate field `schema`")
    assert_true(refused)


# Proves the schema's number is read, not judged: a schema of 2 or 0 reads into a state whose `schema` says so (the
# refusal is the reader's of the ops file, which is not ported). Catches a reader that rewrites the schema, which would
# hide a file of a newer build.
def test_the_schema_number_is_kept_as_read() raises:
    assert_equal(OpsState.from_json(parse_document('{"schema":2}')).schema, 2)
    assert_equal(OpsState.from_json(parse_document('{"schema":0}')).schema, 0)
    assert_equal(_read('{"schema":2}'), '{"schema":2,"hosts":{},"excluded":[],"services":{},"audit":[]}')
    assert_equal(_read('{"schema":-1}'), "refused: invalid value: integer `-1`, expected u32")
    assert_equal(_read('{"schema":4294967296}'), "refused: invalid value: integer `4294967296`, expected u32")


# Proves a host's labels are a map written in key order, always written (an empty one too), read from nothing as no
# labels, and refused when they are not strings. Catches labels written out of order or a host written with none of the
# key the release before expects.
def test_a_hosts_labels_are_written_in_key_order_and_always() raises:
    assert_equal(
        _read('{"schema":1,"hosts":{"n2":{},"n1":{"labels":{"zone":"a","rack":"r1"}}}}'),
        '{"schema":1,"hosts":{"n1":{"labels":{"rack":"r1","zone":"a"}},"n2":{"labels":{}}},"excluded":[],"services":{},"audit":[]}',
    )
    assert_equal(
        _read('{"schema":1,"hosts":{"n1":{"labels":{"zone":1}}}}'),
        "refused: invalid type: integer `1`, expected a string",
    )
    assert_equal(
        _read('{"schema":1,"hosts":{"n1":{"labels":[]}}}'), "refused: invalid type: sequence, expected a map"
    )
    assert_equal(_read('{"schema":1,"hosts":[]}'), "refused: invalid type: sequence, expected a map")
    assert_equal(
        _read('{"schema":1,"hosts":{"n1":{"labels":{"a":"x","a":"y"}}}}'),
        '{"schema":1,"hosts":{"n1":{"labels":{"a":"y"}}},"excluded":[],"services":{},"audit":[]}',
    )
    assert_equal(HostOps(), HostOps(OrderedMap[String]()))
    var labels = OrderedMap[String]()
    _ = labels.insert("zone", "a")
    assert_true(HostOps(labels^) != HostOps())
    assert_equal(String(HostOps()), "HostOps { labels: 0 }")
    assert_equal(String(Exclusion(String("kbf"), String("n"), String("r"))), "Exclusion { service: kbf, node_id: n }")


# Proves an exclusion needs all three fields, refuses a fourth and counts each in equality. Catches an exclusion read with
# a field missing.
def test_an_exclusion_needs_service_node_and_reason() raises:
    assert_equal(
        _read('{"schema":1,"excluded":[{"service":"kbf","node_id":"n"}]}'), "refused: missing field `reason`"
    )
    assert_equal(
        _read('{"schema":1,"excluded":[{"service":"kbf","reason":"r"}]}'), "refused: missing field `node_id`"
    )
    assert_equal(_read('{"schema":1,"excluded":[{"node_id":"n","reason":"r"}]}'), "refused: missing field `service`")
    assert_equal(_read('{"schema":1,"excluded":{}}'), "refused: invalid type: map, expected a sequence")
    assert_equal(
        _read('{"schema":1,"excluded":[["kbf","n","r"]]}'),
        '{"schema":1,"hosts":{},"excluded":[{"service":"kbf","node_id":"n","reason":"r"}],"services":{},"audit":[]}',
    )
    var a = Exclusion(String("kbf"), String("n"), String("r"))
    assert_equal(a, Exclusion(String("kbf"), String("n"), String("r")))
    assert_true(a != Exclusion(String("web"), String("n"), String("r")))
    assert_true(a != Exclusion(String("kbf"), String("m"), String("r")))
    assert_true(a != Exclusion(String("kbf"), String("n"), String("s")))


# Proves each mark of a service that a later build added is written only when it holds something (after `halt`,
# `halt_acked`, `last_good` and `bad`, which are always written), in declaration order, and a trusted publisher list is
# written once it is `Some`, empty or not. Catches a mark written as a default, which the release before refuses.
def test_a_services_later_marks_are_written_only_when_they_hold_something() raises:
    assert_equal(_service("{}"), '{"halt":null,"halt_acked":[],"last_good":null,"bad":[]}')
    var report = '{"target":"2.0","outcome":"failed","phase":"halt","reason":"tainted"}'
    var full = (
        '{"halt":{"node_id":"s1","check":"tainted","target":"2.0","report":' + report + ',"origin":"updater"},'
        '"halt_acked":[{"node_id":"s3","target":"1.5","report":' + report + '}],'
        '"halt_seen":[{"node_id":"s2","target":"2.0","report":' + report + '}],"halt_generation":2,"last_good":"1.0",'
        '"bad":["2.0","2.1"],"failure_acked":[{"node_id":"s4","report":' + report + '}],"force":{"version":"1.0",'
        '"generation":3,"reason":"r","by":"b","digest":"' + _hex("11") + '","halt_generation":2,"targets":'
        '{"role":"storage"},"include_held":false,"hosts":["s1"]},"force_generation":3,"bad_by_force":["2.1"],'
        '"repository":"private","trusted_publishers":[]}'
    )
    assert_equal(_service(full), full)
    var marks = ServiceOps.from_json(parse_document(full))
    assert_equal(marks.halt_generation, 2)
    assert_equal(marks.force_generation, 3)
    assert_equal(len(marks.bad), 2)
    assert_equal(len(marks.bad_by_force), 1)
    assert_equal(len(marks.failure_acked), 1)
    assert_true(Bool(marks.trusted_publishers))
    assert_equal(len(marks.trusted_publishers.value()), 0)
    assert_equal(marks.repository.value(), "private")
    assert_equal(
        _service('{"halt":null,"halt_acked":[],"halt_seen":[],"halt_generation":0,"last_good":null,"bad":[],"force":null,'
        '"force_generation":0,"bad_by_force":[],"repository":null,"trusted_publishers":null,"failure_acked":[]}'),
        '{"halt":null,"halt_acked":[],"last_good":null,"bad":[]}',
    )
    assert_equal(
        String(marks),
        "ServiceOps { halt_acked: 1, halt_seen: 1, halt_generation: 2, bad: 2, force_generation: 3 }",
    )


# Proves a service's marks are refused as serde refuses them: a list that is null or a map, a version that is no
# version, a count that is negative, a field named twice and a field of the wrong type. Catches a service read
# leniently, which could ignore a halt or a bad mark.
def test_a_services_marks_are_read_strictly() raises:
    assert_equal(_service('{"bad":null}'), "refused: invalid type: null, expected a sequence")
    assert_equal(_service('{"halt_acked":{}}'), "refused: invalid type: map, expected a sequence")
    assert_equal(_service('{"failure_acked":3}'), "refused: invalid type: integer `3`, expected a sequence")
    assert_equal(_service('{"bad_by_force":"x"}'), 'refused: invalid type: string "x", expected a sequence')
    assert_equal(_service('{"halt_seen":7}'), "refused: invalid type: integer `7`, expected a sequence")
    assert_equal(_service('{"trusted_publishers":{}}'), "refused: invalid type: map, expected a sequence")
    assert_true(_service('{"bad":["x"]}').startswith("refused: "))
    assert_true(_service('{"last_good":"x"}').startswith("refused: "))
    assert_equal(_service('{"halt_generation":-1}'), "refused: invalid value: integer `-1`, expected u64")
    assert_equal(_service('{"force_generation":"2"}'), 'refused: invalid type: string "2", expected u64')
    assert_equal(_service('{"repository":5}'), "refused: invalid type: integer `5`, expected a string")
    assert_equal(_service('{"bad":[],"bad":[]}'), "refused: duplicate field `bad`")
    assert_equal(
        _service('{"failure_acked":[{"node_id":"n"}]}'), "refused: missing field `report`"
    )
    assert_equal(
        _service('{"trusted_publishers":[{"repository":"a","host":1}]}'),
        "refused: unknown field `host`, expected one of `repository`, `workflow`, `ref`, `environment`,"
        " `repository_id`, `called_workflows`, `host_groups`",
    )
    assert_equal(
        _service('{"trusted_publishers":[{"repository":"a"}]}'),
        '{"halt":null,"halt_acked":[],"last_good":null,"bad":[],"trusted_publishers":[{"repository":"a","workflow":"","ref":""}]}',
    )
    assert_equal(_service("[null,[],[],0,null,[]]"), '{"halt":null,"halt_acked":[],"last_good":null,"bad":[]}')
    assert_equal(
        _service("5"), "refused: invalid type: integer `5`, expected struct ServiceOps"
    )


# Proves every field of a service's marks counts in equality. Catches an equality that leaves a field out, so that a
# changed mark reads as unchanged and its service is dropped by `without_defaults`.
def test_every_mark_of_a_service_counts_in_equality() raises:
    var base = ServiceOps()
    assert_equal(base, ServiceOps())
    var marks = List[ServiceOps]()
    var one = ServiceOps()
    one.halt = Optional[Halt](Halt(String("n"), String("c"), _v("1.0"), Optional[UpdateResult](), HaltOrigin.HOOK))
    marks.append(one^)
    var two = ServiceOps()
    two.halt_acked.append(HaltAck(String("n"), _v("1.0"), Optional[UpdateResult]()))
    marks.append(two^)
    var three = ServiceOps()
    three.halt_seen.append(HaltAck(String("n"), _v("1.0"), Optional[UpdateResult]()))
    marks.append(three^)
    var four = ServiceOps()
    four.halt_generation = 1
    marks.append(four^)
    var five = ServiceOps()
    five.last_good = Optional[Version](_v("1.0"))
    marks.append(five^)
    var six = ServiceOps()
    six.bad.append(_v("1.0"))
    marks.append(six^)
    var seven = ServiceOps.from_json(
        parse_document('{"failure_acked":[{"node_id":"n","report":{"target":"1.0","outcome":"failed"}}]}')
    )
    marks.append(seven^)
    var eight = ServiceOps.from_json(
        parse_document(
            '{"force":{"version":"1.0","generation":1,"reason":"r","by":"b","digest":"' + _hex("11")
            + '","halt_generation":0,"targets":"fleet","include_held":false,"hosts":[]}}'
        )
    )
    marks.append(eight^)
    var nine = ServiceOps()
    nine.force_generation = 1
    marks.append(nine^)
    var ten = ServiceOps()
    ten.bad_by_force.append(_v("1.0"))
    marks.append(ten^)
    var eleven = ServiceOps()
    eleven.repository = Optional[String]("private")
    marks.append(eleven^)
    var twelve = ServiceOps()
    twelve.trusted_publishers = Optional[List[TrustedPublisher]](List[TrustedPublisher]())
    marks.append(twelve^)
    for i in range(len(marks)):
        assert_true(marks[i] != base)
        assert_true(marks[i] == marks[i].copy())


# Proves `without_defaults` leaves out a host with no labels, a service whose marks hold nothing, an assignment that holds
# nothing and a plan position that holds nothing, keeps the others and the rest of the state as it was, and drops the
# groups' marks at their default. Catches a backend's load that gives back a state different from the one the code
# reads (an entry that is there on one side and not on the other).
def test_without_defaults_leaves_out_every_entry_at_its_default() raises:
    var state = OpsState()
    _ = state.hosts.insert("n1", HostOps())
    var labels = OrderedMap[String]()
    _ = labels.insert("zone", "a")
    _ = state.hosts.insert("n2", HostOps(labels^))
    _ = state.services.insert("calm", ServiceOps())
    var busy = ServiceOps()
    busy.halt_generation = 1
    _ = state.services.insert("busy", busy^)
    _ = state.assignments.insert("none", ServiceAssignments())
    var roles = OrderedMap[Entry]()
    _ = roles.insert("storage", Entry.EXCLUDE)
    _ = state.assignments.insert(
        "some",
        ServiceAssignments(
            roles^, OrderedMap[Entry](), OrderedMap[Version](), OrderedMap[Version](), OrderedMap[UInt64](), 0
        ),
    )
    _ = state.rollouts.insert("idle", Rollout())
    _ = state.rollouts.insert("mid", Rollout.from_json(parse_document('{"entered":1}')))
    var packages = OrderedMap[GroupMarks]()
    _ = packages.insert("tierstore", GroupMarks())
    _ = state.host_groups.groups.insert("web", packages^)
    _exclude(state, "n3")
    state.audit.append(AuditEntry.new(String("operator"), String("exclude")))
    var kept = state.without_defaults()
    assert_equal(len(kept.hosts), 1)
    assert_equal(kept.hosts.key_at(0), "n2")
    assert_equal(len(kept.services), 1)
    assert_equal(kept.services.key_at(0), "busy")
    assert_equal(len(kept.assignments), 1)
    assert_equal(kept.assignments.key_at(0), "some")
    assert_equal(len(kept.rollouts), 1)
    assert_equal(kept.rollouts.key_at(0), "mid")
    assert_equal(len(kept.host_groups.groups), 0)
    assert_equal(len(kept.excluded), 1)
    assert_equal(len(kept.audit), 1)
    assert_equal(kept.without_defaults(), kept)
    assert_true(OpsState().without_defaults().is_empty())
    assert_equal(len(state.hosts), 2)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
