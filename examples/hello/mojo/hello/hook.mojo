# =============================================================================
# hello/hook.mojo -- the update hook: `hello update-hook <step> [<artifact>]
# --params <file>`.
# =============================================================================
#
# Port of examples/hello/src/hook.rs, hook/args.rs and hook/steps.rs, on the
# contract of komira's `hostkeeper_hook`. Exit 0 is success, 1 failure, 75
# deferred (with `retry_after_secs`), 2 a command line the hook cannot read (76,
# halt, is never used: nothing here is beyond repair). The last line of
# standard output is always one JSON object (`hostkeeper_hook.Report`) and
# nothing is printed after it; log text goes to standard error.
#
# Two slots, `a` and `b`, run the same unit template one at a time on one
# port. A slot runs only while its marker `<record_dir>/slots/<slot>` exists, so
# a stopped slot is not started again at boot or by the unit's restart. An
# update starts the idle slot (the daemon has already pointed `current` at the
# new version, so the slot runs it) and stops the serving one: a restart, with
# no hand-off.
#
# Every change to the record or to the units passes a kill point first
# (`KillPoints`): nothing in the program; in the tests, the conformance
# harness's gate, which stops the step at the point it names, as a kill would.
# (`hostkeeper_hook.Gate` cannot stop a step that runs in the test's own
# process: its `point` neither raises nor answers.)
# =============================================================================

from std.os.path import isdir, isfile

from hostkeeper_hook import StatFn, Step, TARGET_VERSION_KEY

from hello.failure import (
    EXIT_DEFERRED,
    Failure,
    Why,
    detailed,
    release_report,
)
from hello.ports import Answer, Probe, Runner
from hello.record import (
    ACTIVE,
    CUTOVER,
    NEXT,
    PREPARED,
    VERIFIED,
    Record,
    Slot,
    keys,
)
from hello.settings import Settings, Units, read_settings
from hostkeeper_hook import Report

comptime PARKED = -1
"""The code of the `Failure` that stops a step at a kill point; never an
exit status."""

comptime RETRY_AFTER_SECS = 2
"""`verify` asks to be run again after this many seconds when the server does
not answer."""

comptime EXIT_NOT_LOADED = 5
"""What `systemctl stop` exits with for a unit that is not loaded: nothing to
stop."""

comptime SYSTEMCTL = "/usr/bin/systemctl"
comptime LAUNCHCTL = "/bin/launchctl"

comptime DEB_PROGRAM = "usr/lib/hello/hello"
"""Where hello's `.deb` installs its program, from `/`."""

comptime PKG_PROGRAM = "Library/Application Support/hello/bin/hello"
"""Where hello's `.pkg` installs its program, from `/`."""


def staged_program(artifact: String, units: Units) -> String:
    """The program of the staged release `artifact`, the release argument of
    `prepare`: `bin/hello` of an unpacked archive; in the daemon's version
    directory of a native package, which holds the package's tree in `tree/`,
    the program where the platform's package installs it."""
    var tree = artifact + "/tree"
    if isdir(tree):
        if units == Units.SYSTEMD:
            return tree + "/" + DEB_PROGRAM
        return tree + "/" + PKG_PROGRAM
    return artifact + "/bin/hello"


def step_named(word: String) -> Optional[Step]:
    """The step `word` names: one of the six of hello's hook."""
    var steps: List[Step] = [
        Step.PREPARE,
        Step.CUTOVER,
        Step.VERIFY,
        Step.ROLLBACK,
        Step.CLEANUP,
        Step.UNINSTALL,
    ]
    for i in range(len(steps)):
        if steps[i].name() == word:
            return Optional[Step](steps[i])
    return None


struct StepCall(Movable):
    """A parsed step command line: `<step> [<artifact>] [--params <file>]`."""

    var step: Step
    var artifact: String
    """The staged release directory: given to `prepare` and to no other step."""
    var params: Optional[String]

    def __init__(out self, step: Step, var artifact: String, var params: Optional[String]):
        self.step = step
        self.artifact = artifact^
        self.params = params^


