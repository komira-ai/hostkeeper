# =============================================================================
# maintenance_machine.mojo -- the pure rules of a host's turn: given the record and what happened, the next record and what to do next.
# =============================================================================
#
# The port of crates/hostkeeper-steps/src/maintenance/machine.rs (lines 1-380; docs/design/maintenance-updates.md, sections 5.2 to
# 5.4 and 5.7). No I/O and no clock: `transition` and `next_action` read and make `MaintenanceRecord`s of `maintenance_record`
# alone. The rules, as the Rust module documents them:
#   * Stage fails or defers: nothing was touched, the turn ends deferred.
#   * Drain's deadline passes (the step defers, exit 75): every drained service is put back, the one whose drain deferred included,
#     and the turn ends deferred. Any other failure from drain on (a drain, an apply, the check or a resume that fails or defers)
#     halts the turn where it is: no later step runs, no resume and never a rollback.
#   * Apply runs once per kind in the record's order. A kind that reboots records the boot id before its reboot (RebootUnderWay);
#     while the boot id read after a start is that one the turn waits; once it is another, or the kind's version is read as reached,
#     the kind is applied.
#   * Put back resumes the drained services in reverse order, then the turn ends: done, or deferred when a deferral put them back.
#   * A halted turn moves only by an operator's order, whose try the record takes: Retry lifts the halt and launches the step that
#     failed again; Put back lifts the halt, keeps its reason in `put_back` and resumes every drained service in reverse order.
#   * A repair turn (its kinds hold `Kind REPAIR`) launches no stage, drains every service and then stands halted `HELD_FOR_REPAIR`
#     in place of an apply; that halt is read from the record, never written to it; a drain that defers halts it; a Retry is refused.
#
# Deviations from the Rust:
#   * enums with data (`Launch`, `Ending`, `Action`, `Outcome`, `Event`) are structs with a `kind` Int and one static constructor per
#     variant; `Launch` holds an `Optional[ServiceName]` (a `ServiceName` has no default value) and `Launch.service_name()` reads it;
#   * the Rust tuple `(MaintenanceRecord, Action)` is `Turn`;
#   * `transition` takes the record borrowed and works on `record.copy()`; the match with guards is an `if`/`elif` chain in the
#     Rust order (a guard that fails falls through to the refusal, as `Ended` on a step that is not running does);
#   * `TransitionError.event` is a `String` (Rust `&'static str`);
#   * `Outcome` keeps the Rust name although komira's `hostkeeper_hook.Outcome` (an exit code) exists: import that one as `ExitOutcome`.
# =============================================================================

from hostkeeper_config.names import ServiceName

from hostkeeper_steps.clock import BootId
from hostkeeper_steps.maintenance_record import HELD_FOR_REPAIR, Kind, KindProgress, MaintenanceRecord, RunStep


struct Launch(Copyable, Equatable, Movable, Writable):
    """A step to launch."""

    comptime STAGE: Int = 0
    comptime DRAIN: Int = 1
    comptime APPLY: Int = 2
    comptime CHECK: Int = 3
    comptime RESUME: Int = 4
    var kind: Int
    """`STAGE`, `DRAIN`, `APPLY`, `CHECK` or `RESUME`."""
    var service: Optional[ServiceName]
    """`DRAIN` and `RESUME`: the service."""
    var apply_kind: Kind
    """`APPLY`: the kind (`Kind.linux()` for every other launch, unread)."""

    def __init__(out self, kind: Int, var service: Optional[ServiceName], apply_kind: Kind):
        self.kind = kind
        self.service = service^
        self.apply_kind = apply_kind

    @staticmethod
    def stage() -> Self:
        """The maintenance hook's `prepare`."""
        return Self(Self.STAGE, None, Kind.linux())

    @staticmethod
    def drain(var service: ServiceName) -> Self:
        """The service's `drain`."""
        return Self(Self.DRAIN, Optional[ServiceName](service^), Kind.linux())

    @staticmethod
    def apply(kind: Kind) -> Self:
        """The maintenance hook's `cutover <kind>`."""
        return Self(Self.APPLY, None, kind)

    @staticmethod
    def check() -> Self:
        """The maintenance hook's `verify`."""
        return Self(Self.CHECK, None, Kind.linux())

    @staticmethod
    def resume(var service: ServiceName) -> Self:
        """The service's `resume`."""
        return Self(Self.RESUME, Optional[ServiceName](service^), Kind.linux())

    def service_name(self) -> ServiceName:
        """The service of a `DRAIN` or `RESUME` (the caller checks `kind`)."""
        return self.service.value().copy()

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.DRAIN or self.kind == Self.RESUME:
            return self.service.value() == other.service.value()
        if self.kind == Self.APPLY:
            return self.apply_kind == other.apply_kind
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """The Rust Display: `stage`, `drain <service>`, `apply <kind>`, `check`, `resume <service>`."""
        if self.kind == Self.STAGE:
            writer.write("stage")
        elif self.kind == Self.DRAIN:
            writer.write("drain ", self.service.value())
        elif self.kind == Self.APPLY:
            writer.write("apply ", self.apply_kind)
        elif self.kind == Self.CHECK:
            writer.write("check")
        else:
            writer.write("resume ", self.service.value())


