# =============================================================================
# maintenance_rig.mojo -- what the tests of the maintenance record, store and turn share: names, boot ids and records.
# =============================================================================
#
# The port of tests/maintenance_run/support.rs of crates/hostkeeper-steps (its `service`, `boot`, `record`, and the full /
# fresh records the golden files hold). The helpers of the machine (`on`, `run_step`, `ok_until`, `fail`, `defer`, `drain`,
# `resume`, `apply`) are added by `maintenance_machine`'s unit in this file. `scratch` is `fakes.scratch(base, name)`
# (a test takes `base` from `runtime_paths.test_tmpdir()`, the library does not import it).
#
# The machine half: the port of the rest of tests/maintenance_run/support.rs. `on` is `transition` that must fit, `run_step` launches
# the step a record stands at and ends it with an outcome, `ok_until` runs every step with `Ok` until the turn stands at an action, and
# `fail`, `defer_`, `drain`, `resume`, `apply` and `held` make the outcomes and actions the tests compare with (`defer_` because
# `defer` is a word the language may keep). They raise (a bare `raises`) where the Rust `expect`s or panics: a raise is a bug of the
# test.
#
# The records of the golden files: `full_record()` is `golden/maintenance-record/full.json` (every optional member set) and
# `fresh_record()` is `fresh.json`; the crate's Rust test of the maintenance run writes the same two records and holds their
# bytes to those files, so a test that holds `record_to_pretty` of them to the files holds the Mojo writer to the Rust one.
# `documented_json()` is the text of `documented.json`.
# =============================================================================

from hostkeeper_config.names import ServiceName

from hostkeeper_steps.clock import BootId
from hostkeeper_steps.maintenance_machine import Action, Ending, Event, Launch, Outcome, Turn, TransitionError, transition
from hostkeeper_steps.maintenance_record import (
    HELD_FOR_REPAIR,
    KindProgress,
    Kind,
    MaintenanceRecord,
    RunStep,
    MAINTENANCE_SCHEMA,
)


def service(name: String) raises -> ServiceName:
    """The service `name`; raises on a bad name (a test bug)."""
    return ServiceName.parse(name)


def services(names: List[String]) raises -> List[ServiceName]:
    """Each name as a service name."""
    var out = List[ServiceName]()
    for i in range(len(names)):
        out.append(service(names[i]))
    return out^


def boot(n: Int) raises -> BootId:
    """The boot id `boot-<n>`."""
    return BootId.new("a test", "boot-" + String(n))


def kinds_of(*kinds: Kind) -> List[Kind]:
    """The list of the kinds given (a list literal stand-in)."""
    var out = List[Kind]()
    for i in range(len(kinds)):
        out.append(kinds[i])
    return out^


def record(kinds: List[Kind], names: List[String]) raises -> MaintenanceRecord:
    """A new turn of `run-1`, order `order-1`, try 1."""
    return MaintenanceRecord.new("run-1", "order-1", UInt64(1), kinds, services(names))


def full_record() raises -> MaintenanceRecord:
    """The record of the golden file `full.json`: run-1/order-1/try 7, kinds linux (applied, reboot_under_way boot-1) and
    reboot (not applied), services a b c, drained a b, step APPLY, running, deferred "d", halted "h", put_back "p" (every
    optional member set)."""
    var kinds = List[KindProgress]()
    kinds.append(KindProgress(Kind.linux(), True, Optional[BootId](boot(1))))
    kinds.append(KindProgress.fresh(Kind.reboot()))
    var planned: List[String] = ["a", "b", "c"]
    var drained: List[String] = ["a", "b"]
    return MaintenanceRecord(
        MAINTENANCE_SCHEMA,
        "run-1",
        "order-1",
        UInt64(7),
        kinds^,
        services(planned),
        services(drained),
        RunStep.apply(),
        True,
        Optional[String]("d"),
        Optional[String]("h"),
        Optional[String]("p"),
    )


def fresh_record() raises -> MaintenanceRecord:
    """The record of `fresh.json`: `record([LINUX], ["a"])`, no optional member written."""
    var names: List[String] = ["a"]
    return record(kinds_of(Kind.linux()), names)


