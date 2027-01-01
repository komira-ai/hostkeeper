# =============================================================================
# test_types_force.mojo -- the serde form of force.rs: ForceTargets and ForceRecord.
# =============================================================================
#
# Ports `a_force_of_a_release_records_one_digest_and_no_index` of crates/hostkeeper-coordinator/src/force_targets_tests.rs
# (the keys a record is written with, and an old record of the release before, with a `release_index` and the targets
# as the string `fleet`, reads and is written back as it was) and the force record of host_groups_tests.rs
# `every_mark` (`hosts` targets, `include_held`). The other Rust tests of force.rs, force_tests.rs,
# force_targets_tests.rs, force_rollback_tests.rs, auto_force_tests.rs and group_force_tests.rs drive the call, the
# plan and the orders (service logic that is not ported) and are not ported, but `force_targets_are_described_as_the_audit_says_them`
# (`ForceTargets.describe`, here without the call) and the id of the orders a record makes (`ForceRecord.order_id`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.force import ForceRecord, ForceTargets
from hostkeeper_coordinator_store.registry import Digest, IndexRecord


def _hex(pair: String) -> String:
    """The 64 hex characters of `pair` (two of them) repeated 32 times."""
    var out = String()
    for _ in range(32):
        out += pair
    return out^


def _targets_text(text: String) raises -> String:
    try:
        return write_text(ForceTargets.from_json(parse_document(text)).to_json())
    except e:
        return String("refused: ") + String(e)


def _record_text(text: String) raises -> String:
    try:
        return write_text(ForceRecord.from_json(parse_document(text)).to_json())
    except e:
        return String("refused: ") + String(e)


def _base(without: String = "", extra: String = "") -> String:
    """The text of a record: every field but `without`, then `extra`."""
    var fields = List[String]()
    fields.append('"version":"2.0"')
    fields.append('"generation":1')
    fields.append('"reason":"fix"')
    fields.append('"by":"operator"')
    fields.append(String('"digest":"') + _hex("11") + '"')
    fields.append('"halt_generation":1')
    fields.append('"targets":"fleet"')
    fields.append('"include_held":false')
    fields.append('"hosts":["d1"]')
    var out = String("{")
    var first = True
    for i in range(len(fields)):
        if fields[i].startswith(String('"') + without + '"'):
            continue
        if not first:
            out += ","
        out += fields[i]
        first = False
    if extra.byte_length() > 0:
        out += "," + extra
    return out + "}"


# Proves the three targets are written as serde writes the snake case enum (`"fleet"`, `{"role":..}`, `{"hosts":[..]}`)
# and read back equal, `fleet` also as the unit variant of an object. Catches a target written in another shape, which
# the release before refuses.
def test_targets_are_written_as_the_snake_case_enum() raises:
    assert_equal(_targets_text('"fleet"'), '"fleet"')
    assert_equal(_targets_text('{"fleet":null}'), '"fleet"')
    assert_equal(_targets_text('{"role":"storage"}'), '{"role":"storage"}')
    assert_equal(_targets_text('{"hosts":["d1","d2"]}'), '{"hosts":["d1","d2"]}')
    assert_equal(_targets_text('{"hosts":[]}'), '{"hosts":[]}')
    assert_equal(ForceTargets.from_json(parse_document('"fleet"')), ForceTargets.fleet())
    assert_equal(ForceTargets.from_json(parse_document('{"role":"storage"}')), ForceTargets.of_role("storage"))
    var hosts = List[String]()
    hosts.append("d1")
    hosts.append("d2")
    assert_equal(ForceTargets.from_json(parse_document('{"hosts":["d1","d2"]}')), ForceTargets.of_hosts(hosts^))
    assert_true(ForceTargets.fleet() != ForceTargets.of_role("storage"))
    assert_true(ForceTargets.of_role("a") != ForceTargets.of_role("b"))
    assert_equal(String(ForceTargets.fleet()), "Fleet")
    assert_equal(String(ForceTargets.of_role("storage")), 'Role("storage")')
    var two = List[String]()
    two.append("d1")
    two.append("d2")
    assert_equal(String(ForceTargets.of_hosts(two^)), 'Hosts(["d1", "d2"])')