struct Ending(Copyable, Equatable, Movable, Writable):
    """How a turn ended."""

    comptime DONE: Int = 0
    comptime DEFERRED: Int = 1
    comptime HALTED: Int = 2
    var kind: Int
    var reason: String
    """`DEFERRED` and `HALTED`: why."""

    def __init__(out self, kind: Int, var reason: String):
        self.kind = kind
        self.reason = reason^

    @staticmethod
    def done() -> Self:
        """Every step ran: the host is back in service with the update applied."""
        return Self(Self.DONE, String())

    @staticmethod
    def deferred(var reason: String) -> Self:
        """Deferred, and why: the host is back in service with nothing changed."""
        return Self(Self.DEFERRED, reason^)

    @staticmethod
    def halted(var reason: String) -> Self:
        """Halted, and why: the host stays out of service and nothing more runs."""
        return Self(Self.HALTED, reason^)

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.DONE:
            return True
        return self.reason == other.reason

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """The Rust Debug: `Done`, `Deferred("why")`, `Halted("why")` (for assertion messages)."""
        if self.kind == Self.DONE:
            writer.write("Done")
        elif self.kind == Self.DEFERRED:
            writer.write('Deferred("', self.reason, '")')
        else:
            writer.write('Halted("', self.reason, '")')


struct Action(Copyable, Equatable, Movable, Writable):
    """What the sequencer does next."""

    comptime LAUNCH: Int = 0
    comptime WAIT: Int = 1
    comptime END: Int = 2
    var kind: Int
    var launch: Launch
    """`LAUNCH`: the step to launch (write the record of `Event.started()` first)."""
    var wait_kind: Kind
    """`WAIT`: the kind whose reboot is under way (`Kind.linux()` otherwise, unread)."""
    var ending: Ending
    """`END`: how the turn ended (`Ending.done()` otherwise, unread)."""

    def __init__(out self, kind: Int, var launch: Launch, wait_kind: Kind, var ending: Ending):
        self.kind = kind
        self.launch = launch^
        self.wait_kind = wait_kind
        self.ending = ending^

    @staticmethod
    def launching(var launch: Launch) -> Self:
        return Self(Self.LAUNCH, launch^, Kind.linux(), Ending.done())

    @staticmethod
    def wait(kind: Kind) -> Self:
        """Launch nothing; give the boot id read after the next start (`Event.boot_id_read`)."""
        return Self(Self.WAIT, Launch.stage(), kind, Ending.done())

    @staticmethod
    def end(var ending: Ending) -> Self:
        return Self(Self.END, Launch.stage(), Kind.linux(), ending^)

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.LAUNCH:
            return self.launch == other.launch
        if self.kind == Self.WAIT:
            return self.wait_kind == other.wait_kind
        return self.ending == other.ending

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """The Rust Display, one word each: a launch's text, `wait for the reboot of <kind>`, `done`, `deferred`, `halted`."""
        if self.kind == Self.LAUNCH:
            writer.write(self.launch)
        elif self.kind == Self.WAIT:
            writer.write("wait for the reboot of ", self.wait_kind)
        elif self.ending.kind == Ending.DONE:
            writer.write("done")
        elif self.ending.kind == Ending.DEFERRED:
            writer.write("deferred")
        else:
            writer.write("halted")


