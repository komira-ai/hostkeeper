# =============================================================================
# testing_rollouts.mojo -- what the tests of the operator's calls on an update plan are written with.
# =============================================================================
#
# The builders of crates/hostkeeper-coordinator/src/rollouts_calls_support.rs over the fleet package's rig: a farm of eight
# daemons of the service `web` on a coordinator over a fake backend, the three calls as the operator makes them, and what a test
# compares before and after a call. The Rust support reads the files of a scratch directory; this one reads the fake backend and
# the operations state. A public module, since a test file cannot import a sibling test file.
# =============================================================================

from std.testing import assert_equal

from hostkeeper_proto.entry import Actor, AuditEntry as ProtoEntry
from hostkeeper_proto.rollouts import (
    AdvanceRequest,
    AdvanceResponse,
    PauseRequest,
    PauseResponse,
    PlanHostState,
    ResumeRequest,
    ResumeResponse,
    RolloutPlan,
)
from hostkeeper_wire import Heartbeat, Outcome, Phase, ServiceBeat, ServiceReply, Token, UpdateResult, Version

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.desired import Held as DesiredHeld
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.rollouts import Rollout as StoreRollout

from hostkeeper_decide.testing import version

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.halt import raise_by_operator
from hostkeeper_coordinator_fleet.rollouts_calls import (
    RolloutsRefused,
    rollout_advance,
    rollout_pause,
    rollout_resume,
)
from hostkeeper_coordinator_fleet.testing import Rig, WEB, ask, beat_of, new_daemon, runs, web_rig
from hostkeeper_coordinator_fleet.testing_calls import caller, operator, seed_marks, set_web, why_of

comptime DAEMON: StaticString = "daemon"
"""The role of every host of these tests."""
comptime HOSTS: Int = 8
"""How many hosts the farm has: `d1` to `d8`."""
comptime REASON: StaticString = "stage looks healthy"
"""A reason an operator gives."""
comptime STAGES: StaticString = 'stages = [{ percent = 25 }, { percent = 50, advance = "manual" }, 100]'
"""25 percent (2 hosts of 8), then 50 percent (4) entered by an operator, then all 8."""
comptime MANUAL_FIRST: StaticString = 'stages = [{ percent = 50, advance = "manual" }, 100]'
"""50 percent (4 hosts of 8) entered by an operator, then all 8."""


def host_name(index: Int) -> String:
    """The node id of the host `index` (from 0): `d1` to `d8`."""
    return String("d", index + 1)


struct Farm(Movable):
    """The eight daemons as they run: each reports the version it runs, and runs the version it was last told to update to from
    its next heartbeat on."""

    var running: List[String]
    """The version each host runs, by index."""

    def __init__(out self):
        self.running = List[String]()
        for _ in range(HOSTS):
            self.running.append(String("1.0"))

    def beat(mut self, mut rig: Rig, index: Int) raises -> ServiceReply:
        """One heartbeat of the host `index` at the version it runs; the reply."""
        var reply = ask(rig, host_name(index), String(DAEMON), beat_at(self.running[index]))
        if reply.is_update():
            self.running[index] = reply.version().value().as_str()
        return reply^

    def round(mut self, mut rig: Rig) raises -> String:
        """One round: every host beats, in node-id order. The hosts that were ordered an update, as `d1,d2`."""
        var out = String()
        for i in range(HOSTS):
            var reply = self.beat(rig, i)
            if reply.is_update():
                if len(out.as_bytes()) > 0:
                    out += ","
                out += host_name(i)
        return out^

    def count(self, text: String) -> Int:
        """How many hosts run the version `text`."""
        var n = 0
        for i in range(HOSTS):
            if self.running[i] == text:
                n += 1
        return n

    def finish(mut self, mut rig: Rig, text: String, limit: Int) raises:
        """Rounds until a round orders no host and every host runs `text`, at most `limit`."""
        for _ in range(limit):
            _ = self.round(rig)
            if self.count(text) == HOSTS:
                break
        assert_equal(self.count(text), HOSTS, String("the farm did not reach ", text))
        _ = self.round(rig)


def beat_at(running: String) raises -> Heartbeat:
    """The heartbeat of a daemon that runs `web` at `running`."""
    var out = List[ServiceBeat]()
    out.append(runs(String(WEB), running))
    return beat_of(new_daemon(), out^)


struct Setup(Movable):
    """A coordinator and the farm of daemons that heartbeat to it."""

    var rig: Rig
    var farm: Farm

    def __init__(out self, var rig: Rig, var farm: Farm):
        self.rig = rig^
        self.farm = farm^

    def round(mut self) raises -> String:
        """One round of the farm."""
        return self.farm.round(self.rig)


def farm_rig(extra: String) raises -> Setup:
    """A rig of the plan `extra`, a farm that has been heard at 1.0, and 2.0 set as desired."""
    var out = Setup(web_rig(extra), Farm())
    set_web(out.rig, "1.0", 1)
    var first = out.round()
    assert_equal(first, "", "the farm is up to date and is not ordered")
    set_web(out.rig, "2.0", 2)
    return out^


