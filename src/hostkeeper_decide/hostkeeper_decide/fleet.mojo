# =============================================================================
# fleet.mojo -- the fleet: what the coordinator knows of every host, as the decision reads it.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/fleet.rs and of its parts fleet_orders.rs,
# fleet_groups.rs and the reads of moving.rs. A `Fleet` holds, per host, the node (what any heartbeat
# of the host says) and, per service, the last heartbeat of each host (the hosts the service counts,
# and `outside` ones it no longer counts: excluded, dropped by a selector, or moved); the orders given
# and the tries heard and sent; the bakes, the deferrals and the hosts found settled; the operator's
# marks; the moves; the picks; and the cluster of packages. A time is a count of seconds since the
# coordinator started, always an argument. Iteration over a map is in key order, as Rust's `BTreeMap`:
# the counted hosts of a service before the outside ones.
#
# What the coordinator's service layer adds around it is not here: the shared store of the rows
# (`fleet_shared.rs`: `quiet_until` is none, so the quiet start is `started + quiet`), the verdicts,
# the retries by the host and by the coordinator (`fleet_retry.rs`, `fleet_autoretry.rs`), the
# facts, the remote-login probes, the full-disk-access reports and the queues of records to clear.
# The mutators the tests and the decision's callers make are: `record_in`, `record_named_in`,
# `record_outside_in` (with the effects of `note`: a try refusal taken out of the beat, an order ended
# by a report, the bake counted, the deferral noted, the highest try kept), `order`,
# `order_uninstall`, `note_node`, `set_marks`, `set_quiet`, `set_live_rollouts`, `drop_in`,
# `release_if_final`, `regroup` and the moves.
# =============================================================================

from hostkeeper_wire import (
    HostId,
    Health,
    Heartbeat,
    Outcome,
    Platform,
    RoleName,
    UpdateResult,
    Version,
)

from hostkeeper_decide.assignment import (
    Placement,
    assigned,
    effective_min_version,
)
from hostkeeper_decide.bake import Bake, Found
from hostkeeper_decide.book import Order, OrderBook
from hostkeeper_decide.cluster import Cluster, ClusterEntry
from hostkeeper_decide.consts import (
    DOWN_AFTER,
    ORDER_AGE,
    SILENT_UPDATE_AFTER,
    sat_add,
    sat_sub,
)
from hostkeeper_decide.defer import Defers, Streak
from hostkeeper_decide.host import Host, Node
from hostkeeper_decide.marks import Marks, HoldMark, halt_key, holding
from hostkeeper_decide.moves import Moves
from hostkeeper_decide.ordered import (
    SMap,
    SSet,
    pair_first,
    pair_key,
    pair_second,
)
from hostkeeper_decide.picks_state import Picks
from hostkeeper_decide.rollouts import Rollout
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.settings import DeferBackoff, GroupName


def id_of(text: String) -> HostId:
    """The `HostId` of a key of the fleet's maps, which came from one."""
    return HostId(_checked=text)


struct HostEntry(Copyable, Movable):
    """A host of a service and what the service heard of it: one item of `hosts_of`, `occupants_of`."""

    var id: HostId
    """The host."""
    var host: Host
    """What was heard."""

    def __init__(out self, var id: HostId, var host: Host):
        self.id = id^
        self.host = host^


def _later(a: Optional[UInt64], b: Optional[UInt64]) -> Optional[UInt64]:
    """The larger of two optional numbers, a number beating none (`Option::max`)."""
    if not a:
        return b
    if not b:
        return a
    if b.value() > a.value():
        return b
    return a


def _latest(a: Optional[Int], b: Optional[Int]) -> Optional[Int]:
    """The larger of two optional times, a time beating none."""
    if not a:
        return b
    if not b:
        return a
    if b.value() > a.value():
        return b
    return a


def _remove_host(mut maps: SMap[SMap[Host]], service: String, id: HostId):
    """Removes the record of the host `id` under `service`, if any."""
    var s = maps.find(service)
    if s < 0:
        return
    var inner = maps.value_at(s)
    if inner.remove(id.as_str()):
        maps.set_at(s, inner^)


def _put_host(mut maps: SMap[SMap[Host]], service: String, id: HostId, var host: Host):
    """Sets the record of the host `id` under `service`."""
    var s = maps.find(service)
    if s < 0:
        var inner = SMap[Host]()
        inner.put(id.as_str(), host^)
        maps.put(service, inner^)
        return
    var inner = maps.value_at(s)
    inner.put(id.as_str(), host^)
    maps.set_at(s, inner^)


def _regroup(mut maps: SMap[SMap[Host]], id: HostId, group: String):
    """Sets the role of the host `id` to `group` in every service's record of it."""
    for i in range(len(maps)):
        var inner = maps.value_at(i)
        var host = inner.get(id.as_str())
        if host:
            var kept = host.take()
            kept.role = group.copy()
            inner.put(id.as_str(), kept^)
            maps.set_at(i, inner^)


