# =============================================================================
# executor.mojo -- the executor: one order of the coordinator, decoded into a verb and handed to the verb's module.
# =============================================================================
#
# The port of `Daemon` of crates/hostkeeper-daemon/src/executor.rs (lines 630-958): `Daemon.order` takes one order of the
# coordinator, decodes it into a `Verb` and hands it to the verb's module (`verbs_*`), which answers with a `Reply`;
# `Daemon.status` reports what the daemon holds for each service (nothing on the host serves it); `Daemon.abort` runs what
# the coordinator's `abort` order runs. A coordinator's `clear_record` order is dispatched before anything reads the
# service's step record, so a record that does not read is no bar to the order that clears it.
#
# The executor only dispatches: each verb is one module with one function taking the shared `Ctx` and its typed arguments.
#
# Deviations from the Rust:
#   * `Daemon[P]` is a handle: its copies share the context (every shared field of `Ctx` is a handle), the table of
#     the coordinator's aborts (behind an `ArcPointer` and a `SpinMutex`) and the end of the daemon. The Rust `Drop for Daemon`
#     (which sets the stop flag of the dead-men) and `Drop for Watchers` (which joins the watchers) are the destructor of
#     `_StopOnDrop`, which only the `Daemon` holds (a thread body holds a `Ctx[P]`, never a `Daemon`, R18): when the last
#     copy of the `Daemon` is gone the dead-men are told to end and every watcher is stopped and waited for.
#   * `ctx` is a public field (the tests read `daemon.ctx.locks`); `Daemon::ctx()` has no method of its name.
#   * The builders `keeping_versions`, `with_stores` and `with_alerts` consume the daemon and give it back (`var self`), as the
#     Rust ones do, forwarding to the builders of `Ctx`.
#   * `Verb::try_from(order)` is `Verb.decode`, which raises `BadOrder`; the `Ok(Verb::Abort(..))` arm is the `ABORT` kind.
#   * `with_maintenance_crash_gate` and `with_unix_clock` forward to the builders of `Ctx` (the maintenance state is a handle:
#     every copy of the daemon shares it); `resume_maintenance` is the Rust `impl Daemon` of maintenance_run.rs.
#   * The table of the aborts keeps the service names and their last try in two lists searched by name (as the service locks
#     do), where Rust has a `BTreeMap`; the `Mutex` of Rust (a poisoned one is read through) is a `SpinMutex`.
#   * `status` merges the three lists of service names with `merge_names` (sorted, no repeat), where Rust fills a `BTreeMap`;
#     the tombstones come from `placed.json`'s `tombstone_services`, and a name that is not a service name is left out.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_config.names import ServiceName
from hostkeeper_observe.observer import Observer
from hostkeeper_proto.agent import Order
from hostkeeper_steps.deadman import StopFlag
from hostkeeper_steps.record_store import CrashGate

from hostkeeper_daemon_maintenance.runs import Driven
from hostkeeper_daemon_maintenance.unix_source import UnixSource

from hostkeeper_daemon.alerts import ALERT_INTERRUPTED, ALERT_UNSTOPPABLE, AlertSink
from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.installed import CURRENT, linked_version, merge_names, service_dirs
from hostkeeper_daemon.maintenance_port import resume_maintenance as resume_turn
from hostkeeper_daemon.observer import observe
from hostkeeper_daemon.order_types import SELF_SERVICE, HookedVerb
from hostkeeper_daemon.pin_gate import cleared, gate
from hostkeeper_daemon.ports import DaemonPorts, Dirs, StoreSeam
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import DaemonStatus, RecordState, Refused, Reply, ServiceStatus, StatusError
from hostkeeper_daemon.selfupdate import run as selfupdate_run
from hostkeeper_daemon.selfupdate_consts import binary_dir
from hostkeeper_daemon.verb import Verb
from hostkeeper_daemon.verbs_abort import Aborted, abort as abort_service, run as abort_run
from hostkeeper_daemon.verbs_clear_halt import Heard, Lifted, clear_halt as lift_halt, heard, run as clear_halt_run
from hostkeeper_daemon.verbs_clear_record import run as clear_record_run
from hostkeeper_daemon.verbs_force import run as force_run
from hostkeeper_daemon.verbs_maintain import run as maintain_run
from hostkeeper_daemon.verbs_uninstall import run as uninstall_run
from hostkeeper_daemon.verbs_update import force_rollback, install, run as update_run
from hostkeeper_daemon.watchers import Watchers