def waiting_rig() raises -> Setup:
    """The farm of `STAGES` at the moment its first stage is done and the second waits for an operator: `d1` and `d2` run 2.0,
    and no other host is ordered."""
    var out = farm_rig(String(STAGES))
    assert_equal(out.round(), "d1,d2", "the first stage is d1 and d2")
    assert_equal(out.round(), "", "d1 and d2 have baked")
    return out^


# ---- the calls ----------------------------------------------------------------------------


def advance_as(mut rig: Rig, who: Caller, service: String, reason: String) raises RolloutsRefused -> AdvanceResponse:
    """`Rollouts.Advance` by `who`."""
    var seams = rig.seams.copy()
    return rollout_advance(rig.core, seams, who, AdvanceRequest(service.copy(), reason.copy(), String()))


def pause_as(mut rig: Rig, who: Caller, service: String, reason: String) raises RolloutsRefused -> PauseResponse:
    """`Rollouts.Pause` by `who`."""
    var seams = rig.seams.copy()
    return rollout_pause(rig.core, seams, who, PauseRequest(service.copy(), reason.copy(), String()))


def resume_as(mut rig: Rig, who: Caller, service: String, reason: String) raises RolloutsRefused -> ResumeResponse:
    """`Rollouts.Resume` by `who`."""
    var seams = rig.seams.copy()
    return rollout_resume(rig.core, seams, who, ResumeRequest(service.copy(), reason.copy(), String()))


def advance(mut rig: Rig) raises RolloutsRefused -> AdvanceResponse:
    """`Rollouts.Advance` of `web` by the operator with `REASON`."""
    return advance_as(rig, caller(), String(WEB), String(REASON))


def pause(mut rig: Rig) raises RolloutsRefused -> PauseResponse:
    """`Rollouts.Pause` of `web` by the operator with `REASON`."""
    return pause_as(rig, caller(), String(WEB), String(REASON))


def resume(mut rig: Rig) raises RolloutsRefused -> ResumeResponse:
    """`Rollouts.Resume` of `web` by the operator with `REASON`."""
    return resume_as(rig, caller(), String(WEB), String(REASON))


def advance_refusal(mut rig: Rig, who: Caller, service: String, reason: String) -> Int:
    """The number of the refusal of `Rollouts.Advance`, or -1 when it was accepted."""
    var refusal = -1
    try:
        _ = advance_as(rig, who, service, reason)
    except why:
        refusal = why.refusal.value
    return refusal


def pause_refusal(mut rig: Rig, who: Caller, service: String, reason: String) -> Int:
    """The number of the refusal of `Rollouts.Pause`, or -1 when it was accepted."""
    var refusal = -1
    try:
        _ = pause_as(rig, who, service, reason)
    except why:
        refusal = why.refusal.value
    return refusal


def resume_refusal(mut rig: Rig, who: Caller, service: String, reason: String) -> Int:
    """The number of the refusal of `Rollouts.Resume`, or -1 when it was accepted."""
    var refusal = -1
    try:
        _ = resume_as(rig, who, service, reason)
    except why:
        refusal = why.refusal.value
    return refusal


def advance_refused(mut rig: Rig) -> Int:
    """The number of the refusal of `Rollouts.Advance` of `web` by the operator, or -1 when it was accepted."""
    return advance_refusal(rig, caller(), String(WEB), String(REASON))


def pause_refused(mut rig: Rig) -> Int:
    """The number of the refusal of `Rollouts.Pause` of `web` by the operator, or -1 when it was accepted."""
    return pause_refusal(rig, caller(), String(WEB), String(REASON))


def resume_refused(mut rig: Rig) -> Int:
    """The number of the refusal of `Rollouts.Resume` of `web` by the operator, or -1 when it was accepted."""
    return resume_refusal(rig, caller(), String(WEB), String(REASON))


# ---- what a test compares -----------------------------------------------------------------


struct Snapshot(Copyable, Movable):
    """What a refused call must leave as it was: the operations state in memory and in the backend, the desired state, and how
    many audit lines the backend holds."""

    var memory: OpsState
    var stored: OpsState
    var desired: DesiredHeld
    var lines: Int

    def __init__(out self, var memory: OpsState, var stored: OpsState, var desired: DesiredHeld, lines: Int):
        self.memory = memory^
        self.stored = stored^
        self.desired = desired^
        self.lines = lines

    def same(self, other: Self) -> Bool:
        """Whether nothing differs between the two."""
        return (
            self.memory == other.memory
            and self.stored == other.stored
            and self.desired == other.desired
            and self.lines == other.lines
        )


def snapshot(rig: Rig) -> Snapshot:
    """The state of `rig` now."""
    return Snapshot(rig.core.ops.state(), rig.fake.ops(), rig.fake.desired(), len(rig.fake.audit()))


def kept(rig: Rig) -> Optional[StoreRollout]:
    """The position the ops store keeps for `web`."""
    return rig.core.ops.state().rollouts.get(String(WEB))


def ring_len(rig: Rig) -> Int:
    """How many entries the ring of the ops state holds."""
    return len(rig.core.ops.state().audit)


