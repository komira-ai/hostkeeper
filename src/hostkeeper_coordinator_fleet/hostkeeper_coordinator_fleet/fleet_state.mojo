# =============================================================================
# fleet_state.mojo -- the fleet and what the coordinator keeps around it.
# =============================================================================
#
# The port of the part of crates/hostkeeper-coordinator/src/fleet.rs that wraps the pure `Fleet` of hostkeeper_decide
# with the coordinator's own memory: the failed reports set aside and the orders named (retries.mojo), the verdicts
# counted (verdicts.mojo), the fleet's cache of the rows of a shared store (shared.mojo), the `abort` orders queued per
# host, and the canaries that failed a release. Together with fleet_retry.rs (`retryable`, `set_aside`, `name_order`,
# `outstanding`) and fleet_autoretry.rs (`retry_by_itself`, `failing`, `failures_in_a_row`, `declined_in_a_row`). A
# `FleetState` holds the `Fleet` as `fleet`: every method of the pure fleet is called on it; the methods here are the ones
# that touch both.
#
# `record_in`, `record_named_in` and `record_outside_in` are the Rust `note` around the pure fleet's: the report set aside
# is taken out of the beat before any rule reads it, the verdict a beat reports is counted, and the try of the report set
# aside is heard, which the next order numbers past. `release_if_final` also forgets what the state keeps of the host, and
# drops its orders in the rows of a shared store.
#
# Not here, each a later step's: the remote-login-probe and full-disk-access reports (the generations of the facts are `facts`, kept in
# facts_state.mojo). What a node says of its certificate and clock, and the count of its skewed beats, are `certs`
# (host_cert.mojo): `note_node` here is the pure fleet's, whose `Node` has no `sent_unix`, and `note_cert` is the rest of the
# Rust `note_node`.
#
# Differences from the Rust:
# - the maps are `SMap`s keyed by `pair_key(host id, service)`; times are whole seconds;
# - `set_aside_all` and the like take the services as a `List[String]`;
# - the retries and the verdicts take the `Fleet` as an argument where the Rust's are methods of it.
# =============================================================================

from log import ArgStr, ArgU64, Field, info

from hostkeeper_wire import Health, HostId, Heartbeat, Outcome, RoleName, UpdateResult, Version

from hostkeeper_coordinator_store.decision import OrderRow, Rows, Writes
from hostkeeper_coordinator_store.halts import FailureAck

from hostkeeper_decide.defer import Streak
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Node
from hostkeeper_decide.ordered import SMap, pair_first, pair_key, pair_second
from hostkeeper_decide.settings import DeferBackoff, clears_by_itself

from hostkeeper_coordinator_fleet.auto_queue import AutoQueue
from hostkeeper_coordinator_fleet.clear_record import ClearQueue
from hostkeeper_coordinator_fleet.facts_state import Reported
from hostkeeper_coordinator_fleet.host_cert import CLOCK_SKEW_AFTER, HostCert, TrustedRootSaid, is_skewed
from hostkeeper_coordinator_fleet.restart_tracker import RestartTracker
from hostkeeper_coordinator_fleet.retries import (
    Aside,
    Failing,
    NamedOrder,
    Outstanding,
    Retries,
    Retryable,
    Run,
)
from hostkeeper_coordinator_fleet.shared import (
    Shared,
    drop_orders,
    row_is_new,
    take_rows,
    writes_since,
)
from hostkeeper_coordinator_fleet.verdicts import Counted, Verdicts


struct QueuedAbort(Copyable, Movable):
    """An `abort` an operator queued: the service and its order id."""

    var service: String
    var order_id: String

    def __init__(out self, var service: String, var order_id: String):
        self.service = service^
        self.order_id = order_id^


struct FailedCanary(Copyable, Movable):
    """A version a canary failed, with the node id of the canary."""

    var version: String
    var node_id: String

    def __init__(out self, var version: String, var node_id: String):
        self.version = version^
        self.node_id = node_id^


