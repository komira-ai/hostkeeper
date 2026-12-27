# =============================================================================
# test_recorded_decide.mojo -- the recorded sequences of the Rust coordinator's fixtures, replayed through
# the decision of this package.
# =============================================================================
#
# crates/hostkeeper-coordinator/tests/fixtures/recorded/sequences holds what kbf's update coordinator answered, step by
# step, as the Rust coordinator's own tests replay them (tests/replay.rs). This test replays the same files with no
# HTTP, no certificate and no store: each heartbeat step is read by `read_heartbeat` (hostkeeper_wire), recorded in a
# `Fleet` as the coordinator records it (the legacy service's top level and each service the beat lists, and the
# host's node), and decided by `decide_in` for every service the rollout file names; the reply it makes is compared
# with the `reply` of the step's `expect_body`. A `desired` step that the coordinator accepted sets the desired state of
# its service, read as the coordinator reads the body; a `restart` step starts a new fleet at that time and keeps the
# desired states; every other step (status, convergence, operator, a step the coordinator refused) is not a decision.
#
# What the recorded sequences prove, and what they do not: a version set over the JSON route carries no package digest
# and no release index, so no release is kept for it, no host is picked an entry, and the decision orders nothing. Every
# answer the sequences record says `nothing`, so the replay holds the `nothing` side of `decide_in` and the rule that
# holds each host back; the ordering, the stages, the bake, the canary and the slots are held by the tests of the
# decision itself. A recorded `update` (there is none) fails the replay loudly, so a fixture that records one has to
# bring the picks it needs.
#
# The files are the test's `test_data`: the sequences as recorded/sequences/, and the two entries of the rollout file
# (kbf's and tierstore's, which together are recorded/services.toml, the rollout file of a sequence that names none).
# =============================================================================

from std.os import listdir
from std.pathlib import Path
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

from hostkeeper_wire import (
    Answer,
    Health,
    Heartbeat,
    HostId,
    ORDER_FEATURE,
    ServiceBeat,
    ServiceReply,
    Version,
    read_heartbeat,
)

from hostkeeper_decide.assignment import Placement, by_rollout
from hostkeeper_decide.consts import HEARTBEAT_V2, INSTALL_FEATURE, QUIET_START
from hostkeeper_decide.decide import decide_in, decide_why
from hostkeeper_decide.decide_types import Decision, Gate, Skip, reply_of
from hostkeeper_decide.desired import Desired, RoleLimits
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Node
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import ServiceDef, Services

comptime SEQUENCES = "recorded/sequences/"
"""The recorded sequences, one JSON file each."""
comptime RECORDED = "recorded/"
"""The rollout files of kbf's and tierstore's entries."""
comptime LEGACY_SERVICE = "kbf"
"""The `legacy_service` of recorded/flags.json: the flags kbf's farm ran with."""
comptime STARTED_AT: Int = 1000
"""The second the replayed coordinator starts at (tests/support/rig.rs `STARTED_AT`)."""

comptime COUNTED: Int = 0
"""A beat of a service is recorded as one of the service's hosts (`Standing::Counted`)."""
comptime DROPPED: Int = 1
"""A beat of a service is kept only as what the host occupies (`Standing::Dropped`)."""
comptime IGNORED: Int = 2
"""A beat of a service is not recorded (`Standing::Ignored`)."""

comptime SEQUENCE_04 = "04-golden-frontends-last.json"
comptime SEQUENCE_02 = "02-farm-restart.json"
comptime SEQUENCE_13 = "13-kbf-status-and-convergence-bytes.json"


