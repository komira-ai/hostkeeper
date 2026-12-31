# =============================================================================
# test_beat_map.mojo -- what a gRPC heartbeat message is turned into: the JSON heartbeat the coordinator reads, and the typed
# heartbeat read from it.
# =============================================================================
#
# Ports the beat_map half of crates/hostkeeper-coordinator/src/grpc/tests/agent.rs, and the two reader tests that sit beside
# other files of that directory:
#
#   the_legacy_services_entry_is_the_top_level_unless_the_agent_announced_order_v1      -> the same name
#   what_the_message_leaves_out_the_json_leaves_out                                     -> the same name
#   each_platform_has_its_json_name_and_an_unknown_one_has_none                         -> the same name
#   a_service_entry_is_the_json_entry_of_its_facts                                      -> the same name
#   a_verdicts_detail_is_read_cut_to_the_coordinators_bound                             -> the same name
#   each_enum_value_has_its_json_word_and_an_unset_one_has_none                         -> the same name
#   the_top_level_entry_carries_its_facts_without_its_name                              -> the same name
#   the_host_clock_and_certificate_reach_the_reader                                     -> the same name
#   a_services_health_reason_reaches_the_reader     (grpc/tests/restart.rs)             -> the same name
#   a_services_local_halt_reaches_the_reader        (grpc/tests/local_halt.rs)          -> the same name
#
# The Rust `beat_map::json` returns the JSON bytes; this package's `beat_map` returns the typed `Heartbeat` read from them
# (ARCH section 3), and the module also exports `beat_json`, the bytes (a contract addition, see the notes of this file), which the
# JSON assertions below read. A JSON comparison is made on the parsed value with every object's keys sorted, as the Rust compares
# `serde_json::Value`s: the order in which the keys are written is not a rule of the route.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_bytes, parse_json_value

from hostkeeper_proto.agent import (
    AgentInfo,
    CommitState,
    DeferredReport,
    FailureClass,
    FailurePhase,
    Health,
    HeartbeatRequest,
    LocalHalt,
    Outcome,
    PinReport,
    Platform,
    ServiceBeat,
    StepDeferrals,
    StepRun,
    TrustedRootReason,
    UpdateResult,
    FullDiskAccess,
)
from hostkeeper_wire import read_heartbeat
from hostkeeper_wire.wire_report import CUT_MARK, MAX_DETAIL_BYTES

from hostkeeper_coordinator_api.beat_map import beat_json, beat_map
from hostkeeper_coordinator_api.grpc_status import GRPC_INVALID_ARGUMENT, GrpcStatus


# -- builders ----------------------------------------------------------------------------------


def _entry(name: String, version: String) -> ServiceBeat:
    """A service entry with a name and a version and nothing else."""
    return ServiceBeat(
        name.copy(),
        version.copy(),
        Health(Health.HEALTH_UNSPECIFIED),
        None,  # last_update
        None,  # updating
        None,  # step
        CommitState(CommitState.COMMIT_STATE_UNSPECIFIED),
        Dict[String, UInt64](),  # step_secs
        False,  # promotion_pending
        None,  # deferred
        None,  # pinned
        None,  # record_try
        None,  # installer
        None,  # drift
        None,  # local_halt
        None,  # health_reason
        None,  # health_body
        None,  # restarts
    )


def _agent(name: String, version: String) -> Optional[AgentInfo]:
    return Optional[AgentInfo](AgentInfo(name.copy(), version.copy()))


def _request(
    agent: Optional[AgentInfo], features: List[String], var services: List[ServiceBeat]
) -> HeartbeatRequest:
    """A heartbeat of a linux-arm64 daemon with `agent`, `features` and `services`, and nothing else."""
    return HeartbeatRequest(
        Platform(Platform.PLATFORM_LINUX_ARM64),
        agent.copy(),
        features.copy(),
        services^,
        None,  # sent_unix
        None,  # cert_not_after_unix
        None,  # last_renew_error
        None,  # trusted_root_age_secs
        TrustedRootReason(TrustedRootReason.TRUSTED_ROOT_REASON_UNSPECIFIED),
        List[String](),  # installers
        None,  # repositories
        None,  # facts_generation
        None,  # remote_login_probe
        None,  # operator_keys
        None,  # prerequisites
        None,  # ssh
        None,  # bmc
        None,  # maintenance
        FullDiskAccess(FullDiskAccess.FULL_DISK_ACCESS_UNSPECIFIED),
        None,  # serial_console
        None,  # health
    )


