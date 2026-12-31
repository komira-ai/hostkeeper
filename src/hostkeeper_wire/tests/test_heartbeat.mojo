# =============================================================================
# test_heartbeat.mojo -- the heartbeat: its one spelling, the fields it refuses,
# its services list, and the words it is written in.
# =============================================================================
#
# The port of the heartbeat tests of crates/hostkeeper-wire/src/wire_tests.rs
# and wire_absent_tests.rs, with the tests of the spellings (health, outcome,
# platform), of the heartbeat written with every field, and of its equality that
# the Rust derive covers. A Rust test that compared `serde_json::Value`s
# compares the exact compact text serde writes (fields in struct order).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

from hostkeeper_wire._json_read import WireError
from hostkeeper_wire.heartbeat_read import read_heartbeat
from hostkeeper_wire.names import Platform
from hostkeeper_wire.version import Version
from hostkeeper_wire.wire import (
    HEARTBEAT_PATH,
    Agent,
    MAX_HEARTBEAT_BYTES,
    Health,
    Heartbeat,
    Outcome,
    ServiceBeat,
    UpdateResult,
)
from hostkeeper_wire.wire_report import (
    CommitState,
    DeferredReport,
    LocalHalt,
    MAX_DRIFT_VERSION,
    MAX_SERVICES,
    StepRun,
    is_drift_version,
)

comptime PLAIN = '{"platform":"linux-x86_64","version":"1.0","health":"healthy"}'

comptime NEW_BEAT = (
    '{"platform":"linux-x86_64","version":"1.0","health":"healthy","services":[{"name":"other","version":"2.0",'
    '"health":"unhealthy","last_update":{"target":"2.0","outcome":"failed"},"updating":"3.0"},'
    '{"name":"third","version":"1.1","health":"healthy"}]}'
)

# A heartbeat with every field set, in the form `write()` gives it.
comptime FULL = (
    '{"platform":"linux-arm64","version":"1.5","health":"unhealthy","last_update":{"target":"1.4","outcome":"failed",'
    '"phase":"halt","class":"release","reason":"bad_unit","order_id":"o-1","order_try":2,"detail":"why",'
    '"log_tail":["a","b"]},"updating":"1.6","services":[{"name":"db","version":"2.0","health":"absent",'
    '"last_update":null,"updating":null,"step":{"name":"verify","attempt":1},"commit":"uncommitted",'
    '"step_secs":{"cutover":4},"promotion_pending":true,"deferred":{"target":"2.1","reason":"busy",'
    '"retry_after_secs":9},"record_try":3,"local_halt":{"reason":"disk_bad","generation":2,"age_secs":7},'
    '"health_reason":"status_non_2xx"}],"agent_features":["order-v1"],"step":{"name":"prepare","attempt":2},'
    '"commit":"committed","step_secs":{"cutover":41,"prepare":3},"promotion_pending":true,'
    '"deferred":{"target":"1.7","reason":"drain_bound","retry_after_secs":300},'
    '"agent":{"name":"hostkeeper-updater","version":"0.3.1"},"sent_unix":2000000000,'
    '"cert_not_after_unix":2000600000,"last_renew_error":"down","record_try":7,'
    '"local_halt":{"reason":"disk_bad","generation":9,"age_secs":1},"maintenance":"CgR0ZXN0"}'
)


def _v(text: String) raises -> Version:
    return Version.parse(text)