def _in_flight(maps: SMap[SMap[Host]], id: HostId) -> Bool:
    """Whether any service's record of the host `id` says it is updating or waits for a promotion."""
    for i in range(len(maps)):
        var host = maps.value_at(i).get(id.as_str())
        if host and (Bool(host.value().beat.updating) or host.value().beat.promotion_pending):
            return True
    return False


def _forget_host(mut maps: SMap[SMap[Host]], id: HostId):
    """Removes the host `id` from every service's records."""
    for i in range(len(maps)):
        var inner = maps.value_at(i)
        if inner.remove(id.as_str()):
            maps.set_at(i, inner^)


def _updating_besides(maps: SMap[SMap[Host]], service: String, id: HostId, now: Int) -> Bool:
    """Whether the host `id` is updating a service of `maps` other than `service`."""
    for i in range(len(maps)):
        if maps.key_at(i) == service:
            continue
        var host = maps.value_at(i).get(id.as_str())
        if host and host.value().is_updating(now):
            return True
    return False


struct NodeEntry(Copyable, Movable):
    """A host and its node: one item of `nodes`."""

    var id: HostId
    """The host."""
    var node: Node
    """What any heartbeat of it said."""

    def __init__(out self, var id: HostId, var node: Node):
        self.id = id^
        self.node = node^