def _names(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(name)
    return out^


def _one(var item: ServiceBeat) -> List[ServiceBeat]:
    var out = List[ServiceBeat]()
    out.append(item^)
    return out^


def _update(target: String) -> UpdateResult:
    """A last update with a target and nothing else."""
    return UpdateResult(
        target.copy(),
        Outcome(Outcome.OUTCOME_UNSPECIFIED),
        FailurePhase(FailurePhase.FAILURE_PHASE_UNSPECIFIED),
        FailureClass(FailureClass.FAILURE_CLASS_UNSPECIFIED),
        String(),
        None,
        None,
        None,
        False,
        None,
        List[String](),
    )


# -- canonical JSON ----------------------------------------------------------------------------


def _canon(value: JsonValue) raises -> String:
    """The text of `value` with the members of every object in the order of their keys."""
    if value.is_object():
        var keys = List[String]()
        for i in range(value.num_members()):
            keys.append(value.key_at(i))
        for i in range(1, len(keys)):
            var j = i
            while j > 0 and keys[j - 1] > keys[j]:
                var held = keys[j - 1]
                keys[j - 1] = keys[j]
                keys[j] = held
                j -= 1
        var out = String("{")
        for i in range(len(keys)):
            if i > 0:
                out += ","
            out += JsonValue.from_string(keys[i]).serialize()
            out += ":"
            out += _canon(value.get(keys[i]))
        return out + "}"
    if value.is_array():
        var out = String("[")
        for i in range(value.array_len()):
            if i > 0:
                out += ","
            out += _canon(value.element_at(i))
        return out + "]"
    return value.serialize()


def _canon_text(text: String) raises -> String:
    return _canon(parse_json_value(text))


def _json_of(request: HeartbeatRequest, legacy: Optional[String]) raises -> String:
    """The JSON `beat_json` makes of `request`, canonical."""
    return _canon(parse_json_bytes(beat_json(request, legacy)))


def _no_legacy() -> Optional[String]:
    return Optional[String]()


def _kbf() -> Optional[String]:
    return Optional[String]("kbf")


def _service_json(var service: ServiceBeat) raises -> JsonValue:
    """The single entry of `service` among the entries of an agent heartbeat."""
    var request = _request(_agent("hostkeeper-daemon", "1.0"), List[String](), _one(service^))
    return parse_json_bytes(beat_json(request, _no_legacy())).get("services").element_at(0)


def _has(value: JsonValue, key: String) -> Bool:
    return value.has(key)


# -- the tests ---------------------------------------------------------------------------------


def test_the_legacy_services_entry_is_the_top_level_unless_the_agent_announced_order_v1() raises:
    """Proves: the legacy service's entry is the JSON top level (and leaves `services`) only when the coordinator has a legacy service, the agent did not announce `order-v1` and an entry has its name."""
    var unhealthy = _entry("other", "2.0")
    unhealthy.health = Health(Health.HEALTH_UNHEALTHY)
    var healthy_kbf = _entry("kbf", "1.0")
    healthy_kbf.health = Health(Health.HEALTH_HEALTHY)
    var listed = List[ServiceBeat]()
    listed.append(healthy_kbf.copy())
    listed.append(unhealthy.copy())
    var other = '{"name":"other","version":"2.0","health":"unhealthy"}'
    var kbf = '{"name":"kbf","version":"1.0","health":"healthy"}'

    var legacy_top = _request(Optional[AgentInfo](), List[String](), listed.copy())
    assert_equal(
        _json_of(legacy_top, _kbf()),
        _canon_text(
            '{"platform":"linux-arm64","version":"1.0","health":"healthy","services":[' + other + "]}"
        ),
    )

    var with_agent = _request(_agent("hostkeeper-daemon", "1.2"), _names("order-v1"), listed.copy())
    var agent_top = _canon_text(
        '{"platform":"linux-arm64","version":"1.2","health":"healthy","services":['
        + kbf
        + ","
        + other
        + '],"agent_features":["order-v1"],"agent":{"name":"hostkeeper-daemon","version":"1.2"}}'
    )
    assert_equal(_json_of(with_agent, _kbf()), agent_top)

    var without_legacy = _request(_agent("hostkeeper-daemon", "1.2"), _names("order-v1"), listed.copy())
    assert_equal(_json_of(without_legacy, _no_legacy()), agent_top)

    var no_such_entry = _request(_agent("hostkeeper-daemon", "1.2"), List[String](), _one(unhealthy^))
    assert_equal(
        _json_of(no_such_entry, _kbf()),
        _canon_text(
            '{"platform":"linux-arm64","version":"1.2","health":"healthy","services":['
            + other
            + '],"agent":{"name":"hostkeeper-daemon","version":"1.2"}}'
        ),
    )


def test_what_the_message_leaves_out_the_json_leaves_out() raises:
    """Proves: an agent with no name or no version has no `agent` key, no features is no `agent_features`, no services is an empty list sent all the same, and an agent top level with no agent has no version, which the reader refuses."""
    var none = _request(Optional[AgentInfo](), List[String](), List[ServiceBeat]())
    assert_equal(
        _json_of(none, _no_legacy()),
        _canon_text('{"platform":"linux-arm64","health":"healthy","services":[]}'),
    )
    var refused = False
    try:
        _ = read_heartbeat(beat_json(none, _no_legacy()), _no_legacy())
    except:
        refused = True
    assert_true(refused, "no version to read")

    var empty_name = _request(_agent("", "1.0"), List[String](), List[ServiceBeat]())
    assert_false(parse_json_bytes(beat_json(empty_name, _no_legacy())).has("agent"))
    var empty_version = _request(_agent("hostkeeper-daemon", ""), List[String](), List[ServiceBeat]())
    var sent = parse_json_bytes(beat_json(empty_version, _no_legacy()))
    assert_false(sent.has("agent"))
    assert_equal(sent.get("version").as_string(), "")

    var full = parse_json_bytes(
        beat_json(_request(_agent("hostkeeper-daemon", "1.0"), List[String](), List[ServiceBeat]()), _no_legacy())
    )
    assert_equal(_canon(full.get("agent")), _canon_text('{"name":"hostkeeper-daemon","version":"1.0"}'))
    assert_false(full.has("agent_features"))
    assert_false(full.has("maintenance"))


def test_each_platform_has_its_json_name_and_an_unknown_one_has_none() raises:
    """Proves: each platform has its JSON name, and an unset platform or one the proto does not know is left out (the reader then refuses the heartbeat)."""
    var named = List[Tuple[Int, String]]()
    named.append((Platform.PLATFORM_LINUX_X86_64, String("linux-x86_64")))
    named.append((Platform.PLATFORM_LINUX_ARM64, String("linux-arm64")))
    named.append((Platform.PLATFORM_DARWIN_ARM64, String("darwin-arm64")))
    for i in range(len(named)):
        var message = _request(Optional[AgentInfo](), List[String](), List[ServiceBeat]())
        message.platform = Platform(named[i][0])
        var sent = parse_json_bytes(beat_json(message, _no_legacy()))
        assert_equal(sent.get("platform").as_string(), named[i][1])
    var unknown = List[Int]()
    unknown.append(Platform.PLATFORM_UNSPECIFIED)
    unknown.append(99)
    for i in range(len(unknown)):
        var message = _request(Optional[AgentInfo](), List[String](), List[ServiceBeat]())
        message.platform = Platform(unknown[i])
        assert_false(parse_json_bytes(beat_json(message, _no_legacy())).has("platform"))


def test_a_service_entry_is_the_json_entry_of_its_facts() raises:
    """Proves: an entry with a name and a version is those two keys, an entry with every fact is every key the JSON route has for it (the facts with no JSON key are left out), and the JSON reader reads every fact back."""
    assert_equal(
        _canon(_service_json(_entry("svc", "1.0"))), _canon_text('{"name":"svc","version":"1.0"}')
    )
    var update = UpdateResult(
        String("3.1"),
        Outcome(Outcome.OUTCOME_FAILED),
        FailurePhase(FailurePhase.FAILURE_PHASE_AFTER_COMMIT),
        FailureClass(FailureClass.FAILURE_CLASS_ENVIRONMENT),
        String("disk_tainted"),
        Optional[UInt64](5),
        Optional[UInt64](2),
        Optional[String]("update-0123456789abcdef0123456789abcdef"),
        True,
        Optional[String]("detail"),
        _names("line"),
    )
    var full = _entry("svc", "3.1")
    full.health = Health(Health.HEALTH_ABSENT)
    full.last_update = Optional[UpdateResult](update^)
    full.updating = Optional[String]("3.2")
    full.step = Optional[StepRun](
        StepRun(
            String("verify"),
            UInt32(2),
            Optional[StepDeferrals](
                StepDeferrals(
                    UInt32(1),
                    Optional[String]("provider_busy"),
                    Optional[String]("read of /Volumes/build: Operation not permitted"),
                    Optional[UInt64](1790000000),
                )
            ),
        )
    )
    full.commit = CommitState(CommitState.COMMIT_STATE_COMMITTED)
    full.step_secs["cutover"] = 41
    full.promotion_pending = True
    full.deferred = Optional[DeferredReport](DeferredReport(String("3.0"), String("drain_bound"), UInt64(300)))
    full.pinned = Optional[PinReport](PinReport(Optional[String]("abc")))
    full.record_try = Optional[UInt64](2)
    var want = _canon_text(
        '{"name":"svc","version":"3.1","health":"absent",'
        '"last_update":{"target":"3.1","outcome":"failed","phase":"after_commit","class":"environment",'
        '"reason":"disk_tainted","order_id":"update-0123456789abcdef0123456789abcdef","order_try":2,'
        '"detail":"detail","log_tail":["line"]},'
        '"updating":"3.2",'
        '"step":{"name":"verify","attempt":2,"deferrals":{"count":1,"reason":"provider_busy",'
        '"detail":"read of /Volumes/build: Operation not permitted","since_unix":1790000000}},'
        '"commit":"committed","step_secs":{"cutover":41},"promotion_pending":true,'
        '"deferred":{"target":"3.0","reason":"drain_bound","retry_after_secs":300},"record_try":2}'
    )
    assert_equal(_canon(_service_json(full.copy())), want)

    # The JSON reader takes every fact as it is written.
    var message = _request(_agent("hostkeeper-daemon", "1.0"), _names("order-v1"), _one(full^))
    var read = read_heartbeat(beat_json(message, _no_legacy()), _no_legacy())
    assert_false(Bool(read.services_dropped))
    assert_false(Bool(read.extras_dropped))
    assert_equal(len(read.beat.agent_features), 1)
    assert_equal(read.beat.agent_features[0], "order-v1")
    var listed = read.beat.services.value().copy()
    assert_equal(len(listed), 1)
    assert_equal(listed[0].name, "svc")
    var last = listed[0].last_update.value().copy()
    assert_equal(last.order_try.value(), UInt64(2))
    assert_equal(last.detail.value(), "detail")
    assert_equal(len(last.log_tail), 1)
    assert_equal(last.log_tail[0], "line")
    assert_equal(listed[0].record_try.value(), UInt64(2))
    var deferrals = listed[0].step.value().deferrals.value().copy()
    assert_equal(deferrals.count, UInt32(1))
    assert_equal(deferrals.reason.value().as_str(), "provider_busy")
    assert_equal(deferrals.detail.value(), "read of /Volumes/build: Operation not permitted")
    assert_equal(deferrals.since_unix.value(), UInt64(1790000000))


def test_a_verdicts_detail_is_read_cut_to_the_coordinators_bound() raises:
    """Proves: a 512-byte detail of a verdict is read cut to `MAX_DETAIL_BYTES` at a character boundary ending in the cut mark, its reason is kept, and a verdict with no detail is read with none."""
    var room = MAX_DETAIL_BYTES - len(String(CUT_MARK).as_bytes())
    var long = String()
    for _ in range(room - 1):
        long += "x"
    long += "é"
    for _ in range(512 - room - 1):
        long += "y"
    assert_equal(len(long.as_bytes()), 512)

    var with_detail = _entry("svc", "1.0")
    with_detail.health = Health(Health.HEALTH_UNHEALTHY)
    var verdict = _update("1.0")
    verdict.outcome = Outcome(Outcome.OUTCOME_FAILED)
    verdict.phase = FailurePhase(FailurePhase.FAILURE_PHASE_HALT)
    verdict.reason = String("state_invalid")
    verdict.detail = Optional[String](long)
    with_detail.last_update = Optional[UpdateResult](verdict.copy())
    var read = read_heartbeat(
        beat_json(_request(_agent("hostkeeper-daemon", "1.0"), _names("order-v1"), _one(with_detail^)), _no_legacy()),
        _no_legacy(),
    )
    assert_false(Bool(read.services_dropped))
    var last = read.beat.services.value()[0].last_update.value().copy()
    var cut = String()
    for _ in range(room - 1):
        cut += "x"
    assert_equal(last.detail.value(), cut + String(CUT_MARK))
    assert_equal(last.reason.value().as_str(), "state_invalid")

    var without = _entry("svc", "1.0")
    without.health = Health(Health.HEALTH_UNHEALTHY)
    verdict.detail = Optional[String]()
    without.last_update = Optional[UpdateResult](verdict^)
    var plain = read_heartbeat(
        beat_json(_request(_agent("hostkeeper-daemon", "1.0"), _names("order-v1"), _one(without^)), _no_legacy()),
        _no_legacy(),
    )
    assert_false(Bool(plain.beat.services.value()[0].last_update.value().detail))


def test_each_enum_value_has_its_json_word_and_an_unset_one_has_none() raises:
    """Proves: every health, commit state, outcome, failure phase and failure class reaches its JSON word, an unset one or one the proto does not know leaves its key out, and the coordinator's own `silent` health names none."""
    var healths = List[Tuple[Int, String]]()
    healths.append((Health.HEALTH_HEALTHY, String("healthy")))
    healths.append((Health.HEALTH_UNHEALTHY, String("unhealthy")))
    healths.append((Health.HEALTH_ABSENT, String("absent")))
    for i in range(len(healths)):
        var one = _entry("svc", "1.0")
        one.health = Health(healths[i][0])
        assert_equal(_service_json(one^).get("health").as_string(), healths[i][1])
    var commits = List[Tuple[Int, String]]()
    commits.append((CommitState.COMMIT_STATE_UNCOMMITTED, String("uncommitted")))
    commits.append((CommitState.COMMIT_STATE_COMMITTED, String("committed")))
    for i in range(len(commits)):
        var one = _entry("svc", "1.0")
        one.commit = CommitState(commits[i][0])
        assert_equal(_service_json(one^).get("commit").as_string(), commits[i][1])
    var unset = List[Int]()
    unset.append(0)
    unset.append(99)
    for i in range(len(unset)):
        var one = _entry("svc", "1.0")
        one.health = Health(unset[i])
        one.commit = CommitState(unset[i])
        var sent = _service_json(one^)
        assert_false(sent.has("health"))
        assert_false(sent.has("commit"))
    var silent = _entry("svc", "1.0")
    silent.health = Health(Health.HEALTH_SILENT)
    assert_false(_service_json(silent^).has("health"))

    var outcomes = List[Tuple[Int, String]]()
    outcomes.append((Outcome.OUTCOME_SUCCEEDED, String("succeeded")))
    outcomes.append((Outcome.OUTCOME_FAILED, String("failed")))
    for i in range(len(outcomes)):
        var result = _update("1.0")
        result.outcome = Outcome(outcomes[i][0])
        var one = _entry("svc", "1.0")
        one.last_update = Optional[UpdateResult](result^)
        assert_equal(_service_json(one^).get("last_update").get("outcome").as_string(), outcomes[i][1])
    var phases = List[Tuple[Int, String]]()
    phases.append((FailurePhase.FAILURE_PHASE_BEFORE_COMMIT, String("before_commit")))
    phases.append((FailurePhase.FAILURE_PHASE_GATE_RELEASE, String("gate_release")))
    phases.append((FailurePhase.FAILURE_PHASE_GATE_ENVIRONMENT, String("gate_environment")))
    phases.append((FailurePhase.FAILURE_PHASE_AFTER_COMMIT, String("after_commit")))
    phases.append((FailurePhase.FAILURE_PHASE_HALT, String("halt")))
    for i in range(len(phases)):
        var result = _update("")
        result.phase = FailurePhase(phases[i][0])
        var one = _entry("svc", "1.0")
        one.last_update = Optional[UpdateResult](result^)
        assert_equal(_service_json(one^).get("last_update").get("phase").as_string(), phases[i][1])
    var classes = List[Tuple[Int, String]]()
    classes.append((FailureClass.FAILURE_CLASS_RELEASE, String("release")))
    classes.append((FailureClass.FAILURE_CLASS_ENVIRONMENT, String("environment")))
    for i in range(len(classes)):
        var result = _update("")
        result.class_ = FailureClass(classes[i][0])
        var one = _entry("svc", "1.0")
        one.last_update = Optional[UpdateResult](result^)
        assert_equal(_service_json(one^).get("last_update").get("class").as_string(), classes[i][1])
    for i in range(len(unset)):
        var result = _update("1.0")
        result.outcome = Outcome(unset[i])
        result.phase = FailurePhase(unset[i])
        result.class_ = FailureClass(unset[i])
        var one = _entry("svc", "1.0")
        one.last_update = Optional[UpdateResult](result^)
        assert_equal(_canon(_service_json(one^).get("last_update")), _canon_text('{"target":"1.0"}'))


def test_the_top_level_entry_carries_its_facts_without_its_name() raises:
    """Proves: the entry named by the legacy service is the top level with its updating target and deferral, and no name."""
    var kbf = _entry("kbf", "1.0")
    kbf.health = Health(Health.HEALTH_HEALTHY)
    kbf.updating = Optional[String]("2.0")
    kbf.deferred = Optional[DeferredReport](DeferredReport(String("2.0"), String("drain_bound"), UInt64(60)))
    var message = _request(Optional[AgentInfo](), List[String](), _one(kbf^))
    assert_equal(
        _json_of(message, _kbf()),
        _canon_text(
            '{"platform":"linux-arm64","version":"1.0","health":"healthy","updating":"2.0",'
            '"deferred":{"target":"2.0","reason":"drain_bound","retry_after_secs":60},"services":[]}'
        ),
    )


def test_the_host_clock_and_certificate_reach_the_reader() raises:
    """Proves: the host's clock, its certificate's end and its last renewal error are top-level keys the reader reads back, and an unset one is no key."""
    var message = _request(_agent("hostkeeper", "1.0"), _names("order-v1"), List[ServiceBeat]())
    message.sent_unix = Optional[UInt64](2000000123)
    message.cert_not_after_unix = Optional[UInt64](2000600000)
    message.last_renew_error = Optional[String]("renewal refused: host_excluded")
    var sent = parse_json_bytes(beat_json(message, _no_legacy()))
    assert_equal(sent.get("sent_unix").as_uint64(), UInt64(2000000123))
    assert_equal(sent.get("cert_not_after_unix").as_uint64(), UInt64(2000600000))
    assert_equal(sent.get("last_renew_error").as_string(), "renewal refused: host_excluded")
    var read = read_heartbeat(beat_json(message, _no_legacy()), _no_legacy())
    assert_equal(read.beat.sent_unix.value(), UInt64(2000000123))
    assert_equal(read.beat.cert_not_after_unix.value(), UInt64(2000600000))
    assert_equal(read.beat.last_renew_error.value(), "renewal refused: host_excluded")

    var bare = parse_json_bytes(
        beat_json(_request(_agent("hostkeeper", "1.0"), List[String](), List[ServiceBeat]()), _no_legacy())
    )
    assert_false(bare.has("sent_unix"))
    assert_false(bare.has("cert_not_after_unix"))
    assert_false(bare.has("last_renew_error"))


def test_a_services_health_reason_reaches_the_reader() raises:
    """Proves: an entry's health reason is the JSON entry's `health_reason`, an entry with none has no key, and the reader reads it back into the service's beat."""
    var unready = _entry("svc", "1.0")
    unready.health = Health(Health.HEALTH_UNHEALTHY)
    unready.health_reason = Optional[String]("status_non_2xx")
    assert_equal(_service_json(unready.copy()).get("health_reason").as_string(), "status_non_2xx")
    var bare = _entry("svc", "1.0")
    bare.health = Health(Health.HEALTH_UNHEALTHY)
    assert_false(_service_json(bare^).has("health_reason"))
    unready.health_reason = Optional[String]("unreachable")
    var message = _request(_agent("hostkeeper-daemon", "1.0"), _names("order-v1"), _one(unready^))
    var read = read_heartbeat(beat_json(message, _no_legacy()), _no_legacy())
    assert_equal(read.beat.services.value()[0].health_reason.value(), "unreachable")


def test_a_services_local_halt_reaches_the_reader() raises:
    """Proves: an entry's local halt is the JSON entry's `local_halt` with its reason, generation and age as sent (an absent reason or age is null), the reader reads it back, and an entry without one has no key."""
    var held = _entry("svc", "1.0")
    held.health = Health(Health.HEALTH_HEALTHY)
    held.local_halt = Optional[LocalHalt](
        LocalHalt(Optional[String]("disk_tainted"), UInt64(15), Optional[UInt64](604800))
    )
    assert_equal(
        _canon(_service_json(held.copy()).get("local_halt")),
        _canon_text('{"reason":"disk_tainted","generation":15,"age_secs":604800}'),
    )
    held.local_halt = Optional[LocalHalt](LocalHalt(Optional[String](), UInt64(15), Optional[UInt64]()))
    assert_equal(
        _canon(_service_json(held.copy()).get("local_halt")),
        _canon_text('{"reason":null,"generation":15,"age_secs":null}'),
    )
    held.local_halt = Optional[LocalHalt]()
    assert_false(_service_json(held.copy()).has("local_halt"))

    held.local_halt = Optional[LocalHalt](
        LocalHalt(Optional[String]("disk_tainted"), UInt64(15), Optional[UInt64](9))
    )
    var message = _request(_agent("hostkeeper-daemon", "1.0"), _names("order-v1"), _one(held^))
    var read = read_heartbeat(beat_json(message, _no_legacy()), _no_legacy())
    var halt = read.beat.services.value()[0].local_halt.value().copy()
    assert_equal(halt.reason.value().as_str(), "disk_tainted")
    assert_equal(halt.generation, UInt64(15))
    assert_equal(halt.age_secs.value(), UInt64(9))


def test_beat_map_is_the_typed_heartbeat_the_json_reads_as() raises:
    """Proves: `beat_map` returns the heartbeat the reader makes of the JSON of the same message (platform, agent features, services, clock), for an agent top level and for a legacy top level."""
    var running = _entry("kbf", "1.0")
    running.health = Health(Health.HEALTH_HEALTHY)
    var message = _request(_agent("hostkeeper-daemon", "1.2"), _names("order-v1"), _one(running.copy()))
    message.sent_unix = Optional[UInt64](77)
    var typed = beat_map(message, _no_legacy())
    var read = read_heartbeat(beat_json(message, _no_legacy()), _no_legacy()).beat.copy()
    assert_equal(typed.version.as_str(), read.version.as_str())
    assert_equal(typed.version.as_str(), "1.2")
    assert_equal(len(typed.services.value()), 1)
    assert_equal(typed.services.value()[0].name, "kbf")
    assert_equal(typed.agent_features[0], "order-v1")
    assert_equal(typed.sent_unix.value(), UInt64(77))

    var legacy = beat_map(_request(Optional[AgentInfo](), List[String](), _one(running^)), _kbf())
    assert_equal(legacy.version.as_str(), "1.0")
    assert_equal(len(legacy.services.value()), 0)


def test_a_message_the_reader_refuses_is_invalid_heartbeat() raises:
    """Proves: a message with no platform, and a message whose service list the reader drops from an agent with no top level to fall back on, raise INVALID_ARGUMENT `invalid_heartbeat`."""
    var no_platform = _request(Optional[AgentInfo](), List[String](), List[ServiceBeat]())
    no_platform.platform = Platform(Platform.PLATFORM_UNSPECIFIED)
    var refused = False
    try:
        _ = beat_map(no_platform, _no_legacy())
    except e:
        refused = True
        assert_equal(e.code, GRPC_INVALID_ARGUMENT)
        assert_equal(e.message, "invalid_heartbeat")
    assert_true(refused)

    var bad_service = _request(
        _agent("hostkeeper-daemon", "1.0"), _names("order-v1"), _one(_entry("Not A Name", "1.0"))
    )
    var refused_list = False
    try:
        _ = beat_map(bad_service, _no_legacy())
    except e:
        refused_list = True
        assert_equal(e.code, GRPC_INVALID_ARGUMENT)
        assert_equal(e.message, "invalid_heartbeat")
    assert_true(refused_list)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