def _bytes_of(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _doc(platform: String, version: String, health: String, rest: String) -> String:
    """A heartbeat document with each of the three required fields given as JSON text, and `rest` after them."""
    return String('{"platform":') + platform + ',"version":' + version + ',"health":' + health + rest + "}"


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


def _beat_with(names: List[String]) -> String:
    """A heartbeat whose services list has one entry for each of `names`."""
    var entries = String()
    for i in range(len(names)):
        if i > 0:
            entries += ","
        entries += String('{"name":"') + names[i] + '","version":"1.0","health":"healthy"}'
    return _doc('"linux-x86_64"', '"1.0"', '"healthy"', String(',"services":[') + entries + "]")


def _numbered(count: Int) -> List[String]:
    var names = List[String]()
    for i in range(count):
        names.append(String("svc-") + String(i))
    return names^


def _full() raises -> Heartbeat:
    return Heartbeat.parse_json(FULL)


def test_a_heartbeat_is_written_and_read_in_one_spelling() raises:
    # A heartbeat written as the design's table spells it (the platform as the
    # release file names do, `null` for a last update and a target the host has
    # not got) and read back equal, with and without the optional fields, and
    # an unknown field ignored. Catches a wire spelling that drifted from the
    # design's table (a field renamed, the platform spelled other than the
    # release file names), and a heartbeat that does not read back as written.
    var busy = Heartbeat(Platform.DARWIN_ARM64, _v("0.1.7+g0123456789ab-3"), Health.UNHEALTHY)
    busy.last_update = Optional[UpdateResult](UpdateResult(_v("0.1.8+gabcdefabcdef-1"), Outcome.FAILED))
    busy.updating = Optional[Version](_v("0.1.9"))
    assert_equal(
        busy.write(),
        (
            '{"platform":"darwin-arm64","version":"0.1.7+g0123456789ab-3","health":"unhealthy",'
            '"last_update":{"target":"0.1.8+gabcdefabcdef-1","outcome":"failed"},"updating":"0.1.9"}'
        ),
    )
    var read = Heartbeat.parse_json(PLAIN)
    assert_false(Bool(read.last_update))
    assert_false(Bool(read.updating))
    assert_true(read.platform == Platform.LINUX_X86_64)
    assert_equal(
        read.write(),
        '{"platform":"linux-x86_64","version":"1.0","health":"healthy","last_update":null,"updating":null}',
    )
    assert_true(Heartbeat.parse_json(busy.write()) == busy)
    assert_true(Heartbeat.parse_json(read.write()) == read)
    var ok = Heartbeat.parse_json('{"platform":"linux-arm64","version":"1.0","health":"healthy","outcome":"x"}')
    assert_true(ok.platform == Platform.LINUX_ARM64)


def test_a_heartbeat_with_an_unusable_field_is_refused() raises:
    # Each field a coordinator must not accept: a version the host-side rule
    # refuses, a platform no release is built for, a health word that is not
    # one, a target of a path, a result with an outcome that is none; and each
    # of the three required fields missing. Catches a heartbeat accepted with an
    # unusable version, platform or health, or one missing a required field.
    var good = _doc('"linux-arm64"', '"1.0"', '"healthy"', "")
    _ = Heartbeat.parse_json(good)
    var refused = List[String]()
    refused.append(_doc('"linux-arm64"', '"-1"', '"healthy"', ""))
    refused.append(_doc('"linux-arm64"', '"1.0\\n"', '"healthy"', ""))
    refused.append(_doc('"linux-arm64"', '""', '"healthy"', ""))
    refused.append(_doc('"macos-arm64"', '"1.0"', '"healthy"', ""))
    refused.append(_doc('"LINUX-ARM64"', '"1.0"', '"healthy"', ""))
    refused.append(_doc("5", '"1.0"', '"healthy"', ""))
    refused.append(_doc('"linux-arm64"', '"1.0"', '"fine"', ""))
    refused.append(_doc('"linux-arm64"', '"1.0"', '"healthy"', ',"updating":"a/b"'))
    refused.append(_doc('"linux-arm64"', '"1.0"', '"healthy"', ',"last_update":{"target":"1.0","outcome":"done"}'))
    refused.append('{"version":"1.0","health":"healthy"}')
    refused.append('{"platform":"linux-arm64","health":"healthy"}')
    refused.append('{"platform":"linux-arm64","version":"1.0"}')
    for i in range(len(refused)):
        var failed = False
        try:
            _ = Heartbeat.parse_json(refused[i])
        except:
            failed = True
        assert_true(failed, refused[i])


def test_the_refusals_of_a_heartbeat_say_what_was_wrong() raises:
    # The text of each refusal of the three required fields, of a document of
    # the wrong shape, and of text that is no JSON. Catches a refusal that names
    # the wrong field or loses the Rust text of the platform and the version.
    assert_equal(
        _refusal(_doc('"macos-arm64"', '"1.0"', '"healthy"', "")),
        "not a platform: linux-x86_64, linux-arm64 or darwin-arm64",
    )
    assert_equal(
        _refusal(_doc("5", '"1.0"', '"healthy"', "")),
        "invalid type: integer `5`, expected a string",
    )
    assert_equal(
        _refusal(_doc('"linux-arm64"', '"1.0"', '"fine"', "")),
        "unknown variant `fine`, expected one of `healthy`, `unhealthy`, `absent`",
    )
    assert_equal(_refusal('{"version":"1.0","health":"healthy"}'), "missing field `platform`")
    assert_equal(_refusal('{"platform":"linux-arm64","health":"healthy"}'), "missing field `version`")
    assert_equal(_refusal('{"platform":"linux-arm64","version":"1.0"}'), "missing field `health`")
    assert_equal(
        _refusal(_doc('"linux-arm64"', '"1.0"', '"healthy"', ',"health":"healthy"')),
        "duplicate field `health`",
    )
    assert_equal(_refusal("[]"), "invalid length 0, expected struct Heartbeat with 19 elements")
    assert_true(_refusal("not json").startswith("JsonError"))


def test_a_heartbeat_carries_its_services_and_only_when_it_has_them() raises:
    # A heartbeat with `services` reads each entry's four facts and writes back
    # the same bytes (an entry without `last_update` or `updating` writes
    # `null`); one without writes no `services` key at all, so an old updater's
    # bytes are unchanged; an empty list is kept as a list, since the updater
    # knows services. Catches a services list lost, written when there is none,
    # or an empty list read as none.
    var read = Heartbeat.parse_json(NEW_BEAT)
    assert_true(Bool(read.services))
    ref services = read.services.value()
    assert_equal(len(services), 2)
    assert_equal(services[0].name, "other")
    assert_true(services[0].health == Health.UNHEALTHY)
    assert_true(Bool(services[0].updating))
    assert_equal(services[0].updating.value().as_str(), "3.0")
    assert_false(Bool(services[1].last_update))
    var as_beat = services[0].as_heartbeat(read.platform)
    assert_equal(as_beat.version.as_str(), "2.0")
    assert_false(Bool(as_beat.services))
    assert_equal(
        read.write(),
        (
            '{"platform":"linux-x86_64","version":"1.0","health":"healthy","last_update":null,"updating":null,'
            '"services":[{"name":"other","version":"2.0","health":"unhealthy","last_update":{"target":"2.0",'
            '"outcome":"failed"},"updating":"3.0"},{"name":"third","version":"1.1","health":"healthy",'
            '"last_update":null,"updating":null}]}'
        ),
    )
    var old = Heartbeat.parse_json(PLAIN)
    assert_false(Bool(old.services))
    assert_equal(old.write().find("services").or_else(-1), -1)
    var empty = Heartbeat.parse_json(_doc('"linux-x86_64"', '"1.0"', '"healthy"', ',"services":[]'))
    assert_true(Bool(empty.services))
    assert_equal(len(empty.services.value()), 0)
    assert_true(empty.write().endswith(',"services":[]}'))


def test_a_heartbeat_with_a_bad_services_list_is_refused() raises:
    # A heartbeat that lists a service twice, names a service with a character a
    # name cannot have, or none, or one over 64 bytes, is not read as a
    # `Heartbeat`, and the refusal says which rule; a `null` list is none. The
    # strict read reserves no name (the legacy service is `read_heartbeat`'s
    # parameter). Catches a bad list accepted, or refused with another rule.
    var twice = List[String]()
    twice.append("other")
    twice.append("other")
    assert_equal(_refusal(_beat_with(twice)), "a service is listed twice")
    var bad_names = List[String]()
    bad_names.append("Other")
    bad_names.append("")
    bad_names.append("a b")
    bad_names.append(_repeat("a", 65))
    for i in range(len(bad_names)):
        var one = List[String]()
        one.append(bad_names[i])
        assert_equal(_refusal(_beat_with(one)), "not a service name")
    var null = Heartbeat.parse_json(_doc('"linux-x86_64"', '"1.0"', '"healthy"', ',"services":null'))
    assert_false(Bool(null.services))
    var kbf = List[String]()
    kbf.append("kbf")
    kbf.append("db")
    var read = Heartbeat.parse_json(_beat_with(kbf))
    assert_equal(read.services.value()[0].name, "kbf")
    assert_equal(read.services.value()[1].name, "db")
    assert_true(
        _refusal(_doc('"linux-x86_64"', '"1.0"', '"healthy"', ',"services":"x"')).startswith(
            'invalid type: string "x", expected a sequence'
        )
    )


def test_a_heartbeat_with_services_is_read_by_the_struct_before_services() raises:
    # A coordinator built before `services` existed reads a new heartbeat: its
    # struct (the old fields, as the type was) ignores the unknown key. Here the
    # old fields are read from the document's members. Catches a heartbeat with
    # services that the reader before them could not read past.
    var document = parse_json_value(NEW_BEAT)
    assert_equal(document.get("platform").text, "linux-x86_64")
    assert_equal(document.get("version").text, "1.0")
    assert_equal(document.get("health").text, "healthy")
    assert_false(document.has("last_update"))
    assert_false(document.has("updating"))
    assert_true(document.has("services"))


def test_a_heartbeat_lists_at_most_the_most_services() raises:
    # The cap of the services list on both sides: a list of exactly
    # `MAX_SERVICES` is read, one more is refused with `too many services`.
    # Catches a cap that is off by one, or missing.
    assert_equal(MAX_SERVICES, 16)
    var at = Heartbeat.parse_json(_beat_with(_numbered(MAX_SERVICES)))
    assert_equal(len(at.services.value()), MAX_SERVICES)
    assert_equal(_refusal(_beat_with(_numbered(MAX_SERVICES + 1))), "too many services")


def test_a_bad_services_list_is_dropped_and_the_rest_is_kept() raises:
    # `read_heartbeat` reads a good heartbeat as it is, and for each bad list
    # (the legacy service listed, a name twice, a bad name, over the cap, an
    # entry that is no service, a list that is no list) keeps the rest of the
    # heartbeat with `services` dropped and says why. Catches a host with a bad
    # services list losing its legacy-service updates.
    var legacy = Optional[String]("kbf")
    var good = read_heartbeat(_bytes_of(String(NEW_BEAT)), legacy)
    assert_false(Bool(good.services_dropped))
    assert_equal(len(good.beat.services.value()), 2)
    assert_true(good.beat == Heartbeat.parse_json(NEW_BEAT))
    var kbf = List[String]()
    kbf.append("kbf")
    var twice = List[String]()
    twice.append("other")
    twice.append("other")
    var upper = List[String]()
    upper.append("Other")
    var bad = List[String]()
    bad.append(_beat_with(kbf))
    bad.append(_beat_with(twice))
    bad.append(_beat_with(upper))
    bad.append(_beat_with(_numbered(MAX_SERVICES + 1)))
    bad.append(_doc('"linux-x86_64"', '"1.0"', '"healthy"', ',"services":[3]'))
    bad.append(_doc('"linux-x86_64"', '"1.0"', '"healthy"', ',"services":"x"'))
    var reasons = List[String]()
    reasons.append("kbf is the top level of a heartbeat, not a service")
    reasons.append("a service is listed twice")
    reasons.append("not a service name")
    reasons.append("too many services")
    reasons.append("invalid type: integer `3`, expected struct ServiceBeat")
    reasons.append('invalid type: string "x", expected a sequence')
    for i in range(len(bad)):
        var read = read_heartbeat(_bytes_of(bad[i]), legacy)
        assert_false(Bool(read.beat.services), bad[i])
        assert_equal(read.beat.version.as_str(), "1.0")
        assert_true(Bool(read.services_dropped), bad[i])
        assert_equal(read.services_dropped.value(), reasons[i])
    var with_updating = _doc(
        '"linux-x86_64"', '"1.0"', '"healthy"', ',"updating":"2.0","services":[{"name":"kbf","version":"1.0","health":"healthy"}]'
    )
    var kept = read_heartbeat(_bytes_of(with_updating), legacy)
    assert_false(Bool(kept.beat.services))
    assert_equal(kept.beat.version.as_str(), "1.0")
    assert_true(Bool(kept.services_dropped))
    assert_equal(kept.beat.updating.value().as_str(), "2.0")


def test_a_heartbeat_that_is_wrong_beyond_its_services_is_still_refused() raises:
    # The lenient read accepts nothing wrong beyond the services list: text that
    # is not JSON, not an object, a missing, bad or duplicated field, with or
    # without a services key, is an error. Catches the loose read excusing what
    # is wrong with the heartbeat itself.
    var texts = List[String]()
    texts.append("not json")
    texts.append("[]")
    texts.append("{}")
    texts.append('{"platform":"linux-x86_64","health":"healthy"}')
    texts.append('{"platform":"linux-x86_64","health":"healthy","services":[]}')
    texts.append('{"platform":"linux-x86_64","version":"1","version":"2","health":"healthy","services":[]}')
    texts.append('{"platform":"linux-x86_64","version":"1","health":"healthy","services":3,"services":[]}')
    texts.append('{"platform":"linux-x86_64","version":"-1","health":"healthy","services":3}')
    for i in range(len(texts)):
        var failed = False
        try:
            _ = read_heartbeat(_bytes_of(texts[i]), Optional[String]("kbf"))
        except:
            failed = True
        assert_true(failed, texts[i])
    var message = Optional[String]()
    try:
        _ = read_heartbeat(_bytes_of(String("{}")), Optional[String]())
    except e:
        message = Optional[String](e.text.copy())
    assert_equal(message.value(), "missing field `platform`")


def test_a_drift_version_is_a_package_version() raises:
    # A drift version is 1 to 128 bytes of letters, digits and `.+~:_-` (an
    # epoch, a revision and a tilde included); an empty text, one of 129 bytes,
    # and one with a space, a slash or a non-ASCII letter are refused. Catches a
    # limit off by one, or a character outside the package version's set let
    # through.
    var good = List[String]()
    good.append("1.2.3-4")
    good.append("2:1.0~rc1+b2_x")
    good.append("a")
    good.append(_repeat("9", MAX_DRIFT_VERSION))
    for i in range(len(good)):
        assert_true(is_drift_version(good[i]), good[i])
    var bad = List[String]()
    bad.append("")
    bad.append("1 2")
    bad.append("1/2")
    bad.append("1.0é")
    bad.append(_repeat("9", MAX_DRIFT_VERSION + 1))
    for i in range(len(bad)):
        assert_false(is_drift_version(bad[i]), bad[i])


def test_a_heartbeat_with_health_absent_is_read_and_written_back() raises:
    # `absent` is spelled as the contract spells it: it reads, is no other
    # health, and writes back as `absent`. Catches `absent` spelled differently
    # or read as healthy.
    var read = Heartbeat.parse_json(_doc('"linux-x86_64"', '"1.0"', '"absent"', ""))
    assert_true(read.health != Health.HEALTHY)
    assert_true(read.health == Health.ABSENT)
    assert_true(read.write().startswith('{"platform":"linux-x86_64","version":"1.0","health":"absent"'))


def test_health_absent_is_refused_by_the_frozen_v0_reader() raises:
    # The health of the heartbeats before `absent` knew two words, `healthy` and
    # `unhealthy`, and its strict read refused any other; here that reader is the
    # set of the two words it spelled, which `absent` is not in, while this
    # reader names `absent` a third health. Catches the reason an agent may send
    # `absent` only after `heartbeat-v2` is advertised: a coordinator from before
    # it refuses the whole heartbeat.
    var frozen = List[String]()
    frozen.append("healthy")
    frozen.append("unhealthy")
    var document = parse_json_value(_doc('"linux-x86_64"', '"1.0"', '"absent"', ""))
    var health = document.get("health").as_string()
    var known = False
    for i in range(len(frozen)):
        if frozen[i] == health:
            known = True
    assert_false(known)
    assert_true(Health.parse(health).value() == Health.ABSENT)


def test_health_and_outcome_are_spelled_in_snake_case() raises:
    # Every health and outcome word parses, writes as itself, shows as itself,
    # and any other text is none; the unknown-variant refusal lists the words as
    # serde does (one of three, one of two). Catches a word misspelled, two
    # variants swapped, or another refusal text.
    var healths = List[Health]()
    healths.append(Health.HEALTHY)
    healths.append(Health.UNHEALTHY)
    healths.append(Health.ABSENT)
    var health_words = List[String]()
    health_words.append("healthy")
    health_words.append("unhealthy")
    health_words.append("absent")
    for i in range(len(healths)):
        assert_equal(String(healths[i].as_str()), health_words[i])
        assert_equal(String(healths[i]), health_words[i])
        assert_equal(healths[i].to_json().serialize(), String('"') + health_words[i] + '"')
        assert_true(Health.parse(health_words[i]).value() == healths[i])
        for j in range(len(healths)):
            assert_equal(healths[i] == healths[j], i == j)
            assert_equal(healths[i] != healths[j], i != j)
    assert_false(Bool(Health.parse("Healthy")))
    var outcomes = List[Outcome]()
    outcomes.append(Outcome.SUCCEEDED)
    outcomes.append(Outcome.FAILED)
    var outcome_words = List[String]()
    outcome_words.append("succeeded")
    outcome_words.append("failed")
    for i in range(len(outcomes)):
        assert_equal(String(outcomes[i].as_str()), outcome_words[i])
        assert_equal(String(outcomes[i]), outcome_words[i])
        assert_equal(outcomes[i].to_json().serialize(), String('"') + outcome_words[i] + '"')
        assert_true(Outcome.parse(outcome_words[i]).value() == outcomes[i])
        for j in range(len(outcomes)):
            assert_equal(outcomes[i] == outcomes[j], i == j)
            assert_equal(outcomes[i] != outcomes[j], i != j)
    assert_false(Bool(Outcome.parse("done")))
    var message = String()
    try:
        _ = Outcome.from_json(JsonValue.from_string("done"))
    except e:
        message = e.text.copy()
    assert_equal(message, "unknown variant `done`, expected `succeeded` or `failed`")
    try:
        _ = Outcome.from_json(JsonValue.from_u64(UInt64(1)))
    except e:
        message = e.text.copy()
    assert_equal(message, "invalid type: integer `1`, expected a string")
    try:
        _ = Health.from_json(JsonValue.null())
    except e:
        message = e.text.copy()
    assert_equal(message, "invalid type: null, expected a string")


def test_the_constants_of_the_heartbeat_are_the_contract_s() raises:
    # The path an updater posts to and the cap of what the coordinator reads.
    # Catches a path or a cap that drifted from the contract.
    assert_equal(String(HEARTBEAT_PATH), "/v1/heartbeat")
    assert_equal(MAX_HEARTBEAT_BYTES, 16384)


def test_a_heartbeat_with_every_field_is_written_in_struct_order_and_read_back() raises:
    # A heartbeat with every field set is written in the order of the Rust
    # struct's fields, and reads back equal, and so does the service entry it
    # holds. Catches a field written out of order, skipped, or lost on the way
    # back.
    var beat = _full()
    assert_equal(beat.write(), String(FULL))
    assert_true(Heartbeat.parse_json(beat.write()) == beat)
    assert_true(beat.copy() == beat)
    var service = beat.services.value()[0].copy()
    assert_true(ServiceBeat.from_json(parse_json_value(service.to_json().serialize())) == service)


def test_two_heartbeats_are_equal_when_every_field_is() raises:
    # Equality looks at every field: a copy is equal, and a copy changed in any
    # one field is not. Catches a field left out of the comparison.
    var full = _full()
    assert_true(full == _full())
    assert_false(full != _full())

    var other = _full()
    other.platform = Platform.LINUX_X86_64
    assert_true(other != full)
    other = _full()
    other.version = _v("9.9")
    assert_true(other != full)
    other = _full()
    other.health = Health.HEALTHY
    assert_true(other != full)
    other = _full()
    other.last_update = Optional[UpdateResult]()
    assert_true(other != full)
    other = _full()
    other.updating = Optional[Version](_v("1.7"))
    assert_true(other != full)
    other = _full()
    other.services = Optional[List[ServiceBeat]]()
    assert_true(other != full)
    other = _full()
    other.services.value()[0].name = "web"
    assert_true(other != full)
    other = _full()
    var extra = other.services.value()[0].copy()
    other.services.value().append(extra^)
    assert_true(other != full)
    other = _full()
    other.agent_features = List[String]()
    assert_true(other != full)
    other = _full()
    other.step = Optional[StepRun]()
    assert_true(other != full)
    other = _full()
    other.commit = Optional[CommitState]()
    assert_true(other != full)
    other = _full()
    other.step_secs.clear()
    assert_true(other != full)
    other = _full()
    other.promotion_pending = False
    assert_true(other != full)
    other = _full()
    other.deferred = Optional[DeferredReport]()
    assert_true(other != full)
    other = _full()
    other.agent = Optional[Agent]()
    assert_true(other != full)
    other = _full()
    other.sent_unix = Optional[UInt64](UInt64(1))
    assert_true(other != full)
    other = _full()
    other.cert_not_after_unix = Optional[UInt64]()
    assert_true(other != full)
    other = _full()
    other.last_renew_error = Optional[String]("up")
    assert_true(other != full)
    other = _full()
    other.record_try = Optional[UInt64]()
    assert_true(other != full)
    other = _full()
    other.local_halt = Optional[LocalHalt]()
    assert_true(other != full)
    other = _full()
    other.maintenance = Optional[String]()
    assert_true(other != full)


def test_a_service_entry_is_equal_when_every_fact_is() raises:
    # A service entry compares each of its facts. Catches a fact of an entry
    # left out of the comparison.
    var entry = _full().services.value()[0].copy()
    assert_true(entry == entry.copy())
    var other = entry.copy()
    other.name = "web"
    assert_true(other != entry)
    other = entry.copy()
    other.version = _v("9.9")
    assert_true(other != entry)
    other = entry.copy()
    other.health = Health.HEALTHY
    assert_true(other != entry)
    other = entry.copy()
    other.last_update = Optional[UpdateResult](UpdateResult(_v("1.0"), Outcome.FAILED))
    assert_true(other != entry)
    other = entry.copy()
    other.updating = Optional[Version](_v("1.0"))
    assert_true(other != entry)
    other = entry.copy()
    other.step = Optional[StepRun]()
    assert_true(other != entry)
    other = entry.copy()
    other.commit = Optional[CommitState]()
    assert_true(other != entry)
    other = entry.copy()
    other.step_secs.clear()
    assert_true(other != entry)
    other = entry.copy()
    other.promotion_pending = False
    assert_true(other != entry)
    other = entry.copy()
    other.deferred = Optional[DeferredReport]()
    assert_true(other != entry)
    other = entry.copy()
    other.record_try = Optional[UInt64](UInt64(1))
    assert_true(other != entry)
    other = entry.copy()
    other.local_halt = Optional[LocalHalt]()
    assert_true(other != entry)
    other = entry.copy()
    other.health_reason = Optional[String]()
    assert_true(other != entry)


def main() raises:
    test_a_heartbeat_is_written_and_read_in_one_spelling()
    test_a_heartbeat_with_an_unusable_field_is_refused()
    test_the_refusals_of_a_heartbeat_say_what_was_wrong()
    test_a_heartbeat_carries_its_services_and_only_when_it_has_them()
    test_a_heartbeat_with_a_bad_services_list_is_refused()
    test_a_heartbeat_with_services_is_read_by_the_struct_before_services()
    test_a_heartbeat_lists_at_most_the_most_services()
    test_a_bad_services_list_is_dropped_and_the_rest_is_kept()
    test_a_heartbeat_that_is_wrong_beyond_its_services_is_still_refused()
    test_a_drift_version_is_a_package_version()
    test_a_heartbeat_with_health_absent_is_read_and_written_back()
    test_health_absent_is_refused_by_the_frozen_v0_reader()
    test_health_and_outcome_are_spelled_in_snake_case()
    test_the_constants_of_the_heartbeat_are_the_contract_s()
    test_a_heartbeat_with_every_field_is_written_in_struct_order_and_read_back()
    test_two_heartbeats_are_equal_when_every_field_is()
    test_a_service_entry_is_equal_when_every_fact_is()
    print("test_heartbeat: PASS")