struct Outcome(Copyable, Equatable, Movable, Writable):
    """How a launched step ended."""

    comptime OK: Int = 0
    comptime FAILED: Int = 1
    comptime DEFERRED: Int = 2
    var kind: Int
    var detail: String
    """`FAILED`, `DEFERRED`: the sequencer's words (the exit code, the hook's reason), never a secret."""

    def __init__(out self, kind: Int, var detail: String):
        self.kind = kind
        self.detail = detail^

    @staticmethod
    def ok() -> Self:
        return Self(Self.OK, String())

    @staticmethod
    def failed(var detail: String) -> Self:
        return Self(Self.FAILED, detail^)

    @staticmethod
    def deferred(var detail: String) -> Self:
        return Self(Self.DEFERRED, detail^)

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.OK:
            return True
        return self.detail == other.detail

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """The Rust Debug: `Ok`, `Failed("d")`, `Deferred("d")`."""
        if self.kind == Self.OK:
            writer.write("Ok")
        elif self.kind == Self.FAILED:
            writer.write('Failed("', self.detail, '")')
        else:
            writer.write('Deferred("', self.detail, '")')


def _same_boot(a: Optional[BootId], b: Optional[BootId]) -> Bool:
    if Bool(a) != Bool(b):
        return False
    if not a:
        return True
    return a.value() == b.value()


struct Event(Copyable, Equatable, Movable, Writable):
    """What happened."""

    comptime STARTED: Int = 0
    comptime ENDED: Int = 1
    comptime REBOOT_UNDER_WAY: Int = 2
    comptime BOOT_ID_READ: Int = 3
    comptime VERSION_READ: Int = 4
    comptime RETRIED: Int = 5
    comptime PUT_BACK: Int = 6
    var kind: Int
    var outcome: Outcome
    """`ENDED`."""
    var boot: Optional[BootId]
    """`REBOOT_UNDER_WAY`, `BOOT_ID_READ`: the boot id (always set); `RETRIED`: the boot id read now, none when it cannot be read."""
    var reached: Bool
    """`VERSION_READ`: the version read is the one the kind installs."""
    var order_try: UInt64
    """`RETRIED`, `PUT_BACK`: the order's try."""

    def __init__(out self, kind: Int, var outcome: Outcome, var boot: Optional[BootId], reached: Bool, order_try: UInt64):
        self.kind = kind
        self.outcome = outcome^
        self.boot = boot^
        self.reached = reached
        self.order_try = order_try

    @staticmethod
    def started() -> Self:
        """The step of `Action.LAUNCH` is about to be launched; given again for one that did not end (a crash) it changes
        nothing."""
        return Self(Self.STARTED, Outcome.ok(), None, False, 0)

    @staticmethod
    def ended(var outcome: Outcome) -> Self:
        """The launched step ended."""
        return Self(Self.ENDED, outcome^, None, False, 0)

    @staticmethod
    def reboot_under_way(var boot: BootId) -> Self:
        """The kind being applied is about to reboot the host, which now has this boot id."""
        return Self(Self.REBOOT_UNDER_WAY, Outcome.ok(), Optional[BootId](boot^), False, 0)

    @staticmethod
    def boot_id_read(var boot: BootId) -> Self:
        """The boot id read after a start, while a reboot is under way."""
        return Self(Self.BOOT_ID_READ, Outcome.ok(), Optional[BootId](boot^), False, 0)

    @staticmethod
    def version_read(reached: Bool) -> Self:
        """The version of the kind waited for was read."""
        return Self(Self.VERSION_READ, Outcome.ok(), None, reached, 0)

    @staticmethod
    def retried(order_try: UInt64, var boot: Optional[BootId]) -> Self:
        """An operator's Retry of the halted turn."""
        return Self(Self.RETRIED, Outcome.ok(), boot^, False, order_try)

    @staticmethod
    def put_back(order_try: UInt64) -> Self:
        """An operator's Put back of the halted turn."""
        return Self(Self.PUT_BACK, Outcome.ok(), None, False, order_try)

    def name(self) -> String:
        """`started`, `ended`, `reboot under way`, `boot id read`, `version read`, `retried`, `put back`."""
        if self.kind == Self.STARTED:
            return "started"
        if self.kind == Self.ENDED:
            return "ended"
        if self.kind == Self.REBOOT_UNDER_WAY:
            return "reboot under way"
        if self.kind == Self.BOOT_ID_READ:
            return "boot id read"
        if self.kind == Self.VERSION_READ:
            return "version read"
        if self.kind == Self.RETRIED:
            return "retried"
        return "put back"

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.outcome == other.outcome
            and _same_boot(self.boot, other.boot)
            and self.reached == other.reached
            and self.order_try == other.order_try
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """The name, for assertion messages."""
        writer.write(self.name())