# Proves a target that is no variant, a variant read as a bare string, a payload of the wrong type, an object of
# not one member and a value that is neither text nor object are refused with serde's words. Catches a target read
# leniently, which would force the wrong hosts.
def test_a_target_that_is_no_variant_is_refused_with_serdes_words() raises:
    assert_equal(
        _targets_text('"everyone"'), "refused: unknown variant `everyone`, expected one of `fleet`, `role`, `hosts`"
    )
    assert_equal(
        _targets_text('{"group":"x"}'), "refused: unknown variant `group`, expected one of `fleet`, `role`, `hosts`"
    )
    assert_equal(_targets_text('"role"'), "refused: invalid type: unit variant, expected newtype variant")
    assert_equal(_targets_text('"hosts"'), "refused: invalid type: unit variant, expected newtype variant")
    assert_equal(_targets_text('{"role":3}'), "refused: invalid type: integer `3`, expected a string")
    assert_equal(_targets_text('{"hosts":"d1"}'), 'refused: invalid type: string "d1", expected a sequence')
    assert_equal(_targets_text('{"fleet":1}'), "refused: invalid type: integer `1`, expected unit")
    assert_equal(_targets_text('{"role":"a","hosts":[]}'), "refused: invalid value: map, expected map with a single key")
    assert_equal(_targets_text("{}"), "refused: invalid value: map, expected map with a single key")
    assert_equal(_targets_text("7"), "refused: invalid type: integer `7`, expected string or map")


# Proves a record of the keys the release before reads is written with exactly the keys of the Rust test's list (no
# `release_index` when there is none), in declaration order, and reads back equal field by field. Catches a key
# added to the record, which the release before refuses (B8).
def test_a_record_with_no_index_is_written_in_field_order_without_one() raises:
    var text = (
        '{"version":"2.0","generation":1,"reason":"fix","by":"operator","digest":"' + _hex("11")
        + '","halt_generation":1,"targets":"fleet","include_held":false,"hosts":["d1"]}'
    )
    assert_equal(_record_text(text), text)
    var record = ForceRecord.from_json(parse_document(text))
    assert_equal(record.version, Version.parse("2.0"))
    assert_equal(record.generation, 1)
    assert_equal(record.reason, "fix")
    assert_equal(record.by, "operator")
    assert_equal(record.digest, Digest.parse(_hex("11")))
    assert_false(Bool(record.release_index))
    assert_equal(record.halt_generation, 1)
    assert_equal(record.targets, ForceTargets.fleet())
    assert_false(record.include_held)
    assert_equal(len(record.hosts), 1)
    assert_equal(record.hosts[0], "d1")
    assert_true(String(record).startswith('ForceRecord { version: 2.0, generation: 1, reason: "fix"'))


# Proves an old record, written by the release before with a `release_index` and the targets as the string `fleet`,
# still reads and is written back as it was. Catches an old record with an index refused or rewritten.
def test_an_old_record_with_an_index_reads_and_is_written_back_as_it_was() raises:
    var text = (
        '{"version":"2.0","generation":1,"reason":"fix","by":"operator","digest":"' + _hex("11")
        + '","release_index":{"digest":"' + _hex("11") + '","packages":{"linux-x86_64":"' + _hex("22")
        + '"}},"halt_generation":1,"targets":"fleet","include_held":false,"hosts":["d1"]}'
    )
    assert_equal(_record_text(text), text)
    var record = ForceRecord.from_json(parse_document(text))
    assert_true(Bool(record.release_index))
    assert_equal(record.release_index.value().digest, Digest.parse(_hex("11")))
    assert_equal(
        write_text(record.release_index.value().to_json()),
        '{"digest":"' + _hex("11") + '","packages":{"linux-x86_64":"' + _hex("22") + '"}}',
    )
    var plain = ForceRecord.from_json(parse_document(_base()))
    assert_true(record != plain)


# Proves the record of a group's force (host_groups_tests `every_mark`: hosts as the targets, held pairs included, two
# hosts) is written with the targets as an object and reads back equal. Catches targets lost or flattened.
def test_a_group_force_record_with_hosts_targets_round_trips() raises:
    var hosts = List[String]()
    hosts.append("web-01")
    hosts.append("web-02")
    var ordered = List[String]()
    ordered.append("web-01")
    var record = ForceRecord(
        Version.parse("2.3.1"),
        1,
        String("fix forward"),
        String("alice"),
        Digest.parse(_hex("ab")),
        Optional[IndexRecord](),
        2,
        ForceTargets.of_hosts(hosts^),
        True,
        ordered^,
    )
    var text = (
        '{"version":"2.3.1","generation":1,"reason":"fix forward","by":"alice","digest":"' + _hex("ab")
        + '","halt_generation":2,"targets":{"hosts":["web-01","web-02"]},"include_held":true,"hosts":["web-01"]}'
    )
    assert_equal(write_text(record.to_json()), text)
    assert_equal(ForceRecord.from_json(parse_document(text)), record)