struct _AbortTry(Copyable, Movable):
    """The last coordinator's `abort` of one service: its order, its try, and its answer once it has one."""

    var order_id: String
    var order_try: UInt64
    var answer: Optional[Reply]
    """`None` while the abort is under way."""

    def __init__(out self, order_id: String, order_try: UInt64, var answer: Optional[Reply]):
        self.order_id = order_id.copy()
        self.order_try = order_try
        self.answer = answer^


struct _AbortTable(Movable):
    """The last coordinator's `abort` of each service, by try: a resend is answered from it."""

    var lock: SpinMutex
    var names: List[String]
    var tries: List[_AbortTry]

    def __init__(out self):
        self.lock = SpinMutex()
        self.names = List[String]()
        self.tries = List[_AbortTry]()


struct _StopOnDrop(Movable):
    """The end of the daemon: held by the `Daemon` only, so that when its last copy is gone the dead-men are told to end and every
    watcher is stopped and waited for (Rust: `Drop for Daemon` and `Drop for Watchers`)."""

    var stop: StopFlag
    var watchers: Watchers

    def __init__(out self, var stop: StopFlag, var watchers: Watchers):
        self.stop = stop^
        self.watchers = watchers^

    def __deinit__(deinit self):
        self.stop.request()
        self.watchers.end_all()


def _find_name(names: List[String], name: String) -> Int:
    """Where `name` is in `names`, or -1."""
    for i in range(len(names)):
        if names[i] == name:
            return i
    return -1


