# =============================================================================
# test_not_yet.mojo -- the listing of one host of a wait that did not end converged.
# =============================================================================
#
# Ports the nine tests of crates/hostkeeper-coordinator/src/grpc/not_yet_tests.rs over `not_yet.mojo` (the port of `grpc/not_yet.rs`):
# the row `Releases.Status` answers for a host in, the first state that holds out, and what it says: SETTLING, UPDATING, SILENT,
# FAILED, BEHIND, not counted, EXCLUDED, the cap of 64, and the token of an enum value's name.
#
# Differences from the Rust: a `Read` is a struct of this package (`version`, `silent_secs: Optional[UInt64]`, `baking`, `unix_now`);
# `waiting_host` answers an `Optional[WaitingHost]`; `cap` answers the kept hosts and the count left out; proto messages have no
# equality, so each test reads the fields the Rust test compares.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent import Health as ProtoHealth
from hostkeeper_proto.agent import Outcome as ProtoOutcome
from hostkeeper_proto.agent import FailureClass as ProtoClass
from hostkeeper_proto.agent import FailurePhase as ProtoPhase
from hostkeeper_proto.agent import ServiceBeat as ProtoServiceBeat
from hostkeeper_proto.agent import StepRun as ProtoStepRun
from hostkeeper_proto.agent import UpdateResult as ProtoUpdateResult
from hostkeeper_proto.operator import GateReason as G
from hostkeeper_proto.operator import HoldMark, HostService, ServiceHost
from hostkeeper_proto.operator import Membership as M
from hostkeeper_proto.waits import WaitingHost, WaitingState as W

from hostkeeper_coordinator_fleet.testing import service_beat

from hostkeeper_coordinator_api.not_yet import MAX_HOSTS, Read, cap, token, waiting_host

comptime VERSION: StaticString = "2.0"
"""The version the tests wait for."""
comptime NOW: UInt64 = 1_800_000_000
"""The store's clock in the tests."""


def _read(silent_secs: Optional[UInt64]) -> Read:
    """What the listing reads besides the row: the host heard, silent `silent_secs`, not baking."""
    return Read(String(VERSION), silent_secs, False, NOW)


def _view(installed: Optional[String], gate: Int, membership: Int) -> HostService:
    return HostService(
        String("kbf"),
        False,
        False,
        G(gate),
        M(membership),
        List[HoldMark](),
        installed.copy(),
        ProtoHealth(ProtoHealth.HEALTH_UNSPECIFIED),
        None,
        None,
        None,
        None,
    )


def _row(installed: Optional[String], gate: Int, var beat: ProtoServiceBeat) -> ServiceHost:
    """A live host of the role `storage` with `installed` of the service, the gate's `gate` and `beat` as its last word."""
    return ServiceHost(
        String("s1"),
        String("storage"),
        True,
        Optional[HostService](_view(installed, gate, M.MEMBERSHIP_PRESENT)),
        Optional[ProtoServiceBeat](beat^),
        None,
    )


def _beat_at(v: String) -> ProtoServiceBeat:
    """A beat of the service at `v`."""
    var out = service_beat(String("kbf"), None)
    out.version = v.copy()
    return out^


struct _Listed(Copyable, Movable):
    """What a host is listed as: its state, reason and since."""

    var present: Bool
    var state: Int
    var reason: String
    var since: Optional[UInt64]

    def __init__(out self, present: Bool, state: Int, var reason: String, var since: Optional[UInt64]):
        self.present = present
        self.state = state
        self.reason = reason^
        self.since = since^


def _listed(var host: ServiceHost, rd: Read) -> _Listed:
    var made = waiting_host(host^, rd)
    if not made:
        return _Listed(False, 0, String(), None)
    var one = made.take()
    return _Listed(True, one.state.value, one.reason.copy(), one.since_unix.copy())