def documented_json() -> String:
    """The text of `documented.json` (the schema-1 record written by an older release: only required members, one unknown
    member `extra`), for a test that reads without the file."""
    return String(
        "{\n"
        '  "schema": 1,\n'
        '  "run_id": "run-7",\n'
        '  "order_id": "order-12",\n'
        '  "order_try": 2,\n'
        '  "kinds": [\n'
        '    { "kind": "linux", "applied": true },\n'
        '    { "kind": "reboot", "applied": false }\n'
        "  ],\n"
        '  "services": ["a", "b"],\n'
        '  "drained": ["a"],\n'
        '  "step": "check",\n'
        '  "running": false,\n'
        '  "extra": 1\n'
        "}"
    )



struct Stepped(Copyable, Movable):
    """What one step of a turn did: the step launched, the record after it and the next action."""

    var launch: Launch
    var record: MaintenanceRecord
    var action: Action

    def __init__(out self, var launch: Launch, var record: MaintenanceRecord, var action: Action):
        self.launch = launch^
        self.record = record^
        self.action = action^


def on(rec: MaintenanceRecord, var event: Event) raises -> Turn:
    """`event` on `rec`, which must fit (the Rust `on`)."""
    try:
        return transition(rec, event^)
    except e:
        raise Error("the event does not fit the record: " + String(e))


def refused(rec: MaintenanceRecord, var event: Event) raises -> TransitionError:
    """The refusal `transition` answers `event` with on `rec`; raises when the event is taken."""
    try:
        _ = transition(rec, event^)
    except e:
        return e^
    raise Error("the event was taken where a refusal was expected")


def run_step(rec: MaintenanceRecord, var outcome: Outcome) raises -> Stepped:
    """Launches the step `rec` stands at (`Event.started()`) and ends it with `outcome`; raises when `Started` gives no launch."""
    var started = on(rec, Event.started())
    if started.action.kind != Action.LAUNCH:
        raise Error("Started gave " + String(started.action) + ", not a launch")
    var launch = started.action.launch.copy()
    var ended = on(started.record, Event.ended(outcome^))
    return Stepped(launch^, ended.record.copy(), ended.action.copy())


def ok_until(var rec: MaintenanceRecord, at: Action) raises -> MaintenanceRecord:
    """Runs every step `rec` stands at with `Outcome.ok()` until the next action is `at` (at most 32 steps; raises when it never
    comes)."""
    for _ in range(32):
        var stepped = run_step(rec, Outcome.ok())
        rec = stepped.record.copy()
        if stepped.action == at:
            return rec^
    raise Error("the turn never stood at " + String(at))


def fail(detail: String) -> Outcome:
    """`Outcome.failed(detail)`."""
    return Outcome.failed(detail)


def defer_(detail: String) -> Outcome:
    """`Outcome.deferred(detail)`."""
    return Outcome.deferred(detail)


def drain(name: String) raises -> Action:
    """`Action.launching(Launch.drain(service(name)))`."""
    return Action.launching(Launch.drain(service(name)))


def resume(name: String) raises -> Action:
    """`Action.launching(Launch.resume(service(name)))`."""
    return Action.launching(Launch.resume(service(name)))


def apply(kind: Kind) -> Action:
    """`Action.launching(Launch.apply(kind))`."""
    return Action.launching(Launch.apply(kind))


def held() -> Action:
    """`Action.end(Ending.halted(HELD_FOR_REPAIR))`: the action of a drained repair turn."""
    return Action.end(Ending.halted(String(HELD_FOR_REPAIR)))


def launches_of(var rec: MaintenanceRecord, outcomes: List[Outcome]) raises -> List[Launch]:
    """The steps launched while each of `outcomes` ends one step in turn."""
    var out = List[Launch]()
    for i in range(len(outcomes)):
        var stepped = run_step(rec, outcomes[i].copy())
        out.append(stepped.launch.copy())
        rec = stepped.record.copy()
    return out^