struct FleetState(Copyable, Movable):
    """What the coordinator knows of every host, and what it keeps around it."""

    var fleet: Fleet
    """The pure fleet the decision reads."""
    var retries: Retries
    """The reports set aside, the orders named and the runs of failures retried."""
    var verdicts: Verdicts
    """The verdicts counted toward an automatic rollback."""
    var shared: Shared
    """What it took in of the fleet's rows of a store other coordinators share."""
    var aborts: SMap[String]
    """The `abort` orders an operator queued, per host and service (`pair_key(host id, service)`), each with its order id:
    sent once, at the host's next heartbeat."""
    var clear_records: ClearQueue
    """The `clear_record` orders an operator queued and the verdicts of those sent (clear_record.mojo)."""
    var restarts: RestartTracker
    """The readiness restarts: windows and counts (restart_tracker.mojo)."""
    var autos: AutoQueue
    """The forces the coordinator orders by itself that wait to be sent (auto_queue.mojo)."""
    var canaries: SMap[String]
    """The canaries that failed a release, by `pair_key(service, version)`, with the node id: kept in memory only."""
    var facts: Reported
    """The facts generations daemons reported over gRPC (facts_state.mojo)."""
    var certs: SMap[HostCert]
    """What each host's last heartbeat said of its certificate, its clock and its trusted root (host_cert.mojo)."""
    var skew_after: Int
    """How far, in seconds, a heartbeat's clock may be from the coordinator's before it counts as skewed."""

    def __init__(out self, started: Int, quiet: Int):
        """A fleet state that knows no host, for a coordinator that started at `started` and orders nothing for `quiet`
        after it."""
        self.fleet = Fleet(started, quiet)
        self.retries = Retries()
        self.verdicts = Verdicts()
        self.shared = Shared()
        self.aborts = SMap[String]()
        self.clear_records = ClearQueue()
        self.restarts = RestartTracker()
        self.autos = AutoQueue()
        self.canaries = SMap[String]()
        self.facts = Reported()
        self.certs = SMap[HostCert]()
        self.skew_after = CLOCK_SKEW_AFTER

    # ---- the heartbeat -----------------------------------------------------------------

    def note_cert(mut self, id: HostId, beat: Heartbeat, var root: TrustedRootSaid, unix_now: UInt64):
        """Keeps what `beat` of the host `id`, heard when the wall clock read `unix_now`, said of its certificate, its clock
        and its trusted root. The host's count of skewed heartbeats is what it had before, plus one when the heartbeat's
        `sent_unix` is further than the skew bound from `unix_now`, either way; a heartbeat that says no time is not counted."""
        var before = UInt64(0)
        var known = self.certs.get(id.as_str())
        if known:
            before = known.value().skewed_beats
        if is_skewed(beat.sent_unix, unix_now, self.skew_after):
            before += 1
        self.certs.put(id.as_str(), HostCert(beat, root^, before))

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
        """The one place a role enters the fleet: a refusal of an order for its try alone and the report set aside are
        no word on the release, so no rule reads them as the host failing the version; the verdict the beat reports is
        counted; the pure fleet ends an order, counts a bake and a deferral, and keeps the beat."""
        var key = pair_key(id.as_str(), service)
        var refusal = Optional[UpdateResult]()
        if Bool(beat.last_update) and beat.last_update.value().is_try_refusal():
            refusal = Optional[UpdateResult](beat.last_update.take())
        var aside = self.retries.observe(key, beat)
        self.verdicts.observe(service, id, beat)
        if refusal:
            beat.last_update = refusal^
        if counted:
            self.fleet.record_named_in(service, id.copy(), role, beat^, now)
        else:
            self.fleet.record_outside_in(service, id.copy(), role, beat^, now)
        if aside:
            self.fleet.hear_try(service, id, aside.value())

    def note_node(mut self, id: HostId, var node: Node):
        """Notes that the host `id` heartbeated, as `node` says."""
        self.fleet.note_node(id.copy(), node^)

    def release_if_final(mut self, id: HostId, now: Int) -> Bool:
        """Forgets the host `id` everywhere, if its update record is final: no service it was heard for (counted or not)
        shows it updating or waiting for its promotion, and no order for it was given within `ORDER_AGE` of `now`, whether
        or not it still beats: an operator retired it. Its slot, its bake and its orders go with it, the orders in the
        rows of a shared store too (`drop_orders`), so a retiring host frees its update slot once it has finished (design
        6.1). Returns whether it was forgotten."""
        var given = List[String]()
        var orders = self.fleet.orders()
        for i in range(len(orders)):
            if pair_first(orders.key_at(i)) == id.as_str():
                given.append(orders.key_at(i))
        if not self.fleet.release_if_final(id, now):
            return False
        self.drop_orders(given, now)
        self.retries.forget_host(id)
        _ = self.certs.remove(id.as_str())
        return True

    # ---- the rows of a shared store -------------------------------------------------------

    def take_rows(mut self, rows: Rows, now: Int) -> List[OrderRow]:
        """Takes in `rows`, read under the gate at `now` (shared.mojo `take_rows`)."""
        return take_rows(self.fleet, self.shared, rows, now)

    def row_is_new(mut self, host: String, seen_unix: Int64, sent_unix: Int64, by: String) -> Bool:
        """Whether the row of `host`, which another coordinator heard, changed since this fleet took it in."""
        return row_is_new(self.shared, host, seen_unix, sent_unix, by)

    def sent_tries(self) -> SMap[UInt64]:
        """The tries no longer outstanding, as memory has them: what `writes_since` compares."""
        return self.fleet.sent_tries()

    def drop_orders(mut self, keys: List[String], now: Int):
        """Notes that the orders of `keys` (`pair_key(host id, service)`), which memory drops at `now`, end in the rows
        too, once the rows were read."""
        drop_orders(self.fleet, self.shared, keys, now)

    def writes_since(self, seen_rows: List[OrderRow], sent: SMap[UInt64], now: Int, now_unix: Int64) -> Writes:
        """What a decision writes back of the orders and tries (shared.mojo `writes_since`)."""
        return writes_since(self.fleet, seen_rows, sent, now, now_unix)

    # ---- the reports set aside ----------------------------------------------------------

    def retryable(self, service: String, id: HostId) -> Optional[Retryable]:
        """The failed report of `service` the host `id` last made, with whether it is set aside already: the report its
        last heartbeat kept, counted or not, if it is a failure, else the one set aside, if its last heartbeat kept none.
        None when there is neither, when the fleet keeps no word of the service from the host, and when the host runs the
        version it failed (a halt after its switch): ordered again, it would be up to date, and a force is what repairs
        it."""
        var held = self.fleet.occupant(service, id)
        if not held:
            return Optional[Retryable]()
        var host = held.take()
        if host.beat.last_update:
            var report = host.beat.last_update.value().copy()
            var runs = host.beat.health != Health.ABSENT and host.beat.version == report.target
            if report.outcome == Outcome.FAILED and not runs:
                return Optional[Retryable](Retryable(report^, False))
            return Optional[Retryable]()
        var aside = self.set_aside_of(service, id)
        if not aside:
            return Optional[Retryable]()
        return Optional[Retryable](Retryable(aside.take(), True))

    def set_aside(mut self, service: String, id: HostId):
        """Sets aside the failed report of `service` the host `id` last made, so no rule reads it from now on, if its
        last heartbeat kept one (`retryable`)."""
        var report = self.fleet.take_failed_report(service, id)
        if not report:
            return
        var key = pair_key(id.as_str(), service)
        var at = self.retries.failing.find(key)
        if at >= 0:
            var run = self.retries.failing.value_at(at)
            run.next_is_new = True
            self.retries.failing.set_at(at, run^)
        self.retries.set_aside.put(key, Aside(report.take()))

    def set_aside_all(mut self, services: List[String], id: HostId):
        """Sets aside the failed report of each of `services` the host `id` last made."""
        for i in range(len(services)):
            self.set_aside(services[i], id)

    def set_aside_of(self, service: String, id: HostId) -> Optional[UpdateResult]:
        """The report of `service` set aside for the host `id`, if one is."""
        var held = self.retries.set_aside.get(pair_key(id.as_str(), service))
        if not held:
            return Optional[UpdateResult]()
        var aside = held.take()
        return Optional[UpdateResult](aside.report.copy())

    def name_order(mut self, service: String, id: HostId, target: Version, var order_id: String):
        """Notes the id of the update or install of `service` to `target` the host `id` was just ordered, which
        `outstanding` shows. An order given while a report that names no try is set aside, with a try other than the first
        given since, makes that report, heard again, the new order's verdict."""
        var key = pair_key(id.as_str(), service)
        var order = self.fleet.order_of(service, id)
        var given = Optional[UInt64]()
        if order:
            given = Optional[UInt64](order.value().order_try)
        var at = self.retries.set_aside.find(key)
        if at >= 0:
            var aside = self.retries.set_aside.value_at(at)
            if not aside.first_try:
                aside.first_try = Optional[UInt64](given.or_else(0))
            var first = aside.first_try.value()
            var differs = not given or given.value() != first
            aside.started = aside.started or (not aside.report.order_try and differs)
            self.retries.set_aside.set_at(at, aside^)
        self.retries.named.put(key, NamedOrder(target.copy(), order_id^))

    def outstanding(self, service: String, id: HostId, now: Int) -> Optional[Outstanding]:
        """The order of `service` the host `id` was given and has not answered at `now`, if one is outstanding."""
        var held = self.fleet.order_of(service, id)
        if not held:
            return Optional[Outstanding]()
        var order = held.take()
        if not self.fleet.order_holds(id, order, now):
            return Optional[Outstanding]()
        var order_id = Optional[String]()
        var named = self.retries.named.get(pair_key(id.as_str(), service))
        if named and not order.uninstall and named.value().target == order.target:
            order_id = Optional[String](named.value().order_id.copy())
        if order.uninstall:
            order_id = order.uninstall.copy()
        return Optional[Outstanding](Outstanding(order_id^, order.order_try, order.target.copy(), Bool(order.uninstall)))

    # ---- the automatic retry ----------------------------------------------------------------

    def retry_by_itself(mut self, service: String, id: HostId, backoff: DeferBackoff, now: Int) -> Bool:
        """Notes the report of `service` the host `id`'s last counted beat kept, heard at `now`, and, when it is a failure
        the host can clear by itself and `backoff` has passed since it was heard, sets it aside so the host is ordered
        again. True when it set it aside."""
        var key = pair_key(id.as_str(), service)
        var held = self.fleet.get_in(service, id)
        if not held:
            return False
        var host = held.take()
        if not host.beat.last_update:
            return False
        var report = host.beat.last_update.value().copy()
        var runs = host.beat.health != Health.ABSENT and host.beat.version == report.target
        if runs or not clears_by_itself(report):
            _ = self.retries.failing.remove(key)
            return False
        var failing = Failing(report.target.copy(), now, report.copy())
        var at = self.retries.failing.find(key)
        if at >= 0:
            failing = self.retries.failing.value_at(at)
            if failing.target != report.target:
                failing = Failing(report.target.copy(), now, report.copy())
        if failing.next_is_new or failing.report != report:
            if failing.failures < UInt32.max:
                failing.failures += 1
            failing.at = now
            failing.report = report.copy()
            failing.next_is_new = False
        var due = failing.at + backoff.wait(Int(failing.failures), 0)
        if now < due:
            self.retries.failing.put(key, failing^)
            return False
        failing.next_is_new = True
        var failures = failing.failures
        self.retries.failing.put(key, failing^)
        self.set_aside(service, id)
        var reason = String("none")
        if report.reason:
            reason = report.reason.value().as_str()
        info["a failure the host can clear by itself was set aside: the host is ordered again", "hostkeeper_coordinator_fleet.fleet_state"](
            Field("service", ArgStr(service.copy())),
            Field("node_id", ArgStr(id.as_str())),
            Field("target", ArgStr(report.target.as_str())),
            Field("reason", ArgStr(reason^)),
            Field("failures", ArgU64(UInt64(failures))),
        )
        return True

    def failing(self, service: String, id: HostId) -> Optional[Run]:
        """The run of failures of `service` the host `id` is in, while the coordinator retries it: its last failure is
        set aside, and the host has not reported another outcome since."""
        var held = self.retries.failing.get(pair_key(id.as_str(), service))
        if not held:
            return Optional[Run]()
        var run = held.take()
        if not run.next_is_new:
            return Optional[Run]()
        return Optional[Run](Run(run.report.copy(), run.failures))

    def declined_in_a_row(self, service: String, id: HostId, target: Version) -> Optional[Streak]:
        """The reason the host `id` declined `target` of `service` for, and how many times in a row it gave it, if it
        declined `target`."""
        return self.fleet.streak_of(service, id, target)

    def failures_in_a_row(self, service: String, id: HostId) -> Optional[UInt32]:
        """How many failures in a row of `service` the host `id` has had, if it is in a run."""
        var held = self.retries.failing.get(pair_key(id.as_str(), service))
        if not held:
            return Optional[UInt32]()
        return Optional[UInt32](held.take().failures)

    # ---- the verdicts ----------------------------------------------------------------------

    def verdicts_of(self, service: String, version: Version) -> List[Counted]:
        """The release failures of `service` about `version` heard since the start, each once: the host and its report."""
        return self.verdicts.of(service, version)

    def counted_of(self, service: String) -> List[Counted]:
        """Every verdict of `service` counted."""
        return self.verdicts.all_of(service)

    def restore_verdict(mut self, service: String, id: HostId, var report: UpdateResult):
        """Counts again a verdict counted before a restart."""
        self.verdicts.restore(service, id, report^)

    def keep_verdicts_of(mut self, service: String, version: Version, acked: List[FailureAck]):
        """Forgets the verdicts of `service` about any version but `version`, its desired one, and those `acked`
        acknowledges."""
        self.verdicts.keep_only(service, version, acked)

    # ---- the queued aborts, the failed canaries ------------------------------------------------

    def queue_abort(mut self, id: HostId, service: String, var order_id: String):
        """Queues an `abort` of `service` for the host `id` as the order `order_id`, unless one is queued for them
        already: the first stands, so asking twice sends one abort."""
        var key = pair_key(id.as_str(), service)
        if not self.aborts.contains(key):
            self.aborts.put(key, order_id^)

    def take_abort(mut self, id: HostId) -> Optional[QueuedAbort]:
        """Takes an `abort` queued for the host `id`, the first by service name: the service and its order id. Taken, it is
        not sent again."""
        var keys = self.aborts.keys()
        for i in range(len(keys)):
            if pair_first(keys[i]) == id.as_str():
                var order_id = self.aborts.get(keys[i]).value().copy()
                _ = self.aborts.remove(keys[i])
                return Optional[QueuedAbort](QueuedAbort(pair_second(keys[i]), order_id^))
        return Optional[QueuedAbort]()

    def note_failed_canary(mut self, service: String, version: Version, node_id: String):
        """Notes that the canary `node_id` failed the release of `version` of `service`; a later canary failing the same
        version replaces it."""
        self.canaries.put(pair_key(service, version.as_str()), node_id)

    def failed_canaries(self, service: String) -> List[FailedCanary]:
        """The canaries that failed a release of `service`: each version, by its text, with the node id of the canary that
        failed it."""
        var out = List[FailedCanary]()
        for i in range(len(self.canaries)):
            if pair_first(self.canaries.key_at(i)) == service:
                out.append(FailedCanary(pair_second(self.canaries.key_at(i)), self.canaries.value_at(i)))
        return out^