def _failed(target: String) -> ProtoServiceBeat:
    var beat = _beat_at(String("1.0"))
    var result = ProtoUpdateResult(
        target.copy(),
        ProtoOutcome(ProtoOutcome.OUTCOME_FAILED),
        ProtoPhase(ProtoPhase.FAILURE_PHASE_UNSPECIFIED),
        ProtoClass(ProtoClass.FAILURE_CLASS_UNSPECIFIED),
        String("health_check"),
        Optional[UInt64](NOW - 900),
        None,
        None,
        False,
        None,
        List[String](),
    )
    beat.last_update = Optional[ProtoUpdateResult](result^)
    return beat^


def test_a_host_on_the_version_is_listed_only_while_it_settles() raises:
    """Proves: a host on the version, up, with no promotion pending and not baking is not listed; with its promotion pending it is SETTLING `promotion_pending`, and baking in its plan SETTLING `baking`."""
    var settled = _row(Optional[String](String(VERSION)), G.GATE_REASON_UP_TO_DATE, _beat_at(String(VERSION)))
    assert_false(_listed(settled.copy(), _read(Optional[UInt64](3))).present)

    var pending = _beat_at(String(VERSION))
    pending.promotion_pending = True
    var promoting = _listed(
        _row(Optional[String](String(VERSION)), G.GATE_REASON_UP_TO_DATE, pending^), _read(Optional[UInt64](3))
    )
    assert_true(promoting.present)
    assert_equal(promoting.state, W.WAITING_STATE_SETTLING)
    assert_equal(promoting.reason, "promotion_pending")
    assert_false(Bool(promoting.since))

    var baking_read = Read(String(VERSION), Optional[UInt64](3), True, NOW)
    var baking = _listed(settled^, baking_read)
    assert_true(baking.present)
    assert_equal(baking.state, W.WAITING_STATE_SETTLING)
    assert_equal(baking.reason, "baking")
    assert_false(Bool(baking.since))


def test_an_updating_host_says_its_target_and_its_step() raises:
    """Proves: a host whose update runs is UPDATING with the target, the step and its try and the version it still runs, with an empty reason and no since; with no step said, none is listed."""
    var beat = _beat_at(String("1.0"))
    beat.updating = Optional[String](String(VERSION))
    beat.step = Optional[ProtoStepRun](ProtoStepRun(String("verify"), 2, None))
    var made_waiting = waiting_host(
        _row(Optional[String](String("1.0")), G.GATE_REASON_UPDATING, beat.copy()), _read(Optional[UInt64](3))
    )
    var waiting = made_waiting.take()
    assert_equal(waiting.node_id, "s1")
    assert_equal(waiting.role, "storage")
    assert_equal(waiting.state.value, W.WAITING_STATE_UPDATING)
    assert_equal(waiting.installed_version.value(), "1.0")
    assert_equal(waiting.updating_to.value(), VERSION)
    assert_equal(waiting.step.value(), "verify")
    assert_equal(waiting.step_attempt, 2)
    assert_equal(waiting.reason, "")
    assert_false(Bool(waiting.since_unix))
    beat.step = None
    var made_bare = waiting_host(
        _row(Optional[String](String("1.0")), G.GATE_REASON_UPDATING, beat^), _read(Optional[UInt64](3))
    )
    var bare = made_bare.take()
    assert_false(Bool(bare.step))
    assert_equal(bare.step_attempt, 0)


def test_a_silent_host_is_silent_since_its_last_heartbeat() raises:
    """Proves: a host not heard for 45 seconds is SILENT since its last heartbeat (the store's clock less its silent seconds), whatever its last word said, an update running among it; a node the service never heard is SILENT with no since."""
    var beat = _beat_at(String("1.0"))
    beat.updating = Optional[String](String(VERSION))
    var host = _row(Optional[String](String("1.0")), G.GATE_REASON_UPDATING, beat^)
    host.live = False
    var silent = _listed(host.copy(), _read(Optional[UInt64](600)))
    assert_equal(silent.state, W.WAITING_STATE_SILENT)
    assert_equal(silent.reason, "")
    assert_equal(silent.since.value(), NOW - 600)
    host.beat = None
    var never = _listed(host^, _read(None))
    assert_true(never.present)
    assert_equal(never.state, W.WAITING_STATE_SILENT)
    assert_equal(never.reason, "")
    assert_false(Bool(never.since))


