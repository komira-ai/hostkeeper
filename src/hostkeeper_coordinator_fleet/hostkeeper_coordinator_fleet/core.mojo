# =============================================================================
# core.mojo -- the coordinator's core: the fleet behind its lock, the stores, and what every call of the heartbeat path reads.
# =============================================================================
#
# The port of the `Coordinator` of crates/hostkeeper-coordinator/src/service.rs that the heartbeat path and the calls built on
# it use: its fields (the fleet behind its lock, the operations store, the desired-state store and the verdicts, the services,
# the legacy service, the certificate prefixes, the waits, what each host runs, the features, the clock), its builders
# (`with_services`, `with_legacy_service`, `with_prefixes`, `with_features`, `with_live_rollouts`, `with_quiet`), `offering`,
# `note_extras_dropped`, `note_services_dropped`, and the calls of service_store.rs (`refresh_marks`, `keep_releases`, `tend_store`), of group_scope.rs
# (`desired_in`, `desired_for`) and of service.rs that act on the fleet (`held_halt`, `set_aside_halted`, `reconcile_services`).
#
# The fleet's lock is a spin lock that is not re-entrant; every call that takes it releases it on every path. The Rust `Fleet`
# behind the lock is a `FleetState`. The lock order is the fleet's, then the ops store's, as in the Rust.
#
# Not here: the CI verifier and the calls made for a CI token (the groups package's service_ci.mojo), the operator tokens and the
# status (H11), accounts, layout, SSH signing, enrollment and the other state of the Rust `Coordinator` that no call of the heartbeat path
# reads. What a heartbeat asks of enrollment, of the placement by host group, of the move into a group and of the maintenance
# turns is a `Seams` the heartbeat is given (seams.mojo).
#
# Differences from the Rust:
# - the clock is the `Time` of clock.mojo (the system's or a manual one), where the Rust holds a closure;
# - the wall clock of a skew count is the ops store's (`unix_now`), as in the Rust;
# - every call that takes the fleet's lock and refreshes the marks takes the `Seams` too, which says the cluster's entries;
# - `with_clock_skew` is `with_skew_after`.
# =============================================================================

from std.builtin.swap import swap
from std.memory import ArcPointer

from log import ArgStr, ArgU64, Field, warn

from sync import SpinMutex

from hostkeeper_proto.agent import HeartbeatRequest
from hostkeeper_wire import Heartbeat, HostId, Identity, ORDER_FEATURE, SanPrefixes, UpdateResult, Version

from hostkeeper_coordinator_store.backend import Backend, Health
from hostkeeper_coordinator_store.desired_store import DesiredStore, ServiceVersion
from hostkeeper_coordinator_store.host_groups import GroupName as StoreGroupName
from hostkeeper_coordinator_store.commit import Landing
from hostkeeper_coordinator_store.landing import desired_over, ops_over, verdicts_over
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.ops_store import OpsStore
from hostkeeper_coordinator_store.verdict_store import VerdictFile

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.ordered import SMap, SSet, pair_key
from hostkeeper_decide.picks_state import Release as PickRelease
from hostkeeper_decide.services import Services

from hostkeeper_coordinator_fleet.bridge import desired_of, marks_of
from hostkeeper_coordinator_fleet.clock import CoordTime, Time
from hostkeeper_coordinator_fleet.desired_groups import group_desired, of_def
from hostkeeper_coordinator_fleet.features import FEATURES, offered
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.halt_heal import held_in
from hostkeeper_coordinator_fleet.macos_resolve import Source, has_named, sources_of
from hostkeeper_coordinator_fleet.membership import Standing, standing
from hostkeeper_coordinator_fleet.pick_counts import hear_installers as hear_in
from hostkeeper_coordinator_fleet.picks_release import pick_release_resolved
from hostkeeper_coordinator_fleet.running import Kept
from hostkeeper_coordinator_fleet.seams import Basis, Seams
from hostkeeper_coordinator_fleet.waits import Waits