struct Fleet(Copyable, Movable):
    """What the coordinator knows of every host."""

    var _started: Int
    var _quiet: Int
    var _live_rollouts: Int
    var _nodes: SMap[Node]
    """Keyed by host id."""
    var _hosts: SMap[SMap[Host]]
    """Keyed by service, then host id: the hosts the service counts."""
    var _outside: SMap[SMap[Host]]
    """The same shape: the hosts the service no longer counts. A host is in `_hosts` or `_outside` for a service,
    never both."""
    var _book: OrderBook
    """The orders given and the tries, each keyed by `pair_key(host id, service)`."""
    var _bake: SMap[Bake]
    """Keyed by `pair_key(service, host id)`."""
    var _found: Found
    var _defers: Defers
    var _marks: Marks
    var store_lost: Bool
    """Whether the store was lost: the fleet is quiet."""
    var picks: Picks
    """What the fleet keeps to pick a build for a host."""
    var moves: Moves
    """The moves under way."""
    var _cluster: Cluster
    var _quiet_until: Optional[Int]
    """Until when the fleet is quiet after a gap in the beats, once a store's rows said it; none before."""

    def __init__(out self, started: Int, quiet: Int):
        """A fleet that started at `started`, quiet for `quiet` seconds after."""
        self._started = started
        self._quiet = quiet
        self._live_rollouts = 1
        self._nodes = SMap[Node]()
        self._hosts = SMap[SMap[Host]]()
        self._outside = SMap[SMap[Host]]()
        self._book = OrderBook()
        self._bake = SMap[Bake]()
        self._found = Found()
        self._defers = Defers()
        self._marks = Marks()
        self.store_lost = False
        self.picks = Picks()
        self.moves = Moves()
        self._cluster = Cluster()
        self._quiet_until = Optional[Int]()

    # ---- settings ------------------------------------------------------------------

    def set_quiet(mut self, quiet: Int):
        """Sets how long the fleet is quiet after it started."""
        self._quiet = quiet

    def set_live_rollouts(mut self, n: Int):
        """Sets how many services may have a live rollout at once."""
        self._live_rollouts = n

    def live_rollouts(self) -> Int:
        """How many services may have a live rollout at once."""
        return self._live_rollouts

    def started(self) -> Int:
        """When the coordinator started."""
        return self._started

    def is_quiet(self, now: Int) -> Bool:
        """Whether the coordinator is quiet at `now`: the store was lost, or less than the quiet start has passed."""
        if self.store_lost:
            return True
        if self._quiet_until:
            return now < self._quiet_until.value()
        return now < sat_add(self._started, self._quiet)

    def set_quiet_until(mut self, until: Optional[Int]):
        """Sets until when the fleet is quiet after a gap in the beats, as the rows of a shared store say it; once set,
        it and not the start decides `is_quiet`."""
        self._quiet_until = until.copy()

    def quiet_until(self) -> Optional[Int]:
        """Until when the rows said the fleet is quiet; none before the rows were read."""
        return self._quiet_until.copy()

    def set_marks(mut self, var marks: Marks):
        """Replaces the operator's marks, keeping the mode the fleet was in."""
        self._marks = marks.in_mode_of(self._marks)

    def set_group_mode(mut self, on: Bool):
        """Reads the marks as in group mode when `on`, from the next `set_marks` on."""
        self._marks.group_mode = on

    def in_group_mode(self) -> Bool:
        """Whether the coordinator is in group mode, as of the last refresh of the marks."""
        return self._marks.group_mode

    def marks(self) -> Marks:
        """A copy of the marks the fleet decides by."""
        return self._marks.copy()

    # ---- the marks -------------------------------------------------------------------

    def rollout_of(self, service: String) -> Optional[Rollout]:
        """Where the update plan of `service` stands."""
        return self._marks.rollouts.get(service)

    def rollout_in(self, def_: ServiceDef) -> Optional[Rollout]:
        """Where the update plan of `def_` stands: its group's, for a service made for a group."""
        if not def_.scope:
            return self.rollout_of(def_.name)
        var group = def_.scope.value().group.as_str()
        var packages = self._marks.group_rollouts.get(group)
        if not packages:
            return Optional[Rollout]()
        return packages.value().get(def_.name)

    def halt_holds(
        self, group: Optional[String], service: String, desired: Optional[Version], id: Optional[HostId]
    ) -> Bool:
        """Whether the halt of `service` in `group` (none: the service's own) holds every host while `desired` is its
        desired version, or, given `id`, holds that host (`Marks.halt_holds`)."""
        var node_id = Optional[String]()
        if id:
            node_id = Optional[String](id.value().as_str())
        return self._marks.halt_holds(group, service, desired, node_id)

    def is_stopped(self, service: String, version: Version) -> Bool:
        """Whether a halt of `service` holds every host at `version`, or `version` is marked bad."""
        if self.halt_holds(Optional[String](), service, Optional[Version](version.copy()), Optional[HostId]()):
            return True
        return self._marks.is_bad(service, version)

    def is_stopped_in(self, def_: ServiceDef, version: Version) -> Bool:
        """Whether a halt of `def_` (its group's, for a service made for a group) holds every host of it at `version`,
        or `version` of it is marked bad (in every group alike): its plan orders no one."""
        var group = Optional[String]()
        if def_.scope:
            group = Optional[String](def_.scope.value().group.as_str())
        if self.halt_holds(group, def_.name, Optional[Version](version.copy()), Optional[HostId]()):
            return True
        return self._marks.is_bad(def_.name, version)

    def halts_host_in(self, def_: ServiceDef, desired: Optional[Version], id: HostId) -> Bool:
        """Whether the halt of `def_` holds the host `id` while `desired` is its desired version."""
        var group = Optional[String]()
        if def_.scope:
            group = Optional[String](def_.scope.value().group.as_str())
        return self.halt_holds(group, def_.name, desired.copy(), Optional[HostId](id.copy()))

    def bad_versions(self, service: String) -> List[Version]:
        """The versions of `service` marked bad: in every group alike."""
        var bad = self._marks.bad.get(service)
        if not bad:
            return List[Version]()
        return bad.value().copy()

    def is_acked(self, service: String, id: HostId, version: Version) -> Bool:
        """Whether an operator acknowledged the failure of `version` on the host `id` for `service`."""
        var acked = self._marks.acked.get(service)
        return Bool(acked) and acked.value().contains(pair_key(id.as_str(), version.as_str()))

    def is_forced(self, service: String, id: HostId) -> Bool:
        """Whether the standing force of `service` orders the host `id`."""
        var hosts = self._marks.forced.get(service)
        return Bool(hosts) and hosts.value().contains(id.as_str())

    def is_forced_in(self, def_: ServiceDef, id: HostId) -> Bool:
        """Whether the standing force of `def_` orders the host `id`: its group's, for a service made for a group."""
        if not def_.scope:
            return self.is_forced(def_.name, id)
        var packages = self._marks.group_forced.get(def_.scope.value().group.as_str())
        if not packages:
            return False
        var hosts = packages.value().get(def_.name)
        return Bool(hosts) and hosts.value().contains(id.as_str())

    def in_maintenance(self, id: HostId) -> Bool:
        """Whether the host `id` is in its turn of a maintenance run."""
        return self._marks.in_maintenance.contains(id.as_str())

    def cordoned_for_repair(self, id: HostId) -> Bool:
        """Whether a repair run cordons the host `id`."""
        return self._marks.cordoned_for_repair.contains(id.as_str())

    def live_limit(self, def_: ServiceDef) -> Int:
        """How many services may have a live rollout at once for `def_`: the coordinator's `--live-rollouts`, which its
        group's policy can only lower."""
        if def_.scope and def_.scope.value().live_rollouts:
            var own = def_.scope.value().live_rollouts.value()
            if own < self._live_rollouts:
                return own
        return self._live_rollouts

    def is_excluded(self, service: String, id: HostId) -> Bool:
        """Whether an operator excluded the host `id` from `service`."""
        return self._marks.excluded.contains(pair_key(service, id.as_str()))

    def uninstall_order(self, service: String, id: HostId) -> Optional[String]:
        """The order id of the uninstall intent of `service` for the host `id`, if it has one."""
        var entries = self._marks.assignments.get(service)
        if not entries:
            return Optional[String]()
        return entries.value().uninstall_order(id.as_str())

    def is_held(self, service: String, id: HostId) -> Bool:
        """Whether an operator holds `service` on the host `id`."""
        var role = self.role_in(service, id)
        return len(holding(self._marks.holds, service, id.as_str(), role)) > 0

    def placement(self, service: String, id: HostId) -> Placement:
        """The host `id` as the rules of an assignment see it."""
        return Placement(id.as_str(), self.role_in(service, id), self._marks.labels.get(id.as_str()))

    def is_assigned(self, def_: ServiceDef, id: HostId) -> Bool:
        """Whether `def_` is assigned to the host `id`."""
        return assigned(def_, self._marks.assignments.get(def_.name), self.placement(def_.name, id))

    def min_version(self, def_: ServiceDef, id: HostId) -> Optional[Version]:
        """The minimum version of `def_` for the host `id`."""
        return effective_min_version(def_, self._marks.assignments.get(def_.name), self.placement(def_.name, id))

    # ---- the cluster ----------------------------------------

    def cluster(self) -> Cluster:
        """A copy of the packages of every group at the last take of the lock."""
        return self._cluster.copy()

    def set_cluster(mut self, var entries: List[ClusterEntry], now: Int):
        """Keeps `entries` as the cluster, at `now`."""
        self._cluster = self._cluster.refreshed(entries^, now)

    # ---- nodes and hosts -----------------------------------------------------------------

    def note_node(mut self, id: HostId, var node: Node):
        """Keeps what a heartbeat said of the host `id` as a whole."""
        self._nodes.put(id.as_str(), node^)

    def node(self, id: HostId) -> Optional[Node]:
        """The node of the host `id`, if any heartbeat of it was heard."""
        return self._nodes.get(id.as_str())

    def node_ids(self) -> List[HostId]:
        """Every host with a node, in id order."""
        var out = List[HostId]()
        for i in range(len(self._nodes)):
            out.append(id_of(self._nodes.key_at(i)))
        return out^

    def nodes(self) -> List[NodeEntry]:
        """Every host with its node, in id order (fleet.rs `nodes`)."""
        var out = List[NodeEntry]()
        for i in range(len(self._nodes)):
            out.append(NodeEntry(id_of(self._nodes.key_at(i)), self._nodes.value_at(i)))
        return out^

    def platform_of(self, service: String, id: HostId) -> Optional[Platform]:
        """The platform of the host `id`: its node's, else the one its heartbeat of `service` named."""
        var node = self._nodes.get(id.as_str())
        if node:
            return Optional[Platform](node.value().platform)
        var host = self.get_in(service, id)
        if host:
            return Optional[Platform](host.value().beat.platform)
        return Optional[Platform]()

    def lists(self, id: HostId, service: String) -> Bool:
        """Whether the host's last beat listed `service`."""
        var node = self._nodes.get(id.as_str())
        return Bool(node) and node.value().announced.contains(service)

    def announced(self, id: HostId, feature: String) -> Bool:
        """Whether the host's agent announced `feature`."""
        var node = self._nodes.get(id.as_str())
        return Bool(node) and node.value().has_feature(feature)

    def get_in(self, service: String, id: HostId) -> Optional[Host]:
        """The last heartbeat of the host `id` for `service`, when the service counts the host."""
        var s = self._hosts.find(service)
        if s < 0:
            return Optional[Host]()
        return self._hosts.value_at(s).get(id.as_str())

    def hosts_of(self, service: String) -> List[HostEntry]:
        """The hosts `service` counts, in id order."""
        var out = List[HostEntry]()
        var s = self._hosts.find(service)
        if s < 0:
            return out^
        var inner = self._hosts.value_at(s)
        for i in range(len(inner)):
            out.append(HostEntry(id_of(inner.key_at(i)), inner.value_at(i)))
        return out^

    def occupants_of(self, service: String) -> List[HostEntry]:
        """The hosts `service` heard of: the ones it counts, then the outside ones."""
        var out = self.hosts_of(service)
        var s = self._outside.find(service)
        if s < 0:
            return out^
        var inner = self._outside.value_at(s)
        for i in range(len(inner)):
            out.append(HostEntry(id_of(inner.key_at(i)), inner.value_at(i)))
        return out^

    def occupant(self, service: String, id: HostId) -> Optional[Host]:
        """The host `id` as `service` heard it, counted or not (the counted record first)."""
        var counted = self.get_in(service, id)
        if counted:
            return counted^
        var s = self._outside.find(service)
        if s < 0:
            return Optional[Host]()
        return self._outside.value_at(s).get(id.as_str())

    def role_in(self, service: String, id: HostId) -> String:
        """The role of the host `id`: its node's, else the one `service` recorded it under, else empty."""
        var node = self._nodes.get(id.as_str())
        if node:
            return node.value().role.copy()
        var host = self.occupant(service, id)
        if host:
            return host.value().role.copy()
        return String()

    def _in_group_of(self, def_: ServiceDef, id: HostId) -> Bool:
        """Whether the node `id` is in the group of `def_`, or `def_` is made for none."""
        if not def_.scope:
            return True
        var node = self._nodes.get(id.as_str())
        return Bool(node) and node.value().role == def_.scope.value().group.as_str()

    def occupants_in(self, def_: ServiceDef) -> List[HostEntry]:
        """`occupants_of` for `def_`: the hosts of its group alone, for a service made for one."""
        var out = List[HostEntry]()
        var all = self.occupants_of(def_.name)
        for i in range(len(all)):
            if self._in_group_of(def_, all[i].id):
                out.append(all[i].copy())
        return out^

    def is_up(self, service: String, id: HostId, host: Host, now: Int) -> Bool:
        """Whether the host is up (`Host.is_up`) and no order of the service stands for it."""
        return host.is_up(now) and not self.is_ordered(service, id, now)

    def bake_beats(self, service: String, id: HostId, version: Version) -> Int:
        """How many healthy beats the host `id` has sent of `service` at `version` in a row."""
        var bake = self._bake.get(pair_key(service, id.as_str()))
        if bake and bake.value().target == version:
            return bake.value().beats
        return 0

    def is_baking(self, service: String, id: HostId, host: Host, version: Version, need: Int, now: Int) -> Bool:
        """Whether the host runs `version` and is live but has sent fewer than `need` healthy beats of it."""
        return host.is_live(now) and host.beat.version == version and self.bake_beats(service, id, version) < need

    def deferred_until(self, service: String, id: HostId, target: Version, backoff: DeferBackoff) -> Optional[Int]:
        """When the wait of the host and service ends, if the host declined `target`."""
        return self._defers.until(id, service, target, backoff)

    def found_at(self, service: String, id: HostId, version: Version) -> Bool:
        """Whether the host was found settled at `version` of `service` and has not moved since."""
        return self._found.at(service, id, version)

    # ---- the heartbeat -------------------------------------------------------------------

    def record_in(mut self, service: String, id: HostId, role: RoleName, var beat: Heartbeat, now: Int):
        """Records the heartbeat `beat` of the host `id` for `service`, counted, at `now`."""
        self.record_named_in(service, id, role.name(), beat^, now)

    def record_named_in(mut self, service: String, id: HostId, role: String, var beat: Heartbeat, now: Int):
        """`record_in` with the role as text."""
        self._note(service, id, role, beat^, now, True)

    def record_outside_in(mut self, service: String, id: HostId, role: String, var beat: Heartbeat, now: Int):
        """Records the heartbeat of a host `service` no longer counts, at `now`."""
        self._note(service, id, role, beat^, now, False)

    def _note(mut self, service: String, id: HostId, role: String, var beat: Heartbeat, now: Int, counted: Bool):
        """Notes one heartbeat. A refusal of an order for its try alone is no word on the release: it is taken out of the
        beat, so no rule reads it as the host failing the version, and it only moves the try. An order ends when the
        host reports updating, runs the target (not absent), failed the target, reports the uninstall's order id, defers
        the target or refuses the try; the bake count, the deferral and the highest try heard are kept."""
        var key = pair_key(id.as_str(), service)
        var refusal = Optional[UpdateResult]()
        if Bool(beat.last_update) and beat.last_update.value().is_try_refusal():
            refusal = beat.last_update.copy()
            beat.last_update = Optional[UpdateResult]()
        var had_order = self._book.orders.contains(key)
        var deferred_order = False
        var held = self._book.orders.get(key)
        if held:
            var order = held.value().copy()
            if Bool(beat.deferred) and beat.deferred.value().target == order.target:
                deferred_order = True
            var ended = False
            if not order.uninstall:
                if beat.version == order.target and beat.health != Health.ABSENT:
                    ended = True
                if beat.last_update:
                    var report = beat.last_update.value().copy()
                    if report.outcome == Outcome.FAILED and report.target == order.target:
                        ended = True
            elif Bool(beat.last_update) and Bool(beat.last_update.value().order_id):
                ended = beat.last_update.value().order_id.value().as_str() == order.uninstall.value()
            var refused = False
            if refusal:
                var asked = refusal.value().order_try
                refused = not asked or asked.value() == order.order_try
            if Bool(beat.updating) or ended or deferred_order or refused:
                _ = self._book.orders.remove(key)
                self._book.no_longer_outstanding(key, order.order_try)
        var first = not self.occupant(service, id) and not had_order
        self._found.observe(service, id, beat, first)
        var baking = pair_key(service, id.as_str())
        var bake = Bake.after(self._bake.get(baking), beat, now)
        if bake:
            self._bake.put(baking, bake.value().copy())
        else:
            _ = self._bake.remove(baking)
        self._defers.observe(id, service, beat, deferred_order, now)
        var heard = Optional[UInt64]()
        if beat.last_update:
            heard = _later(heard, beat.last_update.value().order_try)
        if refusal:
            heard = _later(heard, refusal.value().order_try)
        heard = _later(heard, beat.record_try)
        if heard:
            self._book.hear(key, heard.value())
        var record = Host(role.copy(), beat^, now)
        if counted:
            _remove_host(self._outside, service, id)
            _put_host(self._hosts, service, id, record^)
        else:
            _remove_host(self._hosts, service, id)
            _put_host(self._outside, service, id, record^)

    def hear_try(mut self, service: String, id: HostId, order_try: UInt64):
        """Notes that the host said it holds the try `order_try` for `service`; the highest stands, and the next order
        numbers past it."""
        self._book.hear(pair_key(id.as_str(), service), order_try)

    def order_of(self, service: String, id: HostId) -> Optional[Order]:
        """The order of `service` the host `id` was given and has not ended, aged out or not."""
        return self._book.orders.get(pair_key(id.as_str(), service))

    def orders(self) -> SMap[Order]:
        """Every order not ended, each keyed by `pair_key(host id, service)`."""
        return self._book.orders.copy()

    def set_orders(mut self, var orders: SMap[Order]):
        """Replaces every order, each keyed by `pair_key(host id, service)`."""
        self._book.orders = orders^

    def sent_tries(self) -> SMap[UInt64]:
        """The highest try of the orders no longer outstanding, each keyed by `pair_key(host id, service)`."""
        return self._book.sent.copy()

    def keep_sent(mut self, service: String, id: HostId, order_try: UInt64):
        """Notes that the order of `service` of the try `order_try` to the host `id` is no longer outstanding; the
        highest stands."""
        self._book.no_longer_outstanding(pair_key(id.as_str(), service), order_try)

    def clear_bakes(mut self):
        """Forgets every bake."""
        self._bake = SMap[Bake]()

    def put_bake(mut self, service: String, id: HostId, var bake: Bake):
        """Keeps `bake` as the bake of the host `id` for `service`."""
        self._bake.put(pair_key(service, id.as_str()), bake^)

    def streak_of(self, service: String, id: HostId, target: Version) -> Optional[Streak]:
        """The reason the host declined `target` of `service` for, and how many episodes in a row gave it, if it did."""
        return self._defers.streak(id, service, target)

    def forget_in(mut self, service: String, id: HostId):
        """Stops counting the host `id` for `service`: its record moves out of the service's hosts, to be kept as what
        the host still occupies until its own beats or the order's age release it."""
        var s = self._hosts.find(service)
        if s < 0:
            return
        var held = self._hosts.value_at(s).get(id.as_str())
        if not held:
            return
        _remove_host(self._hosts, service, id)
        _put_host(self._outside, service, id, held.take())

    def take_failed_report(mut self, service: String, id: HostId) -> Optional[UpdateResult]:
        """Takes the failed report out of the last heartbeat of the host `id` for `service` (counted or not), if it
        kept one."""
        var held = self.occupant(service, id)
        if not held:
            return Optional[UpdateResult]()
        var host = held.take()
        if not host.beat.last_update:
            return Optional[UpdateResult]()
        if host.beat.last_update.value().outcome != Outcome.FAILED:
            return Optional[UpdateResult]()
        var report = host.beat.last_update.take()
        var counted = Bool(self.get_in(service, id))
        if counted:
            _put_host(self._hosts, service, id, host^)
        else:
            _put_host(self._outside, service, id, host^)
        return report^

    def drop_in(mut self, service: String, id: HostId):
        """Drops everything kept of the host `id` for `service`: its records, its order and its bake."""
        _remove_host(self._hosts, service, id)
        _remove_host(self._outside, service, id)
        _ = self._book.orders.remove(pair_key(id.as_str(), service))
        _ = self._bake.remove(pair_key(service, id.as_str()))
        self._found.forget(service, id)

    def regroup(mut self, id: HostId, group: String):
        """Puts the host `id` in the group `group` in every record of it: its node and what each service last heard of
        it, counted or not."""
        var node = self._nodes.get(id.as_str())
        if node:
            var kept = node.take()
            kept.role = group.copy()
            self._nodes.put(id.as_str(), kept^)
        _regroup(self._hosts, id, group)
        _regroup(self._outside, id, group)

    def release_if_final(mut self, id: HostId, now: Int) -> Bool:
        """Forgets the host `id` everywhere when nothing of it is in flight: no record says it is updating or waits
        for a promotion, and no order is younger than `ORDER_AGE`. Whether it did."""
        if _in_flight(self._hosts, id) or _in_flight(self._outside, id):
            return False
        for i in range(len(self._book.orders)):
            var key = self._book.orders.key_at(i)
            if pair_first(key) == id.as_str() and sat_sub(now, self._book.orders.value_at(i).at) < ORDER_AGE:
                return False
        _forget_host(self._hosts, id)
        _forget_host(self._outside, id)
        var keys = self._book.orders.keys()
        for i in range(len(keys)):
            if pair_first(keys[i]) == id.as_str():
                _ = self._book.orders.remove(keys[i])
        var baked = self._bake.keys()
        for i in range(len(baked)):
            if pair_second(baked[i]) == id.as_str():
                _ = self._bake.remove(baked[i])
        self._found.forget_host(id)
        _ = self._nodes.remove(id.as_str())
        self.picks.forget(id.as_str())
        return True

    # ---- orders -------------------------------------------------------------------------

    def order(mut self, service: String, id: HostId, var target: Version, now: Int):
        """Notes an update or install order of `target` to the host `id` at `now`, as the service layer does under its
        lock."""
        self._note_order(service, id, target^, Optional[String](), now)

    def order_uninstall(mut self, service: String, id: HostId, var running: Version, var order_id: String, now: Int):
        """Notes an uninstall order of `service` to the host `id`, which runs `running`, at `now`."""
        self._note_order(service, id, running^, Optional[String](order_id^), now)

    def _note_order(mut self, service: String, id: HostId, var target: Version, var uninstall: Optional[String], now: Int):
        var key = pair_key(id.as_str(), service)
        self._found.forget(service, id)
        var held = self._book.orders.get(key)
        if self.is_ordered(service, id, now) and Bool(held):
            var same = held.value().target == target
            var kind = Bool(held.value().uninstall) == Bool(uninstall)
            if same and kind:
                if not uninstall or held.value().uninstall.value() == uninstall.value():
                    return
        var tried = self._book.order_try(key, target, Bool(uninstall), now)
        self._book.orders.put(key, Order(target^, now, uninstall^, tried))
        if held:
            self._book.no_longer_outstanding(key, held.value().order_try)

    def next_try(self, service: String, id: HostId) -> UInt64:
        """The try the next order of `service` to the host `id` carries: one past the highest heard or sent."""
        return self._book.next_try(pair_key(id.as_str(), service))

    def order_try(self, service: String, id: HostId, target: Version, uninstall: Bool, now: Int) -> UInt64:
        """The try an order of `target` to the host `id` carries now (`OrderBook.order_try`)."""
        return self._book.order_try(pair_key(id.as_str(), service), target, uninstall, now)

    def _last_heard(self, id: HostId) -> Optional[Int]:
        """When the host `id` was last heard of, on any service or as a node."""
        var last = Optional[Int]()
        var node = self._nodes.get(id.as_str())
        if node:
            last = Optional[Int](node.value().seen)
        last = _latest(last, self._last_seen_in(self._hosts, id))
        return _latest(last, self._last_seen_in(self._outside, id))

    def _last_seen_in(self, maps: SMap[SMap[Host]], id: HostId) -> Optional[Int]:
        var last = Optional[Int]()
        for i in range(len(maps)):
            var host = maps.value_at(i).get(id.as_str())
            if host:
                last = _latest(last, Optional[Int](host.value().seen))
        return last

    def silence(self, id: HostId, now: Int) -> Optional[Int]:
        """How long the host `id` has been silent at `now`; none when it was never heard of."""
        var seen = self._last_heard(id)
        if not seen:
            return Optional[Int]()
        return Optional[Int](sat_sub(now, seen.value()))

    def order_holds(self, id: HostId, order: Order, now: Int) -> Bool:
        """Whether `order` still holds its slot: it is younger than `ORDER_AGE`, or its host has been silent for at
        least `DOWN_AFTER` and less than `SILENT_UPDATE_AFTER`. A host never heard of holds it by age alone."""
        if sat_sub(now, order.at) < ORDER_AGE:
            return True
        var silent = self.silence(id, now)
        return Bool(silent) and silent.value() >= DOWN_AFTER and silent.value() < SILENT_UPDATE_AFTER

    def is_ordered(self, service: String, id: HostId, now: Int) -> Bool:
        """Whether an order of `service` stands for the host `id`."""
        var held = self._book.orders.get(pair_key(id.as_str(), service))
        return Bool(held) and self.order_holds(id, held.value(), now)

    def order_is_live(self, service: String, id: HostId, now: Int) -> Bool:
        """Whether the order of `service` to the host `id` makes the service's rollout live: the pair is not held, the
        order holds, and it is younger than `SILENT_UPDATE_AFTER`."""
        if self.is_held(service, id):
            return False
        var held = self._book.orders.get(pair_key(id.as_str(), service))
        if not held:
            return False
        return self.order_holds(id, held.value(), now) and sat_sub(now, held.value().at) < SILENT_UPDATE_AFTER

    def ordered_unseen(self, service: String, now: Int) -> List[HostId]:
        """The hosts with an order of `service` that holds and that `service` heard nothing of, in id order."""
        var out = List[HostId]()
        for i in range(len(self._book.orders)):
            var key = self._book.orders.key_at(i)
            if pair_second(key) != service:
                continue
            var id = id_of(pair_first(key))
            if self.order_holds(id, self._book.orders.value_at(i), now) and not self.occupant(service, id):
                out.append(id^)
        return out^

    def ordered_unseen_in(self, def_: ServiceDef, now: Int) -> List[HostId]:
        """`ordered_unseen` for `def_`: the hosts of its group alone, for a service made for one."""
        var out = List[HostId]()
        var all = self.ordered_unseen(def_.name, now)
        for i in range(len(all)):
            if self._in_group_of(def_, all[i]):
                out.append(all[i].copy())
        return out^

    def is_busy_besides(self, service: String, id: HostId, now: Int) -> Bool:
        """Whether the host `id` is busy with another service: it is updating one (a record outside the count too,
        while the host is moving), or an order of another service holds."""
        if _updating_besides(self._hosts, service, id, now):
            return True
        if self.is_moving(id) and _updating_besides(self._outside, service, id, now):
            return True
        for i in range(len(self._book.orders)):
            var key = self._book.orders.key_at(i)
            if pair_first(key) == id.as_str() and pair_second(key) != service:
                if self.order_holds(id, self._book.orders.value_at(i), now):
                    return True
        return False

    def holds_slot(self, service: String, id: HostId, host: Host, now: Int) -> Bool:
        """Whether the host holds an update slot of `service`: for a host the service excludes only a running update or
        a pending promotion, else also a failure while not healthy; an order that holds counts too."""
        var held = host.holds_slot_at(now)
        if self.is_excluded(service, id):
            held = host.is_updating(now) or host.is_promoting(now)
        return held or self.is_ordered(service, id, now)

    # ---- the moves -----------------------------------------------------------------------

    def is_moving(self, id: HostId) -> Bool:
        """Whether the host `id` is moving into a group."""
        return self.moves.moves.contains(id.as_str())

    def waits_to_move(self, id: HostId) -> Bool:
        """Whether the host `id` is moving and not yet admitted."""
        var held = self.moves.moves.get(id.as_str())
        return Bool(held) and not held.value().admitted

    def holds_moving(self, id: HostId) -> Bool:
        """Whether the move holds the host `id`: not yet admitted, or its facts are pending."""
        if self.waits_to_move(id):
            return True
        var held = self.moves.moves.get(id.as_str())
        return Bool(held) and held.value().facts_pending

    def is_admitted(self, id: HostId) -> Bool:
        """Whether the host `id` is moving and admitted."""
        var held = self.moves.moves.get(id.as_str())
        return Bool(held) and Bool(held.value().admitted)

    def admitted_at(self, def_: ServiceDef, id: HostId) -> Optional[Version]:
        """The version of `def_` the host `id` was admitted to, when it moves into the group of `def_`."""
        var held = self.moves.moves.get(id.as_str())
        if not held or not def_.scope:
            return Optional[Version]()
        if held.value().to != def_.scope.value().group or not held.value().admitted:
            return Optional[Version]()
        return held.value().admitted.value().get(def_.name)

    def uninstalls_listed(self, id: HostId) -> Bool:
        """Whether the host `id` lists a service it has an uninstall intent for that is neither held nor excluded."""
        var node = self._nodes.get(id.as_str())
        if not node:
            return False
        var announced = node.value().announced.keys()
        for i in range(len(announced)):
            if (
                Bool(self.uninstall_order(announced[i], id))
                and not self.is_held(announced[i], id)
                and not self.is_excluded(announced[i], id)
            ):
                return True
        return False

    def uninstalls_pending(self, services: Services, id: HostId) -> Bool:
        """Whether a service no role runs on has an uninstall intent for the host `id` that the host lists and that is
        neither held nor excluded."""
        for i in range(len(services)):
            var def_ = services.def_at(i)
            if not def_.roles.is_empty():
                continue
            if (
                Bool(self.uninstall_order(def_.name, id))
                and self.lists(id, def_.name)
                and not self.is_held(def_.name, id)
                and not self.is_excluded(def_.name, id)
            ):
                return True
        return False