def test_a_failed_host_says_the_reason_and_the_start_of_its_update_to_the_version() raises:
    """Proves: a host whose last update to the version failed is FAILED with that update's reason and start, the view's last update read before the beat's; one whose failed update was to another version, or whose update to this one succeeded, is BEHIND by its gate."""
    var failed = _listed(
        _row(Optional[String](String("1.0")), G.GATE_REASON_FAILED_HERE, _failed(String(VERSION))),
        _read(Optional[UInt64](3)),
    )
    assert_equal(failed.state, W.WAITING_STATE_FAILED)
    assert_equal(failed.reason, "health_check")
    assert_equal(failed.since.value(), NOW - 900)

    var viewed = _row(Optional[String](String("1.0")), G.GATE_REASON_FAILED_HERE, _beat_at(String("1.0")))
    var view = viewed.view.take()
    view.last_update = _failed(String(VERSION)).last_update.copy()
    viewed.view = Optional[HostService](view^)
    assert_equal(_listed(viewed^, _read(Optional[UInt64](3))).state, W.WAITING_STATE_FAILED)  # the view's last update is read first

    var older = _listed(
        _row(Optional[String](String("1.0")), G.GATE_REASON_NO_SLOT, _failed(String("1.5"))),
        _read(Optional[UInt64](3)),
    )
    assert_equal(older.state, W.WAITING_STATE_BEHIND)
    assert_equal(older.reason, "no_slot")
    assert_false(Bool(older.since))

    var succeeded = _failed(String(VERSION))
    var update = succeeded.last_update.take()
    update.outcome = ProtoOutcome(ProtoOutcome.OUTCOME_SUCCEEDED)
    succeeded.last_update = Optional[ProtoUpdateResult](update^)
    var after = _listed(
        _row(Optional[String](String("1.0")), G.GATE_REASON_BUSY_ELSEWHERE, succeeded^), _read(Optional[UInt64](3))
    )
    assert_equal(after.state, W.WAITING_STATE_BEHIND)
    assert_equal(after.reason, "busy_elsewhere")
    assert_false(Bool(after.since))


def _unheard(gate: Int, membership: Int) -> ServiceHost:
    return ServiceHost(
        String("s2"),
        String("storage"),
        True,
        Optional[HostService](_view(None, gate, membership)),
        None,
        None,
    )


def _behind(gate: Int, membership: Int, want: String) raises:
    var got = _listed(_unheard(gate, membership), _read(None))
    assert_true(got.present)
    assert_equal(got.state, W.WAITING_STATE_BEHIND)
    assert_equal(got.reason, want)
    assert_false(Bool(got.since))


def test_a_host_behind_says_why_it_is_not_ordered() raises:
    """Proves: a live host behind the version says the gate's reason; a node the service has no heartbeat of, whose gate says nothing, says where it stands (`missing`, `absent`, `unmanaged`); one whose gate says something says the gate."""
    _behind(G.GATE_REASON_NONE, M.MEMBERSHIP_MISSING, "missing")
    _behind(G.GATE_REASON_UNSPECIFIED, M.MEMBERSHIP_ABSENT, "absent")
    _behind(G.GATE_REASON_NONE, M.MEMBERSHIP_UNMANAGED, "unmanaged")
    _behind(G.GATE_REASON_NONE, M.MEMBERSHIP_PRESENT, "none")
    _behind(G.GATE_REASON_INSTALL_ORDER, M.MEMBERSHIP_MISSING, "install_order")
    var no_view = _unheard(G.GATE_REASON_NONE, M.MEMBERSHIP_MISSING)
    no_view.view = None
    var got = _listed(no_view^, _read(None))
    assert_equal(got.state, W.WAITING_STATE_BEHIND)
    assert_equal(got.reason, "unspecified")