def _bytes(text: String) -> List[UInt8]:
    """The bytes of `text`, as the body of a request."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _read_file(path: String) raises -> String:
    return Path(path).read_text()


def _names_in(directory: String) raises -> List[String]:
    """The names of the files of `directory`, sorted."""
    var names = List[String]()
    var listed = listdir(directory)
    for i in range(len(listed)):
        names.append(String(listed[i]))
    for i in range(1, len(names)):
        var j = i
        while j > 0 and names[j] < names[j - 1]:
            var held = names[j].copy()
            names[j] = names[j - 1].copy()
            names[j - 1] = held^
            j -= 1
    return names^


def _heartbeat_is_read(body: String) -> Bool:
    """Whether `read_heartbeat` takes `body`, with the legacy service of the recorded farm."""
    try:
        _ = read_heartbeat(_bytes(body), Optional[String](String(LEGACY_SERVICE)))
    except:
        return False
    return True


def _services_text(document: JsonValue) raises -> String:
    """The rollout file a sequence is replayed with, as `Sequence::spec` builds it: the fixture and the text, joined by
    a newline, or either alone, or kbf's entry followed by tierstore's when it names neither."""
    var has_fixture = document.has("services_fixture")
    var has_text = document.has("services_text")
    if not has_fixture and not has_text:
        return (
            _read_file(String(RECORDED) + "kbf.services.toml")
            + "\n"
            + _read_file(String(RECORDED) + "tierstore.services.toml")
        )
    var fixture = String()
    if has_fixture:
        fixture = _read_file(String(RECORDED) + document.get("services_fixture").as_string())
    if not has_text:
        return fixture^
    var text = document.get("services_text").as_string()
    if not has_fixture:
        return text^
    return fixture + "\n" + text


def _apply_limits(object: JsonValue, mut limits: RoleLimits) raises:
    """Names each limit of `object`, a JSON object of role to count, in `limits`."""
    for i in range(object.num_members()):
        limits.set(object.key_at(i), Int(object.value_at(i).as_int64()))


def _desired_of(body: JsonValue) raises -> Desired:
    """The desired state a `POST /v1/desired` body sets: its version, the default `max_updating` with the roles it
    names, and the `min_up` it names (none when it names none)."""
    var max_updating = RoleLimits.max_updating_default()
    if body.has("max_updating"):
        _apply_limits(body.get("max_updating"), max_updating)
    var min_up = RoleLimits()
    if body.has("min_up"):
        _apply_limits(body.get("min_up"), min_up)
    return Desired(Version.parse(body.get("version").as_string()), max_updating^, min_up^)


def _service_of(body: JsonValue) raises -> String:
    """The service a `POST /v1/desired` body is for: the one it names, else the legacy service."""
    if body.has("service"):
        return body.get("service").as_string()
    return String(LEGACY_SERVICE)


def _same_set(echo: JsonValue, roles: List[String], label: String) raises:
    """The members of the object `echo` are exactly `roles`."""
    assert_equal(echo.num_members(), len(roles), label + ": the number of roles echoed")
    for i in range(len(roles)):
        assert_true(echo.has(roles[i]), label + ": the role " + roles[i] + " is echoed")


def _echo_agrees(echo: JsonValue, want: Desired, label: String) raises:
    """The state the coordinator echoed is the one read from the body: the version; every role of `max_updating`, the
    four of the format and any other named, at the limit the state gives it; and every role of `min_up`, the two the
    format writes whatever the body names and any other named, at the limit the state gives it."""
    assert_equal(echo.get("version").as_string(), want.version.as_str(), label + ": the version")
    var max_echo = echo.get("max_updating")
    var max_roles = want.max_updating.roles()
    _same_set(max_echo, max_roles, label + " max_updating")
    for i in range(len(max_roles)):
        assert_equal(
            Int(max_echo.get(max_roles[i]).as_int64()),
            want.max_updating.max_updating_of(max_roles[i]),
            label + ": max_updating of " + max_roles[i],
        )
    var min_echo = echo.get("min_up")
    var min_roles = List[String]()
    min_roles.append("storage")
    min_roles.append("frontend")
    var named = want.min_up.roles()
    for i in range(len(named)):
        if named[i] != "storage" and named[i] != "frontend":
            min_roles.append(named[i].copy())
    _same_set(min_echo, min_roles, label + " min_up")
    for i in range(len(min_roles)):
        assert_equal(
            Int(min_echo.get(min_roles[i]).as_int64()),
            want.min_up.min_up_of(min_roles[i]),
            label + ": min_up of " + min_roles[i],
        )


def _standing(def_: ServiceDef, host: HostId, role: String, node: Node) -> Int:
    """What a beat of the host does to the service `def_`, as `membership::standing` says it for a coordinator with no
    operator state: selected by the rollout file's role or selector, and announced (or, with a selector, the agent
    lists every service and takes installs), the host is counted; a selector's service drops the host it does not
    select or cannot list; a service with no selector keeps what it heard."""
    var placement = Placement(host.as_str(), role, Optional[SMap[String]]())
    var announced = node.announced.get(def_.name)
    var v2 = node.has_feature(String(HEARTBEAT_V2))
    var has_selector = Bool(def_.selector)
    var selected = by_rollout(def_, placement) and (
        has_selector or Bool(announced) or (v2 and node.has_feature(String(INSTALL_FEATURE)))
    )
    if not selected:
        if has_selector:
            return DROPPED
        return IGNORED
    if announced and announced.value() == Health.ABSENT:
        return COUNTED
    if has_selector and not v2:
        return DROPPED
    if announced:
        return COUNTED
    if has_selector:
        return DROPPED
    return IGNORED


def _ingest(
    mut fleet: Fleet,
    services: Services,
    legacy: Optional[String],
    host: HostId,
    role: String,
    beat: Heartbeat,
    now: Int,
):
    """Records the heartbeat `beat` of the host `host` as the coordinator's heartbeat does (`Coordinator::fold`): the top
    level as the legacy service's, each service the beat lists as that service's, and the host's node, which
    announces the legacy service and every service listed."""
    var listed = List[ServiceBeat]()
    if beat.services:
        listed = beat.services.value().copy()
    var node = Node(role.copy(), beat.platform, now)
    node.features = beat.agent_features.copy()
    node.agent = beat.agent.copy()
    if legacy:
        node.announced.put(legacy.value(), beat.health)
    for i in range(len(listed)):
        node.announced.put(listed[i].name, listed[i].health)
    if legacy:
        var name = legacy.value().copy()
        var top = services.get(name)
        if top and _standing(top.value(), host, role, node) == DROPPED:
            fleet.record_outside_in(name, host.copy(), role, beat.copy(), now)
        elif not top or _standing(top.value(), host, role, node) == COUNTED:
            fleet.record_named_in(name, host.copy(), role, beat.copy(), now)
    for i in range(len(listed)):
        var def_ = services.get(listed[i].name)
        if not def_:
            continue
        var standing = _standing(def_.value(), host, role, node)
        if standing == COUNTED:
            fleet.record_named_in(listed[i].name, host.copy(), role, listed[i].as_heartbeat(beat.platform), now)
        elif standing == DROPPED or (
            not Bool(fleet.get_in(listed[i].name, host)) and Bool(fleet.occupant(listed[i].name, host))
        ):
            fleet.record_outside_in(listed[i].name, host.copy(), role, listed[i].as_heartbeat(beat.platform), now)
    fleet.note_node(host.copy(), node^)


def _names_decided(services: Services, legacy: Optional[String], beat: Heartbeat) -> List[String]:
    """The services the heartbeat is decided for, in the order the coordinator tries them: the legacy service, each
    service the beat lists, then every other service of the rollout file."""
    var names = List[String]()
    if legacy:
        names.append(legacy.value().copy())
    if beat.services:
        ref listed = beat.services.value()
        for i in range(len(listed)):
            names.append(listed[i].name.copy())
    var all = services.names()
    for i in range(len(all)):
        var present = False
        for j in range(len(names)):
            if names[j] == all[i]:
                present = True
        if not present:
            names.append(all[i].copy())
    return names^


@fieldwise_init
struct Seen(Copyable, Movable):
    """What the decision said of one host and one service at one heartbeat step."""

    var file: String
    var step: Int
    var host: String
    var service: String
    var decision: Decision


struct Tally(Movable):
    """What the replay held, summed over every file."""

    var files: Int
    var compared: Int
    var refused: Int
    var desired: Int
    var restarts: Int
    var expected_updates: Int
    var decided_updates: Int
    var seen: List[Seen]

    def __init__(out self):
        self.files = 0
        self.compared = 0
        self.refused = 0
        self.desired = 0
        self.restarts = 0
        self.expected_updates = 0
        self.decided_updates = 0
        self.seen = List[Seen]()


def _heartbeat_step(
    file: String,
    index: Int,
    step: JsonValue,
    now: Int,
    services: Services,
    wants: SMap[Desired],
    mut fleet: Fleet,
    mut tally: Tally,
) raises:
    """A heartbeat step: refused when the coordinator refused it (400), else recorded and decided, and the reply the
    decision makes compared with the recorded one."""
    var label = file + " step " + String(index)
    var body = step.get("body").as_string()
    var status = Int(step.get("expect_status").as_int64())
    if status == 400:
        assert_false(_heartbeat_is_read(body), label + ": a heartbeat the coordinator refused is read")
        tally.refused += 1
        return
    assert_equal(status, 200, label + ": a heartbeat step with a status of neither 200 nor 400")
    var read = read_heartbeat(_bytes(body), Optional[String](String(LEGACY_SERVICE)))
    var beat = read.beat.copy()
    var host = HostId.parse(step.get("host").as_string())
    var role = step.get("role").as_string()
    var legacy = Optional[String](String(LEGACY_SERVICE))
    for i in range(len(beat.agent_features)):
        if beat.agent_features[i] == String(ORDER_FEATURE):
            legacy = Optional[String]()
    _ingest(fleet, services, legacy, host, role, beat, now)
    var reply = ServiceReply.nothing()
    var names = _names_decided(services, legacy, beat)
    for i in range(len(names)):
        var told = decide_in(services, wants, names[i], fleet, host, now)
        var why = decide_why(services, wants, names[i], fleet, host, now)
        assert_equal(reply_of(why).is_update(), told.is_update(), label + ": decide_in is decide_why's reply")
        if why.is_order():
            tally.decided_updates += 1
        if told.is_update() and not reply.is_update():
            var service = Optional[String](names[i].copy())
            if legacy and legacy.value() == names[i]:
                service = Optional[String]()
            reply = ServiceReply.update(service, told.version().value())
        tally.seen.append(Seen(file.copy(), index, host.as_str(), names[i].copy(), why^))
    var answer = Answer.parse_json(step.get("expect_body").as_string())
    if answer.reply.is_update():
        tally.expected_updates += 1
    assert_equal(reply.write(), answer.reply.write(), label + ": the reply of the decision")
    tally.compared += 1


def _replay_file(file: String, mut tally: Tally) raises:
    """Replays the sequence `file` on a fresh fleet started at `STARTED_AT`."""
    var document = parse_json_value(_read_file(String(SEQUENCES) + file))
    var services = Services.parse(_services_text(document))
    var wants = SMap[Desired]()
    var fleet = Fleet(STARTED_AT, QUIET_START)
    var steps = document.get("steps")
    for i in range(steps.array_len()):
        var step = steps.element_at(i)
        var call = step.get("call").as_string()
        var now = Int(step.get("at_secs").as_int64())
        if call == "restart":
            fleet = Fleet(now, QUIET_START)
            tally.restarts += 1
        elif call == "desired":
            if Int(step.get("expect_status").as_int64()) == 200:
                var label = file + " step " + String(i)
                var body = parse_json_value(step.get("body").as_string())
                var service = _service_of(body)
                assert_true(services.has(service), label + ": a desired state of " + service + ", no service")
                var want = _desired_of(body)
                _echo_agrees(parse_json_value(step.get("expect_body").as_string()), want, label)
                wants.put(service, want^)
                tally.desired += 1
        elif call == "heartbeat":
            _heartbeat_step(file, i, step, now, services, wants, fleet, tally)


def _replay_all() raises -> Tally:
    """Replays every recorded sequence."""
    var tally = Tally()
    var files = _names_in(SEQUENCES)
    for i in range(len(files)):
        _replay_file(files[i], tally)
        tally.files += 1
    return tally^


def _decision_at(tally: Tally, file: String, step: Int, service: String) raises -> Decision:
    """What the decision said at the heartbeat step `step` of `file` about `service`."""
    for i in range(len(tally.seen)):
        ref one = tally.seen[i]
        if one.file == file and one.step == step and one.service == service:
            return one.decision.copy()
    raise Error(file + " step " + String(step) + ": no decision of " + service)


def test_every_recorded_heartbeat_is_answered_as_the_coordinator_answered() raises:
    # Proves: each of the 172 heartbeats the coordinator answered (200) in the 30 recorded sequences, read by
    # read_heartbeat, recorded in a fleet and decided by decide_in for every service of the sequence's rollout file,
    # gets the reply of its recorded expect_body; the one heartbeat it refused (400) is refused by read_heartbeat too.
    # Catches a decision that orders a host the coordinator left alone, or a fleet recording that leaves a decision
    # reading the wrong host, and a staged directory that lost files (the guards below).
    var tally = _replay_all()
    assert_true(tally.files >= 30, String(tally.files) + " sequences")
    assert_true(tally.compared > 0, "no heartbeat was compared")
    assert_true(tally.compared >= 170, String(tally.compared) + " heartbeats compared")
    assert_true(tally.refused >= 1, String(tally.refused) + " heartbeats refused")
    assert_true(tally.desired >= 35, String(tally.desired) + " desired states set")
    assert_true(tally.restarts >= 1, String(tally.restarts) + " restarts")


def test_no_recorded_answer_and_no_decision_orders_an_update() raises:
    # Proves: no expect_body of the sequences carries an update, and no decision of the replay is an order (an update,
    # an install or an uninstall), because a version set over the JSON route has no release kept and so picks no host
    # an entry. Catches a fixture recorded with an update (the replay then needs the picks that order it, which it
    # does not have) and a decision that orders a host no release was kept for.
    var tally = _replay_all()
    assert_true(len(tally.seen) > 0, "no decision was made")
    assert_equal(tally.expected_updates, 0, "recorded answers that order an update")
    assert_equal(tally.decided_updates, 0, "decisions that order")


def test_a_host_behind_a_version_with_no_release_is_skipped_no_build_for_host() raises:
    # Proves: in frontends-last, the frontend f1 at 1.0 asked after CI set 2.0 over the JSON route, with every other
    # rule open (the start is past its quiet window, the host is healthy, not updating, ordered nothing), is told
    # nothing because no release was kept for 2.0: Skip.NO_BUILD_FOR_HOST, not an order, a gate or NOT_A_MEMBER.
    # Catches a pick that finds a build for a version with no release kept, and a rule that holds the host back before
    # the pick is asked.
    var tally = _replay_all()
    assert_equal(
        _decision_at(tally, String(SEQUENCE_04), 7, String(LEGACY_SERVICE)),
        Decision.skip(Skip.NO_BUILD_FOR_HOST),
    )
    var found = 0
    for i in range(len(tally.seen)):
        if tally.seen[i].decision == Decision.skip(Skip.NO_BUILD_FOR_HOST):
            found += 1
    assert_true(found >= 1, "no host was skipped for want of a build")


def test_a_host_at_the_desired_version_is_skipped_up_to_date() raises:
    # Proves: in the status-and-convergence sequence, the storage host st1 running 2.0 when 2.0 is desired is told
    # nothing because it is up to date: Skip.UP_TO_DATE, the one hold the recorded status shows. Catches an up-to-date
    # host held by a pick or a gate instead, and a host at the desired version that is ordered.
    var tally = _replay_all()
    assert_equal(
        _decision_at(tally, String(SEQUENCE_13), 1, String(LEGACY_SERVICE)),
        Decision.skip(Skip.UP_TO_DATE),
    )


def test_a_heartbeat_before_any_desired_state_is_skipped_no_desired() raises:
    # Proves: in frontends-last, the hosts that beat before CI set a desired state (steps 0 to 5) are told nothing
    # because the service has no desired state: Skip.NO_DESIRED. Catches a decision that reads a desired state that
    # was not set, and one that answers NOT_A_MEMBER for a host that is a member.
    var tally = _replay_all()
    for i in range(6):
        assert_equal(
            _decision_at(tally, String(SEQUENCE_04), i, String(LEGACY_SERVICE)),
            Decision.skip(Skip.NO_DESIRED),
        )


def test_a_restart_starts_a_new_quiet_window_and_keeps_the_desired_state() raises:
    # Proves: in the restart sequence the desired state set before the restart is the one decided after it, and the
    # fleet that starts at the restart is quiet for QUIET_START seconds: at 5000 (the restart) the host d1, updating,
    # is held at Gate.QUIET (the quiet start comes before the updating rule), and at 5030, with the window over, at
    # Gate.UPDATING. Catches a restart that forgets the desired state (NO_DESIRED), a quiet window that is not counted
    # from the restart, and one that ends a second late or early (the end is exclusive: not quiet at start + 30).
    var tally = _replay_all()
    assert_equal(
        _decision_at(tally, String(SEQUENCE_02), 2, String(LEGACY_SERVICE)),
        Decision.gate(Gate.QUIET),
    )
    assert_equal(
        _decision_at(tally, String(SEQUENCE_02), 3, String(LEGACY_SERVICE)),
        Decision.gate(Gate.UPDATING),
    )


def test_every_accepted_desired_state_is_read_as_the_coordinator_echoed_it() raises:
    # Proves: for each of the 38 desired steps the coordinator accepted, the state read from the body (the version, the
    # default max_updating with the roles the body names, the min_up it names) is the one the coordinator echoed: the
    # same version, the four roles of the format (and any other named) of max_updating at the same limits, and the two
    # roles of the format (and any other named) of min_up, 0 where the body names none. Catches a default limit that
    # differs (2 for daemon and mac-daemon, else 1), a named limit that is dropped or kept as the default, and a
    # min_up the body does not name that is not 0.
    var tally = Tally()
    var files = _names_in(SEQUENCES)
    for i in range(len(files)):
        _replay_file(files[i], tally)
    assert_true(tally.desired >= 35, String(tally.desired) + " desired states set")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