struct TransitionError(Copyable, Equatable, Movable, Writable):
    """An event that does not fit the record: nothing is changed."""

    var event: String
    """The event's name."""
    var at: String
    """The action the record stands at (its Display)."""

    def __init__(out self, var event: String, var at: String):
        self.event = event^
        self.at = at^

    def __eq__(self, other: Self) -> Bool:
        return self.event == other.event and self.at == other.at

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("the event ", self.event, " does not fit a maintenance turn at ", self.at)


struct Turn(Copyable, Equatable, Movable, Writable):
    """The record after an event and what to do next (the Rust tuple)."""

    var record: MaintenanceRecord
    var action: Action

    def __init__(out self, var record: MaintenanceRecord, var action: Action):
        self.record = record^
        self.action = action^

    def __eq__(self, other: Self) -> Bool:
        return self.record == other.record and self.action == other.action

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Turn(", self.record, ", ", self.action, ")")


def next_action(record: MaintenanceRecord) -> Action:
    """What to do next with the record as it stands: the step to launch (again, when it was launched and did not end), a wait,
    or the end."""
    return _settle(record.copy()).action.copy()


def transition(record: MaintenanceRecord, var event: Event) raises TransitionError -> Turn:
    """The record after `event` and what to do next; an event that does not fit the record is refused (arms in the Rust order)."""
    var settled = _settle(record.copy())
    var rec = settled.record.copy()
    var action = settled.action.copy()
    if event.kind == Event.STARTED and action.kind == Action.LAUNCH:
        if not rec.running and action.launch.kind == Launch.DRAIN:
            rec.drained.append(action.launch.service_name())
        rec.running = True
        return Turn(rec^, action^)
    if event.kind == Event.ENDED and action.kind == Action.LAUNCH and rec.running:
        return _ended(rec^, action.launch, event.outcome)
    if event.kind == Event.ENDED and action.kind == Action.WAIT and rec.running:
        return _ended(rec^, Launch.apply(action.wait_kind), event.outcome)
    if (
        event.kind == Event.REBOOT_UNDER_WAY
        and action.kind == Action.LAUNCH
        and action.launch.kind == Launch.APPLY
        and rec.running
    ):
        var kind = action.launch.apply_kind
        for i in range(len(rec.kinds)):
            if rec.kinds[i].kind == kind:
                rec.kinds[i].reboot_under_way = event.boot.copy()
        return Turn(rec^, Action.wait(kind))
    if event.kind == Event.BOOT_ID_READ and action.kind == Action.WAIT:
        var same = False
        for i in range(len(rec.kinds)):
            if rec.kinds[i].kind == action.wait_kind and _same_boot(rec.kinds[i].reboot_under_way, event.boot):
                same = True
        if same:
            return Turn(rec^, Action.wait(action.wait_kind))
        return _applied(rec^, action.wait_kind)
    if event.kind == Event.VERSION_READ and action.kind == Action.WAIT:
        if event.reached:
            return _applied(rec^, action.wait_kind)
        return Turn(rec^, Action.wait(action.wait_kind))
    if (
        event.kind == Event.RETRIED
        and action.kind == Action.END
        and action.ending.kind == Ending.HALTED
        and not rec.repairs()
    ):
        return _retried(rec^, event.order_try, event.boot.copy())
    if event.kind == Event.PUT_BACK and action.kind == Action.END and action.ending.kind == Ending.HALTED:
        return _put_back(rec^, event.order_try, action.ending.reason.copy())
    raise TransitionError(event.name(), String(action))


def _ended(var rec: MaintenanceRecord, launch: Launch, outcome: Outcome) -> Turn:
    """The record after the launched step `launch` ended with `outcome`."""
    rec.running = False
    var why = String(launch) + ": " + outcome.detail
    if outcome.kind == Outcome.OK:
        if launch.kind == Launch.STAGE or launch.kind == Launch.CHECK:
            rec.step = rec.step.following()
        elif launch.kind == Launch.APPLY:
            # A kind whose reboot is under way is applied only once the host is back on a new boot (or the new version is read).
            for i in range(len(rec.kinds)):
                if rec.kinds[i].kind == launch.apply_kind and not rec.kinds[i].reboot_under_way:
                    rec.kinds[i].applied = True
        elif launch.kind == Launch.RESUME:
            _ = rec.drained.pop()
    elif outcome.kind == Outcome.FAILED and launch.kind == Launch.STAGE:
        rec.deferred = Optional[String](why^)
        rec.step = RunStep.put_back()
    elif (
        outcome.kind == Outcome.DEFERRED
        and (launch.kind == Launch.STAGE or launch.kind == Launch.DRAIN)
        and not rec.repairs()
    ):
        # A repair turn's drain that defers halts it: the host stays cordoned.
        rec.deferred = Optional[String](why^)
        rec.step = RunStep.put_back()
    else:
        rec.halted = Optional[String](why^)
    return _settle(rec^)