def test_a_host_the_convergence_does_not_count_is_not_listed() raises:
    """Proves: a host the convergence does not count (a pair an operator holds, a host the release picks no entry for) is not listed whatever its state, silent among it; a host behind with another gate is listed."""
    var gates = List[Int]()
    gates.append(G.GATE_REASON_HELD)
    gates.append(G.GATE_REASON_NO_TARGET)
    gates.append(G.GATE_REASON_NO_BUILD_FOR_HOST)
    gates.append(G.GATE_REASON_INSTALLER_DROPPED)
    for i in range(len(gates)):
        var host = _row(Optional[String](String("1.0")), gates[i], _beat_at(String("1.0")))
        assert_false(_listed(host.copy(), _read(Optional[UInt64](3))).present, String("gate ", gates[i]))
        host.live = False
        assert_false(_listed(host^, _read(Optional[UInt64](600))).present, String("silent, gate ", gates[i]))
    var behind = _listed(
        _row(Optional[String](String("1.0")), G.GATE_REASON_MIN_UP, _beat_at(String("1.0"))),
        _read(Optional[UInt64](3)),
    )
    assert_equal(behind.state, W.WAITING_STATE_BEHIND)
    assert_equal(behind.reason, "min_up")


def test_an_excluded_host_says_the_operators_reason() raises:
    """Proves: an excluded host not on the version is EXCLUDED with the operator's reason before any other state, silence included; an excluded host on the version is not listed."""
    var host = _row(Optional[String](String("1.0")), G.GATE_REASON_NOT_A_MEMBER, _beat_at(String("1.0")))
    host.excluded_reason = Optional[String](String("disk swap"))
    host.live = False
    var got = _listed(host^, _read(Optional[UInt64](600)))
    assert_equal(got.state, W.WAITING_STATE_EXCLUDED)
    assert_equal(got.reason, "disk swap")
    assert_false(Bool(got.since))
    var on = _row(Optional[String](String(VERSION)), G.GATE_REASON_NOT_A_MEMBER, _beat_at(String(VERSION)))
    on.excluded_reason = Optional[String](String("disk swap"))
    assert_false(_listed(on^, _read(Optional[UInt64](3))).present)


def _waiting(n: Int) -> WaitingHost:
    var id = String("h")
    if n < 100:
        id += "0"
    if n < 10:
        id += "0"
    id += String(n)
    return WaitingHost(id^, String(), W(W.WAITING_STATE_UNSPECIFIED), None, None, None, 0, String(), None)


def test_the_listing_keeps_sixty_four_hosts_and_counts_the_rest() raises:
    """Proves: at most 64 hosts are kept, in the order given, and the rest counted; a list under the cap is kept whole with none left out."""
    var many = List[WaitingHost]()
    for n in range(MAX_HOSTS + 2):
        many.append(_waiting(n))
    var capped = cap(many^)
    assert_equal(len(capped[0]), MAX_HOSTS)
    assert_equal(capped[0][MAX_HOSTS - 1].node_id, "h063")
    assert_equal(capped[1], 2)
    var few = List[WaitingHost]()
    for n in range(3):
        few.append(_waiting(n))
    var whole = cap(few^)
    assert_equal(len(whole[0]), 3)
    assert_equal(whole[1], 0)


def test_a_token_is_the_value_name_less_its_prefix() raises:
    """Proves: an enum value's name is read less its prefix, in lower case, and a name without the prefix as it is (lower case)."""
    assert_equal(token("GATE_REASON_NO_SLOT", "GATE_REASON_"), "no_slot")
    assert_equal(token("OTHER", "GATE_REASON_"), "other")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