struct Daemon[P: DaemonPorts](Copyable, Movable):
    """The daemon: one per host. A handle: copies share state; the last copy to end ends the dead-men and the watchers."""

    var ctx: Ctx[Self.P]
    """What every verb works with."""
    var _aborts: ArcPointer[_AbortTable]
    var _life: ArcPointer[_StopOnDrop]

    def __init__(out self, config: DaemonConfig, dirs: Dirs, var ports: Self.P, own_version: HostkeeperVersion):
        var made = Ctx[Self.P](config, dirs, ports^, own_version)
        var life = _StopOnDrop(made.stop_flag(), made.watchers.copy())
        self.ctx = made^
        self._aborts = ArcPointer[_AbortTable](_AbortTable())
        self._life = ArcPointer[_StopOnDrop](life^)

    def keeping_versions(var self, versions: UInt64) -> Self:
        """The same daemon, its prunes keeping the newest `versions` whole versions of a service besides `current`, `previous`,
        the pin and what the records use, in place of the default of four: `--keep-versions`."""
        self.ctx = self.ctx^.keeping(versions)
        return self^

    def with_stores(var self, var seam: StoreSeam) -> Self:
        """The same daemon, every step record store it makes changed by `seam` as it is made: the seam of the tests that stop the
        daemon at a write of a record, or fail one."""
        self.ctx = self.ctx^.with_stores(seam^)
        return self^

    def with_alerts(var self, var sink: AlertSink) -> Self:
        """The same daemon, its alerts sent to `sink` in place of standard error: the seam of the tests that read what the daemon
        alerted."""
        self.ctx = self.ctx^.with_alerts(sink^)
        return self^

    def with_maintenance_crash_gate(var self, gate: CrashGate) -> Self:
        """The same daemon, its maintenance run record stopped wherever `gate` says: the seam of the tests that crash the turn."""
        self.ctx = self.ctx^.with_maintenance_crash_gate(gate)
        return self^

    def with_unix_clock(var self, var unix: UnixSource) -> Self:
        """The same daemon, drain deadlines told in `unix`'s seconds."""
        self.ctx = self.ctx^.with_unix_clock(unix^)
        return self^

    def resume_maintenance(self) -> Optional[Driven]:
        """The maintenance turn the run record holds, resumed from where it stands to its end or a wait for a reboot; none when
        there is none to resume."""
        return resume_turn(self.ctx)

    def observer(self) -> Observer[Self.P.Manager, Self.P.Process, Self.P.Health, Self.P.Expected]:
        """The observer of the installed services."""
        return self.ctx.ports.observer_port()

    def order(self, order: Order) -> Reply:
        """One order of the coordinator. A malformed order is refused naming its field, before any lock is taken."""
        var verb: Verb
        try:
            verb = Verb.decode(order)
        except bad:
            return Reply.refused(Refusal.INVALID_ORDER, String(bad))
        if verb.kind == Verb.ABORT:
            return self._abort_order(verb.service.value(), order.order_id, order.try_)
        return self.execute(verb^)

    def _abort_order(self, service: ServiceName, order_id: String, order_try: UInt64) -> Reply:
        """A coordinator's `abort`, the order `order_id`'s try `order_try`: a resend of that order and try is answered from the
        first answer (`Running` while it is under way) and stops nothing more; another order, or another try, is a new abort."""
        var name = service.as_str()
        self._aborts[].lock.lock()
        var at = _find_name(self._aborts[].names, name)
        if at >= 0:
            var same = self._aborts[].tries[at].order_id == order_id and self._aborts[].tries[at].order_try == order_try
            if same:
                var answer = self._aborts[].tries[at].answer.copy()
                self._aborts[].lock.unlock()
                if answer:
                    return answer.value().resent_copy()
                return Reply.running()
        var under_way = _AbortTry(order_id, order_try, Optional[Reply]())
        if at >= 0:
            self._aborts[].tries[at] = under_way^
        else:
            self._aborts[].names.append(name.copy())
            self._aborts[].tries.append(under_way^)
        self._aborts[].lock.unlock()
        var reply = self.execute(Verb.abort(service.copy()))
        var answered = _AbortTry(order_id, order_try, Optional[Reply](reply.copy()))
        self._aborts[].lock.lock()
        # The name was entered before the abort ran and no name is ever taken out, so it is found.
        at = _find_name(self._aborts[].names, name)
        self._aborts[].tries[at] = answered^
        self._aborts[].lock.unlock()
        return reply^

    def abort(self, service: ServiceName) raises Refused -> Aborted:
        """`abort` (design sections 6.3 and 8.5): stops the service's running step and ends its update `Finished{Halt}`, taking
        neither the service's lock nor the step lock, as the coordinator's order does."""
        return abort_service(self.ctx, service)

    def clear_halt(self, service: ServiceName, generation: UInt64) raises Refused -> Lifted:
        """`clear_halt` (design sections 5.4 and 6.2): lifts the service's halt for a halt generation strictly above the one it
        is held under."""
        return lift_halt(self.ctx, service, generation)

    def heard_halt(self, service: ServiceName, before: Optional[UInt64], generation: UInt64) raises Refused -> Heard:
        """A heartbeat reply named `generation` as the halt generation of `service`, after `before` in the reply before it
        (`verbs_clear_halt.heard`)."""
        return heard(self.ctx, service, before, generation)

    def execute(self, var verb: Verb) -> Reply:
        """One verb. A step that could not be stopped is an alert (`unstoppable_unit`): its service stays locked and its record
        `running`, and every hooked order of the service, the same update's resend included, is `busy` until `abort` clears it.
        Any other hooked order that stops without a verdict, whatever its reason, is an alert too (`order_interrupted`), with its
        service, its reason and what failed: the coordinator keeps only the reason, so this line is where the host says why (a
        switch that could not relink, a launcher that failed). A pinned service's orders are held next, before any lock
        (`pin_gate.gate`)."""
        var hooked = verb.hooked_service()
        if hooked:
            var held = self.ctx.locks.holder(hooked.value())
            if held and held.value().stuck:
                return Reply.refused(
                    Refusal.BUSY,
                    "a step of "
                    + hooked.value().as_str()
                    + " that could not be stopped holds it, for "
                    + String(held.value().holder),
                )
        var pin = gate(self.ctx, verb)
        if pin.held:
            return pin.held.take()
        var reply = self._dispatch(verb^)
        cleared(self.ctx, pin.clears, reply)
        if reply.kind == Reply.INTERRUPTED:
            if reply.cause == Refusal.UNSTOPPED:
                self.ctx.alert(String(ALERT_UNSTOPPABLE), reply.detail)
            elif hooked:
                self.ctx.alert(
                    String(ALERT_INTERRUPTED),
                    "service=" + hooked.value().as_str() + ": " + reply.cause.token() + ": " + reply.detail,
                )
        return reply^

    def _dispatch(self, var verb: Verb) -> Reply:
        """The module of the verb: a self-update of `hostkeeper` goes to `selfupdate`, every other hooked order to `verbs_update`."""
        if verb.kind == Verb.UPDATE or verb.kind == Verb.INSTALL or verb.kind == Verb.FORCE_ROLLBACK:
            if verb.hooked.value().service.as_str() == SELF_SERVICE:
                var kind = HookedVerb.UPDATE
                if verb.kind == Verb.INSTALL:
                    kind = HookedVerb.INSTALL
                elif verb.kind == Verb.FORCE_ROLLBACK:
                    kind = HookedVerb.FORCE_ROLLBACK
                return selfupdate_run(self.ctx, kind, verb.hooked.take())
            if verb.kind == Verb.UPDATE:
                return update_run(self.ctx, verb.hooked.value())
            if verb.kind == Verb.FORCE_ROLLBACK:
                return force_rollback(self.ctx, verb.hooked.value())
            return install(self.ctx, verb.hooked.value())
        if verb.kind == Verb.UNINSTALL:
            return uninstall_run(self.ctx, verb.unhooked.value())
        if verb.kind == Verb.FORCE:
            return force_run(self.ctx, verb.forced.value())
        if verb.kind == Verb.ABORT:
            return abort_run(self.ctx, verb.service.value())
        if verb.kind == Verb.CLEAR_HALT:
            return clear_halt_run(self.ctx, verb.service.value(), verb.halt_generation)
        if verb.kind == Verb.CLEAR_RECORD:
            return clear_record_run(self.ctx, verb.service.value())
        return maintain_run(self.ctx, verb.maintained.value())

    def status(self) raises StatusError -> DaemonStatus:
        """What the daemon holds about every service with a package directory, a state directory or a tombstone. A `placed.json`
        that cannot be read shows no tombstone (every order of a service is refused while it cannot be read). Each service with a
        `current` is observed (`observer.observe`); the read takes no service lock and no step lock, so it does not wait for a
        running step."""
        var packages: List[ServiceName]
        try:
            packages = service_dirs(self.ctx.dirs.packages)
        except source:
            raise StatusError(self.ctx.dirs.packages, source)
        var state: List[ServiceName]
        try:
            state = service_dirs(self.ctx.dirs.state)
        except source:
            raise StatusError(self.ctx.dirs.state, source)
        var tombstones = List[String]()
        try:
            tombstones = self.ctx.placer().store().load().tombstone_services()
        except:
            pass
        var tombstoned = List[ServiceName]()
        for tombstone in tombstones:
            try:
                tombstoned.append(ServiceName.parse(tombstone))
            except:
                pass
        var names = merge_names(merge_names(packages, state), tombstoned)
        var binaries = binary_dir(self.ctx.dirs.state)
        var services = List[ServiceStatus]()
        for i in range(len(names)):
            var service = names[i].copy()
            var holder = self.ctx.locks.holder(service)
            var record = RecordState.read(self.ctx.store(service))
            var gone = _find_name(tombstones, service.as_str()) >= 0
            var halt = Optional[UInt64]()
            try:
                halt = Optional[UInt64](self.ctx.halts.get(service))
            except:
                pass
            var running = linked_version(self.ctx.dirs.packages, service, String(CURRENT))
            var stuck = Bool(holder) and holder.value().stuck
            var lifecycle = self.ctx.lifecycle_of(service, gone, holder, record)
            var uninstall = self.ctx.last_uninstall(service)
            var observation = observe(
                self.ctx.ports.observer_port(), self.ctx.dirs.packages, binaries, self.ctx.own_version, service
            )
            services.append(
                ServiceStatus(
                    service^,
                    running^,
                    halt,
                    Bool(holder),
                    stuck,
                    record^,
                    lifecycle,
                    uninstall^,
                    observation^,
                )
            )
        return DaemonStatus(self.ctx.own_version, services^)