def _applied(var rec: MaintenanceRecord, kind: Kind) -> Turn:
    """The record with `kind` applied, its reboot over, and what comes next."""
    for i in range(len(rec.kinds)):
        if rec.kinds[i].kind == kind:
            rec.kinds[i].applied = True
            rec.kinds[i].reboot_under_way = None
    rec.running = False
    return _settle(rec^)


def _retried(var rec: MaintenanceRecord, order_try: UInt64, boot: Optional[BootId]) -> Turn:
    """The halted record retried by the try `order_try`, the boot id read now being `boot`, and the step that failed, which comes
    next. A failed drain counted its service drained when it was launched, so it is marked running and the same drain is launched
    again. A kind whose reboot was asked in the boot the host still runs has that reboot forgotten, so that its `cutover` is
    launched again; one asked in another boot, or when the boot id cannot be read, is left to the wait."""
    rec.halted = None
    rec.order_try = order_try
    for i in range(len(rec.kinds)):
        if boot and _same_boot(rec.kinds[i].reboot_under_way, boot):
            rec.kinds[i].reboot_under_way = None
    rec.running = rec.step == RunStep.drain() and len(rec.drained) > 0
    return _settle(rec^)


def _put_back(var rec: MaintenanceRecord, order_try: UInt64, var reason: String) -> Turn:
    """The halted record put back by the try `order_try`, the halt's `reason` kept as its note: every drained service resumed
    next, in reverse order, then the end. A kind whose reboot is under way is not applied, and its reboot is no longer waited for."""
    rec.halted = None
    rec.put_back = Optional[String](reason^)
    rec.order_try = order_try
    for i in range(len(rec.kinds)):
        rec.kinds[i].reboot_under_way = None
    rec.step = RunStep.put_back()
    rec.running = False
    return _settle(rec^)


def _settle(var rec: MaintenanceRecord) -> Turn:
    """The record moved past every step with nothing left to do (a drain with no service left, an apply with every kind applied,
    a put back with nothing drained), and the action it stands at."""
    while True:
        if rec.halted:
            var halted = Action.end(Ending.halted(rec.halted.value().copy()))
            return Turn(rec^, halted^)
        var found = False
        var action = Action.end(Ending.done())
        if rec.step == RunStep.stage():
            # A repair turn stages nothing.
            if not rec.repairs():
                found = True
                action = Action.launching(Launch.stage())
        elif rec.step == RunStep.drain():
            # The service launched last while it runs, the next one otherwise.
            var at = len(rec.drained)
            if rec.running and at > 0:
                at -= 1
            if at < len(rec.services):
                found = True
                action = Action.launching(Launch.drain(rec.services[at].copy()))
        elif rec.step == RunStep.apply():
            if rec.repairs():
                # A drained repair turn is held for repair: nothing is applied.
                found = True
                action = Action.end(Ending.halted(String(HELD_FOR_REPAIR)))
            else:
                for i in range(len(rec.kinds)):
                    if not rec.kinds[i].applied:
                        found = True
                        if rec.kinds[i].reboot_under_way:
                            action = Action.wait(rec.kinds[i].kind)
                        else:
                            action = Action.launching(Launch.apply(rec.kinds[i].kind))
                        break
        elif rec.step == RunStep.check():
            found = True
            action = Action.launching(Launch.check())
        elif rec.step == RunStep.put_back():
            if len(rec.drained) > 0:
                found = True
                action = Action.launching(Launch.resume(rec.drained[len(rec.drained) - 1].copy()))
        else:
            found = True
            if rec.deferred:
                action = Action.end(Ending.deferred(rec.deferred.value().copy()))
            else:
                action = Action.end(Ending.done())
        if found:
            return Turn(rec^, action^)
        rec.step = rec.step.following()
        rec.running = False