# Proves every field of a record counts in equality. Catches an equality that leaves a field out, so that a changed
# force reads as unchanged.
def test_every_field_of_a_record_counts_in_equality() raises:
    var base = ForceRecord.from_json(parse_document(_base()))
    assert_equal(base, ForceRecord.from_json(parse_document(_base())))
    var changed = base.copy()
    changed.version = Version.parse("2.1")
    assert_true(base != changed)
    changed = base.copy()
    changed.generation = 2
    assert_true(base != changed)
    changed = base.copy()
    changed.reason = String("other")
    assert_true(base != changed)
    changed = base.copy()
    changed.by = String("other")
    assert_true(base != changed)
    changed = base.copy()
    changed.digest = Digest.parse(_hex("22"))
    assert_true(base != changed)
    changed = base.copy()
    changed.release_index = Optional[IndexRecord](IndexRecord(Digest.parse(_hex("11"))))
    assert_true(base != changed)
    changed = base.copy()
    changed.halt_generation = 2
    assert_true(base != changed)
    changed = base.copy()
    changed.targets = ForceTargets.of_role("storage")
    assert_true(base != changed)
    changed = base.copy()
    changed.include_held = True
    assert_true(base != changed)
    changed = base.copy()
    changed.hosts = List[String]()
    assert_true(base != changed)


# Proves a record is read as strictly as the Rust `deny_unknown_fields` struct: an unknown key, each missing required
# field, a digest that is no digest, a wrong type, a field named twice (when the text is read itself) and a null
# `release_index` (an `Option`, so none) come out as serde says. Catches a reader that skips a key it does not know.
def test_a_record_is_read_strictly() raises:
    assert_equal(
        _record_text(_base(extra='"until":1')),
        "refused: unknown field `until`, expected one of `version`, `generation`, `reason`, `by`, `digest`,"
        " `release_index`, `halt_generation`, `targets`, `include_held`, `hosts`",
    )
    assert_equal(_record_text(_base("version")), "refused: missing field `version`")
    assert_equal(_record_text(_base("generation")), "refused: missing field `generation`")
    assert_equal(_record_text(_base("reason")), "refused: missing field `reason`")
    assert_equal(_record_text(_base("by")), "refused: missing field `by`")
    assert_equal(_record_text(_base("digest")), "refused: missing field `digest`")
    assert_equal(_record_text(_base("halt_generation")), "refused: missing field `halt_generation`")
    assert_equal(_record_text(_base("targets")), "refused: missing field `targets`")
    assert_equal(_record_text(_base("include_held")), "refused: missing field `include_held`")
    assert_equal(_record_text(_base("hosts")), "refused: missing field `hosts`")
    assert_true(_record_text(_base(extra='"digest":"zz"')).startswith("refused: "))
    assert_equal(_record_text(_base(extra='"generation":2')), "refused: duplicate field `generation`")
    assert_equal(_record_text(_base(extra='"release_index":null')), _base())
    assert_equal(
        _record_text(_base("generation", '"generation":"1"')), 'refused: invalid type: string "1", expected u64'
    )
    assert_equal(
        _record_text(_base("include_held", '"include_held":0')), "refused: invalid type: integer `0`, expected a boolean"
    )
    assert_equal(_record_text('"x"'), 'refused: invalid type: string "x", expected struct ForceRecord')
    assert_equal(
        _record_text(
            String('["2.0",1,"fix","operator","') + _hex("11") + '",null,1,"fleet",false,["d1"]]'
        ),
        _base(),
    )
    var non_strict = ForceRecord.from_json(parse_document(_base(extra='"generation":2')), False)
    assert_equal(non_strict.generation, 2)


# Proves: the targets of a force are described as the audit says them: `fleet`, `role <name>` and `hosts <a>,<b>`.
# Catches: a reason that leaves out which hosts a force went to.
def test_force_targets_are_described_as_the_audit_says_them() raises:
    assert_equal(ForceTargets.fleet().describe(), "fleet")
    assert_equal(ForceTargets.of_role("storage").describe(), "role storage")
    var hosts = List[String]()
    hosts.append("d1")
    hosts.append("d2")
    assert_equal(ForceTargets.of_hosts(hosts^).describe(), "hosts d1,d2")
    assert_equal(ForceTargets.of_hosts(List[String]()).describe(), "hosts ")


# Proves: the orders of a force carry the id `force-<generation>`.
# Catches: two forces of a service whose orders could not be told apart.
def test_the_orders_of_a_force_are_named_by_its_generation() raises:
    var record = ForceRecord.from_json(parse_document(_base()))
    assert_equal(record.order_id(), "force-" + String(record.generation))
    record.generation = 12
    assert_equal(record.order_id(), "force-12")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