def parse_call(args: List[String]) raises Failure -> StepCall:
    """Reads the arguments from the step on; a refusal is a usage failure."""
    if len(args) == 0:
        raise Failure.usage("no step given")
    var named = step_named(args[0])
    if not named:
        raise Failure.usage('unknown step "' + args[0] + '"')
    var step = named.value()
    var artifact: Optional[String] = None
    var params: Optional[String] = None
    var i = 1
    while i < len(args):
        if args[i] == "--params":
            if i + 1 >= len(args):
                raise Failure.usage("--params needs a file")
            if params:
                raise Failure.usage("--params given twice")
            params = Optional[String](args[i + 1])
            i += 2
        elif step == Step.PREPARE and not artifact:
            artifact = Optional[String](args[i])
            i += 1
        else:
            raise Failure.usage('unexpected argument "' + args[i] + '"')
    if step == Step.PREPARE and not artifact:
        raise Failure.usage("prepare needs the staged release directory")
    return StepCall(step, artifact.or_else(String()), params^)


trait KillPoints(Movable, Deinitable):
    """Where a step may be killed: before each change it makes."""

    def stop_here(mut self) -> Bool:
        """Passes one kill point: True when the step is to stop at it, as a
        process killed there would."""
        ...


struct NoKillPoints(KillPoints, Movable):
    """`KillPoints` on the machine: a step stops at none."""

    def __init__(out self):
        pass

    def stop_here(mut self) -> Bool:
        return False


@fieldwise_init
struct HookEnd(Copyable, Movable):
    """How a run of the hook ended: the exit status, standard output (the
    report line) and standard error (the log); or `parked`, stopped at a kill
    point with nothing on standard output and no exit status."""

    var code: Int
    var stdout: String
    var stderr: String
    var parked: Bool