comptime EXTRAS_LOG_EVERY: Int = 3600
"""How long a host's warn about one dropped fact is silent after it was logged, in seconds."""


struct FleetCell(Movable):
    """The fleet's state, under the lock every decision and order is made under."""

    var mutex: SpinMutex
    var state: FleetState

    def __init__(out self, var state: FleetState):
        self.mutex = SpinMutex()
        self.state = state^


struct ExtrasCell(Movable):
    """The dropped optional facts: a count per fact name, and when each host's fact was last logged; and how many services
    lists were dropped. Under a lock of its own that holds nothing else."""

    var mutex: SpinMutex
    var counts: SMap[UInt64]
    var logged: SMap[Int]
    var services_dropped: UInt64

    def __init__(out self):
        self.mutex = SpinMutex()
        self.counts = SMap[UInt64]()
        self.logged = SMap[Int]()
        self.services_dropped = 0


struct Core[B: Backend](Movable):
    """The coordinator: the fleet the heartbeats build, the stores, and the services it manages."""

    var time: Time
    """The clock: seconds since the coordinator started, and the wall clock."""
    var ops: OpsStore[Self.B]
    """The operations store."""
    var desired: DesiredStore[Self.B]
    """The desired-state store."""
    var verdicts: VerdictFile[Self.B]
    """The verdicts acknowledged and counted."""
    var services: Services
    """The services the rollout file defines."""
    var legacy: Optional[String]
    """The legacy service: the one whose heartbeat is the top-level fields of a heartbeat."""
    var prefixes: SanPrefixes
    """The certificate namespaces callers are identified under."""
    var features: List[String]
    """The features this coordinator advertises."""
    var holds_ssh_ca: Bool
    """Whether it holds an SSH user CA: the `ssh-v1` feature is offered unnamed only then."""
    var commit: String
    """The commit this coordinator was built from: what the convergence it answers names."""
    var running: Kept
    """What each host heard runs."""
    var waits: Waits
    """The held `Releases.WaitConverged` calls."""
    var _cell: ArcPointer[FleetCell]
    var _extras: ArcPointer[ExtrasCell]

    def __init__(
        out self,
        var ops: OpsStore[Self.B],
        var desired: DesiredStore[Self.B],
        var verdicts: VerdictFile[Self.B],
        var time: Time,
    ):
        """A coordinator that starts now, by `time`, over the stores given. The verdicts counted before a restart count again."""
        var state = FleetState(time.elapsed_secs(), QUIET_START)
        var counted = verdicts.counted()
        for i in range(len(counted)):
            state.restore_verdict(counted[i].service, counted[i].node_id.copy(), counted[i].report.copy())
        self.time = time^
        self.ops = ops^
        self.desired = desired^
        self.verdicts = verdicts^
        self.services = Services()
        self.legacy = Optional[String]()
        self.prefixes = SanPrefixes.default()
        self.features = FEATURES()
        self.holds_ssh_ca = False
        self.commit = String("unknown")
        self.running = Kept()
        self.waits = Waits()
        self._cell = ArcPointer[FleetCell](FleetCell(state^))
        self._extras = ArcPointer[ExtrasCell](ExtrasCell())

    # ---- the builders ------------------------------------------------------------------------

    def with_services(var self, var services: Services) -> Self:
        """The same coordinator over `services` instead of none."""
        self.services = services^
        return self^

    def with_legacy_service(var self, var legacy: Optional[String]) -> Self:
        """The same coordinator with `legacy` as its legacy service: the service whose heartbeat is the top-level fields of a
        heartbeat. With none, only the entries of a heartbeat's `services` count."""
        self.legacy = legacy^
        return self^

    def with_prefixes(var self, var prefixes: SanPrefixes) -> Self:
        """The same coordinator reading certificates under `prefixes` instead of the default namespaces."""
        self.prefixes = prefixes^
        return self^

    def with_features(var self, var features: List[String]) -> Self:
        """The same coordinator advertising `features` instead of the defaults."""
        self.features = features^
        return self^

    def with_ssh_ca(var self, holds: Bool) -> Self:
        """The same coordinator holding an SSH user CA, or none."""
        self.holds_ssh_ca = holds
        return self^

    def with_commit(var self, var commit: String) -> Self:
        """The same coordinator naming the commit it was built from."""
        self.commit = commit^
        return self^

    def with_skew_after(var self, secs: Int) -> Self:
        """The same coordinator counting a heartbeat as skewed when its clock is further than `secs` seconds from the
        coordinator's, instead of the default."""
        self._cell[].mutex.lock()
        self._cell[].state.skew_after = secs
        self._cell[].mutex.unlock()
        return self^

    def with_live_rollouts(var self, n: Int) -> Self:
        """The same coordinator letting `n` services have a live rollout at once (`--live-rollouts`; 1 by default): a service
        whose rollout is not live is told `rollout_elsewhere` while `n` others are."""
        self.set_live_rollouts(n)
        return self^

    def set_live_rollouts(self, n: Int):
        """Lets `n` services have a live rollout at once from now on (`with_live_rollouts`, for a coordinator already built)."""
        self._cell[].mutex.lock()
        self._cell[].state.fleet.set_live_rollouts(n)
        self._cell[].mutex.unlock()

    def with_quiet(var self, quiet: Int) -> Self:
        """The same coordinator ordering nothing for `quiet` seconds after its start instead of the default
        (`--quiet-secs`, whose floor the configuration checks)."""
        self._cell[].mutex.lock()
        self._cell[].state.fleet.set_quiet(quiet)
        self._cell[].mutex.unlock()
        return self^

    # ---- what a call reads -------------------------------------------------------------------

    def now(self) -> Int:
        """The time since the coordinator started, in whole seconds."""
        return self.time.elapsed_secs()

    def in_group_mode(self) -> Bool:
        """Whether the coordinator holds a host group."""
        return not self.desired.held_copy().host_groups.is_empty()

    def legacy_for(self, beat: Heartbeat) -> Optional[String]:
        """The legacy service for the heartbeat `beat`: the coordinator's, except for an agent that announced
        `ORDER_FEATURE`, whose top level is the agent itself and which names every service in `services`."""
        for i in range(len(beat.agent_features)):
            if beat.agent_features[i] == String(ORDER_FEATURE):
                return Optional[String]()
        return self.legacy.copy()

    def offering(self, announced: List[String], agreed: List[String]) -> List[String]:
        """The features of the answer to a gRPC heartbeat that announced `announced`, whose answer agreed `agreed` (those it
        named that this coordinator advertises): with them, the features this coordinator advertises and offers unnamed
        (`ssh-v1` only while it holds an SSH user CA), in its order. An agent that announced none is answered none."""
        var out = List[String]()
        if len(announced) == 0:
            return out^
        for i in range(len(self.features)):
            var name = self.features[i].copy()
            var named = False
            for j in range(len(agreed)):
                if agreed[j] == name:
                    named = True
            if named or offered(name, self.holds_ssh_ca):
                out.append(name^)
        return out^

    def desired_in(self, basis: Basis, service: String) -> Optional[Desired]:
        """The desired state of `service` for the host `basis` is of: the coordinator's, or in group mode its group's; none
        for a host in no group."""
        if not basis.in_group_mode:
            var held = self.desired.get(service)
            if not held:
                return Optional[Desired]()
            return Optional[Desired](desired_of(held.value()))
        if not basis.group:
            return Optional[Desired]()
        var held = group_desired(self.desired, StoreGroupName(_checked=basis.group.value().as_str()), service)
        if not held:
            return Optional[Desired]()
        return Optional[Desired](desired_of(held.value()))

    def desired_for(self, services: Services) -> SMap[Desired]:
        """The desired state of every package of `services`, by package: the coordinator's, or, for the services of a host
        group, the group's."""
        var out = SMap[Desired]()
        if not services.group():
            var all = self.desired.all()
            for i in range(len(all)):
                out.put(all.key_at(i), desired_of(all.value_at(i)))
            return out^
        var defs = services.defs()
        for i in range(len(defs)):
            var held = of_def(self.desired, defs[i])
            if held:
                out.put(defs[i].name.copy(), desired_of(held.value()))
        return out^

    # ---- the fleet's lock ----------------------------------------------------------------------

    def lock_fleet[S: Seams](self, mut seams: S):
        """Takes the fleet's lock, which every decision and order is made under, with the operator's marks the decisions read
        refreshed from the ops store. Every path that takes it calls `unlock_fleet`."""
        self._cell[].mutex.lock()
        var state = self.take_state()
        self.refresh_marks(seams, state)
        self.put_state(state^)

    def take_state(self) -> FleetState:
        """Takes the fleet's state out of its cell, while its lock is held, to decide over it: the cell holds an empty state
        until `put_state` puts it back, and nothing reads the cell in between."""
        var state = FleetState(0, QUIET_START)
        swap(state, self._cell[].state)
        return state^

    def put_state(self, var state: FleetState):
        """Puts back the state `take_state` took, before the lock is let go."""
        swap(state, self._cell[].state)

    def unlock_fleet(self):
        """Lets the fleet's lock go."""
        self._cell[].mutex.unlock()

    def node_live(self, host: HostId, now: Int) -> Bool:
        """Whether the host `host` has heartbeated since the coordinator started and within `DOWN_AFTER` of `now` (seconds on
        the coordinator's time): the Rust `fleet.node(id).is_some_and(|node| node.is_live(now))`. A host never heard is not
        live."""
        self._cell[].mutex.lock()
        var node = self._cell[].state.fleet.node(host)
        self._cell[].mutex.unlock()
        return Bool(node) and node.value().is_live(now)

    def fleet_state(self) -> FleetState:
        """A copy of the fleet's state as it is now, without refreshing it."""
        self._cell[].mutex.lock()
        var out = self._cell[].state.copy()
        self._cell[].mutex.unlock()
        return out^

    def refresh_marks[S: Seams](self, mut seams: S, mut state: FleetState):
        """Refreshes the operator's marks the decisions of `state` read, whether the store's link is lost, the cluster and the
        releases the picks read."""
        state.fleet.store_lost = self.ops.health() != Health.UP
        state.fleet.set_group_mode(self.in_group_mode())
        state.fleet.set_marks(marks_of(self.ops.state()))
        state.fleet.set_cluster(seams.cluster_entries(), self.now())
        self.keep_releases(state)

    def keep_releases(self, mut state: FleetState):
        """Refreshes the releases the picks of `state` read: those of every service's desired version, of every host group's
        desired versions and of every standing force's version, a group's included, and the channels of the registry's
        private repositories."""
        var other = List[ServiceVersion]()
        var marks = self.ops.state()
        for i in range(len(marks.services)):
            var force = marks.services.value_at(i).force.copy()
            if force:
                other.append(ServiceVersion(marks.services.key_at(i), force.value().version.copy()))
        for i in range(len(marks.host_groups.groups)):
            var group = marks.host_groups.groups.value_at(i)
            for j in range(len(group)):
                var force = group.value_at(j).force.copy()
                if force:
                    other.append(ServiceVersion(group.key_at(j), force.value().version.copy()))
        var held = self.desired.held_copy()
        for i in range(len(held.host_groups.groups)):
            var group = held.host_groups.groups.value_at(i)
            for j in range(len(group.desired)):
                other.append(ServiceVersion(group.desired.key_at(j), group.desired.value_at(j).version.copy()))
        var releases = self.desired.releases_of(other)
        # The registry's descriptors are read only when a release names a Mac's `.pkg` by version.
        var sources = OrderedMap[Source]()
        var named = False
        for i in range(len(releases)):
            if has_named(releases[i].release):
                named = True
        var registry = self.desired.repositories()
        if named:
            sources = sources_of(registry)
        state.fleet.picks.releases = SMap[PickRelease]()
        for i in range(len(releases)):
            try:
                var version = Version.parse(releases[i].version)
                state.fleet.picks.keep_one(
                    releases[i].service,
                    version,
                    pick_release_resolved(releases[i].service, releases[i].release, sources),
                )
            except:
                pass  # A version the registry keeps is one that read when it was set.
        var private = SSet()
        var channels = registry.private_channels()
        for i in range(len(channels)):
            _ = private.add(channels[i])
        state.fleet.picks.keep_private(private^)

    def tend_store(self, now: Int):
        """Tends the store's link at a heartbeat at the coordinator's time `now`: asks a lost link to be made again, notes the
        commits of unknown outcome it has settled, and, while the link is up, commits what is pending (every memory-first
        change whose commit failed is committed again at every heartbeat until it lands)."""
        self.ops.revive()
        # Read before the landings: a revival makes its landings known before it is up.
        var health = self.ops.health()
        var landings = self.ops.take_landings()
        for i in range(len(landings)):
            if landings[i].landed:
                self._take_landed(landings[i])
            warn["the commit whose outcome was not known is settled", "hostkeeper_coordinator_fleet.core"](
                Field("alert", ArgStr(String("store_unreachable"))),
                Field("id", ArgStr(String(landings[i].id))),
                Field("landed", ArgStr(String(landings[i].landed))),
            )
        if health == Health.UP:
            self.ops.retry_unwritten(UInt64(max(self.ops.unix_now(), 0)))

    def _take_landed(self, landing: Landing):
        """Takes into memory the change of a commit whose outcome was not known and that landed, each part laid over what the
        store holds now."""
        var desired = desired_over(landing, self.desired.held_copy())
        if desired:
            self.desired.take_decided(desired.take())
        var ops = ops_over(landing, self.ops.state())
        if ops:
            self.ops.take_decided(ops.take(), self.ops.checkpoint().facts.copy())
        var verdicts = verdicts_over(landing, self.verdicts.copy())
        if verdicts:
            self.verdicts.take_decided(verdicts.take())

    def hear_installers(self, id: HostId, request: HeartbeatRequest) -> Bool:
        """Notes the installers a heartbeat over gRPC from `id` said, when its daemon announced `target-v1`: what the picks read
        until another heartbeat says others. Answers whether the list broke a rule (the list read before is kept, and the caller
        notes a dropped fact)."""
        self._cell[].mutex.lock()
        var out = hear_in(self._cell[].state.fleet, id, request)
        self._cell[].mutex.unlock()
        return out

    # ---- what a heartbeat's facts say ------------------------------------------------------------

    def note_extras_dropped(self, who: Identity, why: String, facts: List[String]) -> Bool:
        """Counts, by name, the optional `facts` of a heartbeat from `who` that were bad and were dropped (`why` is the reader's
        reason), and logs it unless every one of them was logged for this host within the last hour. Returns whether it
        logged. The heartbeat is still answered, without those facts."""
        var now = self.now()
        var node = who.host_id.as_str()
        self._extras[].mutex.lock()
        var due = False
        for i in range(len(facts)):
            var seen = self._extras[].counts.get(facts[i])
            var before = UInt64(0)
            if seen:
                before = seen.value()
            self._extras[].counts.put(facts[i], before + 1)
            var key = pair_key(node, facts[i])
            var last = self._extras[].logged.get(key)
            if not last or now - last.value() >= EXTRAS_LOG_EVERY:
                self._extras[].logged.put(key, now)
                due = True
        self._extras[].mutex.unlock()
        if due:
            warn["dropped optional fields of a heartbeat", "hostkeeper_coordinator_fleet.core"](
                Field("node_id", ArgStr(node)), Field("why", ArgStr(why.copy()))
            )
        return due

    def note_services_dropped(self, who: Identity, why: String):
        """Counts and logs a heartbeat from `who` whose `services` list was bad and was dropped (`why` is the reader's
        reason). The heartbeat itself is still answered as one that lists no services."""
        self._extras[].mutex.lock()
        self._extras[].services_dropped += 1
        self._extras[].mutex.unlock()
        warn["dropped the services list of a heartbeat", "hostkeeper_coordinator_fleet.core"](
            Field("node_id", ArgStr(who.host_id.as_str())), Field("why", ArgStr(why.copy()))
        )

    def extras_dropped(self, fact: String) -> UInt64:
        """How many times the optional fact `fact` was dropped from a heartbeat."""
        self._extras[].mutex.lock()
        var out = self._extras[].counts.get(fact).or_else(UInt64(0))
        self._extras[].mutex.unlock()
        return out

    def extras_counts(self) -> SMap[UInt64]:
        """Every optional fact that was dropped from a heartbeat, with how many times, in the order of the names (the
        `/v1/status` route writes them)."""
        self._extras[].mutex.lock()
        var out = self._extras[].counts.copy()
        self._extras[].mutex.unlock()
        return out^

    def services_dropped(self) -> UInt64:
        """How many heartbeats had their services list dropped."""
        self._extras[].mutex.lock()
        var out = self._extras[].services_dropped
        self._extras[].mutex.unlock()
        return out

    # ---- the calls that act on the fleet ----------------------------------------------------------

    def held_halt[S: Seams](self, mut seams: S, service: String) -> Optional[UInt64]:
        """The highest generation a host the fleet keeps reports holding a halt of `service` under (`ServiceBeat.local_halt`);
        none when no host does."""
        self.lock_fleet(seams)
        var out = held_in(self._cell[].state, service)
        self.unlock_fleet()
        return out^

    def set_aside_halted[S: Seams](self, mut seams: S, service: String):
        """After a clear of `service`: sets aside the `halted` refusal each host that holds a halt of it of its own last
        reported, as `Hosts.Retry` does. The refusal says the host's halt refused the order, not that the host failed the
        version, so once the generation the clear issued lifts the halt the host is ordered the version again, without the
        `failed_here` the refusal would hold it at. A report of the halt phase is not one: it stands until `Hosts.Retry`."""
        self.lock_fleet(seams)
        var occupants = self._cell[].state.fleet.occupants_of(service)
        var refused = List[HostId]()
        for i in range(len(occupants)):
            ref host = occupants[i].host
            if not host.beat.local_halt:
                continue
            if host.beat.last_update and host.beat.last_update.value().is_halted_refusal():
                refused.append(occupants[i].id.copy())
        for i in range(len(refused)):
            self._cell[].state.set_aside(service, refused[i])
        self.unlock_fleet()

    def reconcile_services[S: Seams](self, mut seams: S):
        """Stops counting the hosts of a service they no longer belong to (what they said is kept only as what they occupy),
        after an operator changed exclusions or labels."""
        var now = self.now()
        var ops = self.ops.state()
        self.lock_fleet(seams)
        var nodes = self._cell[].state.fleet.nodes()
        var defs = self.services.defs()
        var dropped = List[String]()
        var hosts = List[HostId]()
        for i in range(len(defs)):
            for j in range(len(nodes)):
                if standing(defs[i], nodes[j].id, nodes[j].node, ops, now) == Standing.DROPPED:
                    dropped.append(defs[i].name.copy())
                    hosts.append(nodes[j].id.copy())
        for i in range(len(dropped)):
            self._cell[].state.fleet.forget_in(dropped[i], hosts[i])
        self.unlock_fleet()