def last_seq(rig: Rig) -> UInt64:
    """The sequence number of the newest entry of the ring: 0 while it is empty."""
    var ring = rig.core.ops.state().audit.copy()
    if len(ring) == 0:
        return 0
    return ring[len(ring) - 1].seq


def stage_hosts(plan: RolloutPlan, number: Int) -> String:
    """The hosts of stage `number` of `plan` and their states, in the order the plan lists them, as `d1=done,d2=done`."""
    var out = String()
    for i in range(len(plan.stages)):
        if Int(plan.stages[i].number) != number:
            continue
        for j in range(len(plan.stages[i].members)):
            if j > 0:
                out += ","
            out += String(plan.stages[i].members[j].node_id, "=", state_word(plan.stages[i].members[j].state.value))
    return out^


def state_word(state: Int) -> String:
    """The word of a host's state in a plan."""
    var words = List[String]()
    words.append(String("unspecified"))
    words.append(String("waiting"))
    words.append(String("updating"))
    words.append(String("baking"))
    words.append(String("done"))
    words.append(String("failed"))
    return words[state]


def all_in(ids: String, state: String) -> String:
    """The hosts `ids` (as `d1,d2`) all in `state`, as `stage_hosts` says them."""
    var out = String()
    var names = ids.split(",")
    for i in range(len(names)):
        if i > 0:
            out += ","
        out += String(names[i], "=", state)
    return out^


def sizes(plan: RolloutPlan) -> String:
    """The size of each stage of `plan`, as `2,4,8`."""
    var out = String()
    for i in range(len(plan.stages)):
        if i > 0:
            out += ","
        out += String(plan.stages[i].hosts)
    return out^


def gate_of(rig: Rig, host: String) raises -> String:
    """Why the gate holds `web` on `host` now: `none` when it would order it. The fleet's lock is taken first, which refreshes
    the marks and the releases the gate reads, as the Rust `why_of` does."""
    var seams = rig.seams.copy()
    rig.core.lock_fleet(seams)
    rig.core.unlock_fleet()
    var why = why_of(rig, String(WEB), host)
    return String(why.value().as_str()) if why else String("none")


def entry_is(entry: Optional[ProtoEntry], seq: UInt64, action: String, reason: String) -> Bool:
    """Whether `entry` is the entry an operator's call answers: number `seq`, by the token `operator`, of `web`, under `action`,
    with `reason`, and no node, group or API token."""
    if not entry:
        return False
    ref told = entry.value()
    return (
        told.seq == seq
        and told.by.value == Actor.ACTOR_OPERATOR
        and told.action == action
        and told.service == Optional[String](String(WEB))
        and not told.node_id
        and told.reason == Optional[String](reason.copy())
        and not told.at_unix
        and told.by_name == Optional[String](String("operator"))
        and not told.host_group
        and not told.api_token
    )


def audit_actions(rig: Rig) raises -> List[String]:
    """The actions of the audit lines the backend holds, oldest first."""
    var out = List[String]()
    var lines = rig.fake.audit()
    for i in range(len(lines)):
        out.append(lines[i].action.copy())
    return out^


def ring_newest(rig: Rig) -> AuditEntry:
    """The newest entry of the ring of the ops state."""
    var ring = rig.core.ops.state().audit.copy()
    return ring[len(ring) - 1].copy()


def update_to(to: String) raises -> ServiceReply:
    """The reply that orders `web` to `to`."""
    return ServiceReply.update(Optional[String](String(WEB)), version(to))


def done_hosts(position: StoreRollout) -> String:
    """The hosts a position records as done, as `d1,d2`."""
    var out = String()
    var names = position.done.keys()
    for i in range(len(names)):
        if i > 0:
            out += ","
        out += names[i]
    return out^


def halt_by_operator(rig: Rig, reason: String) raises:
    """The operator halts `web` at 2.0 (`Releases.Halt`'s change)."""
    _ = raise_by_operator(rig.core.ops, String(WEB), version("2.0"), operator(), reason)


def halt_by_report(mut rig: Rig, host: String) raises:
    """The host `host` reports that its update of `web` to 2.0 halted, for the check `disk_tainted`."""
    var report = UpdateResult(version("2.0"), Outcome.FAILED)
    report.phase = Optional[Phase](Phase.HALT)
    report.reason = Token.parse(String("disk_tainted"))
    var one = runs(String(WEB), "1.0")
    one.last_update = Optional[UpdateResult](report^)
    var listed = List[ServiceBeat]()
    listed.append(one^)
    _ = ask(rig, host, String(DAEMON), beat_of(new_daemon(), listed^))


def mark_bad(rig: Rig, to: String) raises:
    """The operator marks `to` of `web` bad (`Releases.MarkBad`'s change)."""
    var marks = rig.core.ops.marks(String(WEB))
    marks.bad.append(version(to))
    seed_marks(rig, String(WEB), marks^)


def unmark_bad(rig: Rig) raises:
    """The operator lifts every mark of a bad version of `web`."""
    var marks = rig.core.ops.marks(String(WEB))
    marks.bad = List[Version]()
    seed_marks(rig, String(WEB), marks^)