struct Hook[R: Runner, P: Probe, G: KillPoints](Movable):
    """The hook over its ports: the commands it runs, the server it asks and
    the kill points it passes."""

    var runner: Self.R
    var probe: Self.P
    var gate: Self.G
    var log: String
    """The standard error of the run in progress."""

    def __init__(out self, var runner: Self.R, var probe: Self.P, var gate: Self.G):
        self.runner = runner^
        self.probe = probe^
        self.gate = gate^
        self.log = String()

    def run[S: StatFn](mut self, args: List[String], mut stat: S) -> HookEnd:
        """Runs one step. `args` start at the step (after `update-hook`);
        `stat` looks at the record directory as it is opened."""
        self.log = String()
        var code = 0
        var report: Report[Why]
        try:
            report = self._execute(args, stat)
        except failure:
            if failure.code == PARKED:
                return HookEnd(0, String(), self.log, True)
            code = failure.code
            report = failure.said.copy()
            var step = Step.PREPARE
            if len(args) > 0:
                step = step_named(args[0]).or_else(Step.PREPARE)
            if step == Step.CLEANUP and not failure.stated:
                # A failed cleanup that states nothing is retried, not rolled
                # back (see failure.mojo).
                report.reversible = False
        if report.detail:
            self.log += "hello update-hook: " + report.detail.value() + "\n"
        return HookEnd(code, report.to_line() + "\n", self.log, False)

    def _execute[S: StatFn](mut self, args: List[String], mut stat: S) raises Failure -> Report[Why]:
        var call = parse_call(args)
        if not call.params:
            raise Failure.environment("the step needs --params <file>")
        var file = call.params.value()
        var text: String
        try:
            with open(file, "r") as f:
                text = f.read()
        except e:
            raise Failure.environment(
                "cannot read the params file " + file + ": " + String(e)
            )
        var settings = read_settings(text, file)
        var record = Record.open(settings.record_dir, stat)
        if call.step == Step.PREPARE:
            return self.prepare(settings, record, call.artifact)
        if call.step == Step.CUTOVER:
            return self.cutover(settings, record)
        if call.step == Step.VERIFY:
            return self.verify(settings, record)
        if call.step == Step.ROLLBACK:
            return self.rollback(settings, record)
        if call.step == Step.CLEANUP:
            return self.cleanup(record)
        return self.uninstall(settings, record)

    # --- the six steps --------------------------------------------------------

    def prepare(mut self, settings: Settings, record: Record, artifact: String) raises Failure -> Report[Why]:
        """Chooses the idle slot and records it. Nothing a client sees changes."""
        var program = staged_program(artifact, settings.units)
        if not isfile(program):
            raise Failure.release(
                program + " is not a file: the staged release has no program"
            ).with_reason(Why.BAD_ARTIFACT)
        self._remove(record, VERIFIED)
        self._remove(record, CUTOVER)
        var next = Slot.A
        var active = record.slot(ACTIVE)
        if active:
            next = active.value().other()
        self._point()
        record.set_slot(NEXT, next)
        self._set(record, PREPARED, "")
        return detailed("prepared slot " + String(next.name()))

    def cutover(mut self, settings: Settings, record: Record) raises Failure -> Report[Why]:
        """Stops the serving slot and starts the idle one. `cutover` is
        recorded first, so that a `rollback` after a start that failed (or a
        crash half way) restarts the slot this stopped."""
        if not record.has(PREPARED):
            raise Failure.release("prepare has not run")
        var recorded = record.slot(NEXT)
        if not recorded:
            raise Failure.environment("the record has prepared but no next slot")
        var next = recorded.value()
        var active = record.slot(ACTIVE)
        self._set(record, CUTOVER, "")
        if active and not (active.value() == next):
            self.stop(settings, record, active.value())
        self.start(settings, record, next)
        return detailed("started slot " + String(next.name()))

    def verify(mut self, settings: Settings, record: Record) raises Failure -> Report[Why]:
        """Asks the server on the port whether it is ready and runs the target
        version. Changes no unit."""
        if not record.has(CUTOVER):
            raise Failure.release("cutover has not run")
        if not settings.target_version:
            raise Failure.environment(
                'params key "' + String(TARGET_VERSION_KEY) + '" is missing'
            )
        var target = settings.target_version.value()
        var ready = self.ask(settings, "/readyz")
        if ready.status == 503:
            raise Failure.release("GET /readyz answered 503").with_reason(Why.NOT_READY)
        if ready.status != 200:
            raise _bad_status("/readyz", ready.status)
        var version = self.ask(settings, "/version")
        if version.status != 200:
            raise _bad_status("/version", version.status)
        var runs = String(version.body.strip())
        if runs != target:
            raise Failure.release(
                'the server runs "' + runs + '", the update is "' + target + '"'
            ).with_reason(Why.WRONG_VERSION)
        self._set(record, VERIFIED, "")
        return release_report()

    def rollback(mut self, settings: Settings, record: Record) raises Failure -> Report[Why]:
        """Undoes `cutover` (stops the started slot and starts the serving one
        again) and forgets the update."""
        if record.has(CUTOVER):
            var next = record.slot(NEXT)
            if next:
                self.stop(settings, record, next.value())
                var active = record.slot(ACTIVE)
                if active and not (active.value() == next.value()):
                    self.start(settings, record, active.value())
        self._remove(record, NEXT)
        self._remove(record, PREPARED)
        self._remove(record, CUTOVER)
        self._remove(record, VERIFIED)
        return release_report()

    def cleanup(mut self, record: Record) raises Failure -> Report[Why]:
        """Makes the started slot the serving one. Refused until `verify` has
        succeeded. `verified` stays, so that a second run is a success that
        changes nothing."""
        if not record.has(VERIFIED):
            # Nothing has been committed: the updater may roll the update back.
            var refused = Failure.release("verify has not succeeded")
            refused.said.reversible = True
            refused.stated = True
            raise refused^
        var next = record.slot(NEXT)
        if next:
            self._point()
            record.set_slot(ACTIVE, next.value())
            self._remove(record, NEXT)
        self._remove(record, PREPARED)
        self._remove(record, CUTOVER)
        return release_report()

    def uninstall(mut self, settings: Settings, record: Record) raises Failure -> Report[Why]:
        """Stops both slots and removes the record."""
        self.stop(settings, record, Slot.A)
        self.stop(settings, record, Slot.B)
        var all = keys()
        for i in range(len(all)):
            self._remove(record, all[i])
        self._point()
        record.remove_slots()
        return release_report()

    # --- the units and the server ---------------------------------------------

    def ask(mut self, settings: Settings, path: String) raises Failure -> Answer:
        """`GET path` from the server; a server that does not answer defers the
        step."""
        try:
            return self.probe.get(settings.port, path)
        except e:
            var failure = Failure.release(String(e)).with_reason(Why.NOT_LISTENING)
            failure.code = EXIT_DEFERRED
            failure.said.retry_after_secs = Optional[UInt64](UInt64(RETRY_AFTER_SECS))
            raise failure^

    def start(mut self, settings: Settings, record: Record, slot: Slot) raises Failure:
        """Creates the marker of `slot` and starts its unit."""
        self._point()
        record.mark(slot)
        var argv: List[String]
        if settings.units == Units.SYSTEMD:
            argv = [String(SYSTEMCTL), "start", "hello@" + String(slot.name()) + ".service"]
        else:
            argv = [String(LAUNCHCTL), "kickstart", "system/hello." + String(slot.name())]
        self.command(argv, False, False)

    def stop(mut self, settings: Settings, record: Record, slot: Slot) raises Failure:
        """Removes the marker of `slot` and stops its unit. A job launchd has
        no process for answers non-zero to the stop, and `systemctl stop` exits
        5 for a unit that is not loaded (the daemon has unlinked the units
        before the rollback of a first install): there is nothing to stop,
        which is logged and is no failure."""
        self._point()
        record.unmark(slot)
        if settings.units == Units.SYSTEMD:
            var argv: List[String] = [
                String(SYSTEMCTL),
                "stop",
                "hello@" + String(slot.name()) + ".service",
            ]
            self.command(argv, True, False)
        else:
            var argv: List[String] = [
                String(LAUNCHCTL),
                "kill",
                "SIGTERM",
                "system/hello." + String(slot.name()),
            ]
            self.command(argv, False, True)

    def command(mut self, argv: List[String], not_loaded: Bool, any: Bool) raises Failure:
        """Runs a unit command. Besides 0 it takes systemctl's 5 for a unit that
        is not loaded (`not_loaded`) or any exit status (`any`), logged on
        standard error."""
        var shown = String()
        for i in range(len(argv)):
            if i > 0:
                shown += " "
            shown += argv[i]
        self._point()
        var code: Int
        try:
            code = self.runner.run(argv)
        except e:
            raise Failure.environment("cannot run `" + shown + "`: " + String(e))
        if code == 0:
            return
        if any or (not_loaded and code == EXIT_NOT_LOADED):
            self.log += (
                "hello update-hook: `" + shown + "` exited with " + String(code) + ": ignored\n"
            )
            return
        raise Failure.release("`" + shown + "` exited with " + String(code))

    # --- the record, behind kill points ---------------------------------------

    def _point(mut self) raises Failure:
        if self.gate.stop_here():
            raise Failure(PARKED, release_report())

    def _set(mut self, record: Record, key: String, value: String) raises Failure:
        self._point()
        record.set(key, value)

    def _remove(mut self, record: Record, key: String) raises Failure:
        self._point()
        record.remove(key)


def _bad_status(path: String, status: Int) -> Failure:
    return Failure.release(
        "GET " + path + " answered " + String(status)
    ).with_reason(Why.BAD_STATUS)
