# =============================================================================
# hook.mojo -- the maintenance hook: its three steps over a registry of kinds, a run record, a reboot and a boot id.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook.rs lines 1-518 less `registry_for` and `host_main` (they need the
# daemon's adapters, platform and standard streams; they are `hostkeeper_daemon.maintenance_hook_host`). The hook is the
# program the sequencer launches (`hostkeeper maintenance-hook prepare|cutover|verify --params FILE`): it reads the run's
# parameters (`hook_params`), runs the step over every kind of the run in cutover order, and writes ONE report line to its
# standard output; its exit code is the outcome (0 success, 1 failure, 75 deferred).
#   prepare: each kind's prepare, to the first that does not succeed.
#   cutover: per kind, by the record: applied -> skip; reboot under way in this boot -> ask again, install nothing; reboot under way in
#     an earlier boot -> `after_reboot`, record applied; pending -> a reboot kind after a kind that rebooted is recorded applied (no
#     second reboot), else `cutover`: applied is recorded, a reboot is recorded under way (the boot id read AFTER the cutover) and
#     then asked for, by the kind's own `restart` or the host's rebooter, ending the step with exit 0 and reason `reboot_under_way`.
#   verify: per kind, the record must hold it applied (and, applied after a reboot, in another boot), then the kind's verify.
# The report never holds a parameter's value: a kind's detail is cut to 256 bytes at a character boundary, a reason that is no token is `kind_failed`.
#
# Deviations from the Rust:
#   * the ports are type parameters of `HookPorts[K, RR, RB, B]` (no `dyn`), a registry is a `KindSet`;
#   * `main_with` takes the step and a `ParamsInput` (the daemon's `hook_main` maps its `HookArgs` to a `HookStep` and picks
#     `FileInput` or `StdinInput`; `HookArgs` is not defined here) and writes the line to a `String`;
#   * the Rust's `Result<Ending, Ending>` and `?` are helpers that `raises Ending`; a kind's error is `Ending.from_kind`,
#     a record's `run_record_failed`, a boot id's `boot_id_unreadable`;
#   * `Ending.report()` is komira's `hostkeeper_hook.StepReport` (the line is byte-identical to the Rust `Report::to_line`), and a
#     kind's reason is a String.
# =============================================================================

from hostkeeper_hook import Class, Outcome, StepReport, is_reason_token
from hostkeeper_observe.limits import cut_text
from hostkeeper_steps.clock import BootId, BootIdSource

from hostkeeper_daemon_maintenance.hook_input import ParamsInput
from hostkeeper_daemon_maintenance.hook_kind import Cutover, KindError
from hostkeeper_daemon_maintenance.hook_params import Kind, MaintainParams
from hostkeeper_daemon_maintenance.hook_ports import KindState, Rebooter, RecordError, RunRecord
from hostkeeper_daemon_maintenance.hook_registry import KindSet
from hostkeeper_daemon_maintenance.report_bounds import MAX_HALTED_REASON

comptime MAX_DETAIL: Int = MAX_HALTED_REASON
"""The most bytes of the report's detail (256)."""

comptime REASON_PARAMS_INVALID = "params_invalid"
"""The reason of parameters that could not be read or are not a valid `Maintain`."""
comptime REASON_RUN_RECORD_FAILED = "run_record_failed"
"""The reason of a run record that could not be read or written."""
comptime REASON_BOOT_ID_UNREADABLE = "boot_id_unreadable"
"""The reason of a boot id that could not be read."""
comptime REASON_REBOOT_FAILED = "reboot_failed"
"""The reason of a reboot that could not be asked for."""
comptime REASON_REBOOT_UNDER_WAY = "reboot_under_way"
"""The reason of a `cutover` that ended by asking for a reboot (exit 0)."""
comptime REASON_NOT_APPLIED = "not_applied"
"""The reason of a `verify` of a kind the run record does not hold applied."""
comptime REASON_NOT_REBOOTED = "not_rebooted"
"""The reason of a `verify` of a kind applied after a reboot while the host still runs the boot that reboot was asked in."""
comptime REASON_KIND_FAILED = "kind_failed"
"""The reason given in place of a kind's reason that is not a token."""


struct HookStep(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A step of the maintenance hook."""

    comptime PREPARE: Int = 0
    comptime CUTOVER: Int = 1
    comptime VERIFY: Int = 2
    var value: Int
    """`PREPARE`, `CUTOVER` or `VERIFY`."""

    def __init__(out self, value: Int):
        self.value = value

    @staticmethod
    def prepare() -> Self:
        """Stage each kind while the host serves."""
        return Self(Self.PREPARE)

    @staticmethod
    def cutover() -> Self:
        """Apply each kind on the drained host, rebooting for a kind that needs it."""
        return Self(Self.CUTOVER)

    @staticmethod
    def verify() -> Self:
        """Check that each kind is applied."""
        return Self(Self.VERIFY)

    @staticmethod
    def from_word(word: String) -> Optional[HookStep]:
        """The step the command-line word (`prepare`, `cutover`, `verify`) names; none for another."""
        if word == "prepare":
            return Optional[HookStep](HookStep.prepare())
        if word == "cutover":
            return Optional[HookStep](HookStep.cutover())
        if word == "verify":
            return Optional[HookStep](HookStep.verify())
        return None

    def word(self) -> String:
        """The command-line word of the step."""
        if self.value == Self.PREPARE:
            return String("prepare")
        if self.value == Self.CUTOVER:
            return String("cutover")
        return String("verify")

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return self.value != other.value

    def write_to(self, mut writer: Some[Writer]):
        """Rust Debug: `Prepare`, `Cutover`, `Verify`."""
        if self.value == Self.PREPARE:
            writer.write("Prepare")
        elif self.value == Self.CUTOVER:
            writer.write("Cutover")
        else:
            writer.write("Verify")


struct HookPorts[K: KindSet, RR: RunRecord, RB: Rebooter, B: BootIdSource](Copyable, Movable):
    """What the hook works through: the kinds of the host, its run record, its reboot and its boot id (handles; copies share state)."""

    var kinds: Self.K
    """The kinds of the host."""
    var record: Self.RR
    """The run record."""
    var rebooter: Self.RB
    """The host's reboot."""
    var boot_id: Self.B
    """The host's boot id."""

    def __init__(out self, var kinds: Self.K, var record: Self.RR, var rebooter: Self.RB, var boot_id: Self.B):
        self.kinds = kinds^
        self.record = record^
        self.rebooter = rebooter^
        self.boot_id = boot_id^


def _token(reason: String) -> String:
    """`reason` when it is a token, `REASON_KIND_FAILED` otherwise."""
    if is_reason_token(reason):
        return reason.copy()
    return String(REASON_KIND_FAILED)


def _bounded(detail: String) -> String:
    """`detail`, cut to at most `MAX_DETAIL` bytes at a character's boundary."""
    return cut_text(detail, MAX_DETAIL)


def _same(a: Optional[String], b: Optional[String]) -> Bool:
    if Bool(a) != Bool(b):
        return False
    if a:
        return a.value() == b.value()
    return True


def _written(text: Optional[String]) -> String:
    if text:
        return String("Some(", text.value(), ")")
    return String("None")


struct Ending(Copyable, Equatable, Movable, Writable):
    """How a step ended: its outcome, and the reason and detail of its report. Also the typed error of the private step helpers."""

    var outcome: Outcome
    """How the step ended; its exit code."""
    var reason: Optional[String]
    """The reason of the report, as given (`report` makes it a token)."""
    var detail: Optional[String]
    """The detail of the report, as given (`report` bounds it)."""

    def __init__(out self, outcome: Outcome, var reason: Optional[String], var detail: Optional[String]):
        self.outcome = outcome
        self.reason = reason^
        self.detail = detail^

    @staticmethod
    def done() -> Self:
        """Success, nothing to say."""
        return Self(Outcome.SUCCESS, None, None)

    @staticmethod
    def failed(reason: String, detail: String) -> Self:
        """Failure (exit 1) for `reason`."""
        return Self(Outcome.FAILURE, Optional[String](reason.copy()), Optional[String](detail.copy()))

    @staticmethod
    def from_kind(error: KindError) -> Self:
        """A deferred kind error is outcome DEFERRED; a failed one is `failed(reason, detail)`."""
        if error.is_deferred:
            return Self(Outcome.DEFERRED, Optional[String](error.reason.copy()), Optional[String](error.detail.copy()))
        return Self.failed(error.reason, error.detail)

    def report(self) -> StepReport:
        """Class ENVIRONMENT for a deferral, else RELEASE; the reason through `_token`, the detail through `_bounded`;
        nothing else set."""
        var report = StepReport()
        if self.outcome == Outcome.DEFERRED:
            report.class_ = Class.ENVIRONMENT
        else:
            report.class_ = Class.RELEASE
        if self.reason:
            report.reason = Optional[String](_token(self.reason.value()))
        if self.detail:
            report.detail = Optional[String](_bounded(self.detail.value()))
        return report^

    def line(self) -> String:
        """`report().to_line()`."""
        return self.report().to_line()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.outcome == other.outcome and _same(self.reason, other.reason) and _same(self.detail, other.detail)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Ending { outcome: ", self.outcome, ", reason: ", _written(self.reason))
        writer.write(", detail: ", _written(self.detail), " }")


def _record_failed(error: RecordError) -> Ending:
    """The failure of the run record."""
    return Ending.failed(String(REASON_RUN_RECORD_FAILED), String(error))


def unwired_record(step: HookStep) -> Optional[Ending]:
    """The ending of a `cutover` for a hook with no run record (failed `run_record_failed`, "this host keeps no run record yet");
    none for the other steps."""
    if step == HookStep.cutover():
        return Optional[Ending](_record_failed(RecordError.not_wired()))
    return None


def _boot[B: BootIdSource](source: B) raises Ending -> BootId:
    """This boot's id, or the failure that it could not be read."""
    try:
        return source.read()
    except e:
        raise Ending.failed(String(REASON_BOOT_ID_UNREADABLE), String(e))


def _state[RR: RunRecord](record: RR, run_id: String, kind: Kind) raises Ending -> KindState:
    """The state of `kind` in the run record, or the record's failure."""
    try:
        return record.state(run_id, kind)
    except e:
        raise _record_failed(e)


def _record_applied[RR: RunRecord](record: RR, run_id: String, kind: Kind, version: String) raises Ending:
    """Records `kind` applied, or fails with the record's failure."""
    try:
        record.applied(run_id, kind, version)
    except e:
        raise _record_failed(e)


def _prepare[K: KindSet](params: MaintainParams, kinds: K) raises Ending:
    """Each kind's `prepare`, to the first that does not succeed."""
    var order = params.kinds()
    for i in range(len(order)):
        try:
            kinds.prepare(order[i], params)
        except e:
            raise Ending.from_kind(e)


def _reboot[
    K: KindSet, RR: RunRecord, RB: Rebooter, B: BootIdSource
](kind: Kind, params: MaintainParams, ports: HookPorts[K, RR, RB, B]) -> Ending:
    """Asks for the reboot `kind` needs, by the kind's own restart when it has one (and for a kind this host holds no work for,
    by the host's rebooter): the step ends done, `reboot_under_way`, or failed when the reboot could not be asked for (the kind's
    own failure, or `reboot_failed`)."""
    var own = False
    try:
        own = ports.kinds.restart(kind, params)
    except e:
        return Ending.from_kind(e)
    if not own:
        try:
            ports.rebooter.reboot()
        except e:
            return Ending.failed(String(REASON_REBOOT_FAILED), String(e))
    return Ending(
        Outcome.SUCCESS,
        Optional[String](String(REASON_REBOOT_UNDER_WAY)),
        Optional[String](String(kind, " needs a reboot: rebooting")),
    )


def _cutover[
    K: KindSet, RR: RunRecord, RB: Rebooter, B: BootIdSource
](params: MaintainParams, ports: HookPorts[K, RR, RB, B]) raises Ending -> Ending:
    """Each kind's `cutover`, once per run, with the reboot protocol of the module's header. A step that ends by a reboot is
    the returned ending."""
    var run_id = params.run_id()
    # The boot a reboot of this run was seen finished in, by this `cutover`.
    var rebooted = Optional[BootId]()
    var order = params.kinds()
    for i in range(len(order)):
        var kind = order[i]
        var state = _state(ports.record, run_id, kind)
        if state.tag == KindState.APPLIED or state.tag == KindState.APPLIED_AFTER_REBOOT:
            continue
        if state.tag == KindState.REBOOT_UNDER_WAY:
            var now = _boot(ports.boot_id)
            if now == state.boot.value():
                return _reboot(kind, params, ports)
            var version: String
            try:
                version = ports.kinds.after_reboot(kind, params)
            except e:
                raise Ending.from_kind(e)
            _record_applied(ports.record, run_id, kind, version)
            rebooted = Optional[BootId](now^)
        elif kind == Kind.reboot() and Bool(rebooted):
            _record_applied(ports.record, run_id, kind, rebooted.value().as_str())
        else:
            var cut: Cutover
            try:
                cut = ports.kinds.cutover(kind, params)
            except e:
                raise Ending.from_kind(e)
            if cut.needs_reboot:
                var boot = _boot(ports.boot_id)
                try:
                    ports.record.reboot_under_way(run_id, kind, boot)
                except e:
                    raise _record_failed(e)
                return _reboot(kind, params, ports)
            _record_applied(ports.record, run_id, kind, cut.version)
    return Ending.done()


def _verify[
    K: KindSet, RR: RunRecord, RB: Rebooter, B: BootIdSource
](params: MaintainParams, ports: HookPorts[K, RR, RB, B]) raises Ending:
    """Each kind's check, in the run's order, to the first wrong fact: the kind recorded applied, the host booted again since
    the reboot it needed was asked for, and the kind's own `verify`."""
    var order = params.kinds()
    for i in range(len(order)):
        var kind = order[i]
        var state = _state(ports.record, params.run_id(), kind)
        if state.tag == KindState.APPLIED_AFTER_REBOOT:
            var asked_in = state.boot.value().copy()
            if _boot(ports.boot_id) == asked_in:
                raise Ending.failed(
                    String(REASON_NOT_REBOOTED),
                    String(kind, " needed a reboot, and the host still runs the boot ", asked_in.as_str(), " it was asked in"),
                )
        elif state.tag != KindState.APPLIED:
            raise Ending.failed(String(REASON_NOT_APPLIED), String(kind, " is not recorded applied"))
        try:
            ports.kinds.verify(kind, params)
        except e:
            raise Ending.from_kind(e)


def run_step[
    K: KindSet, RR: RunRecord, RB: Rebooter, B: BootIdSource
](step: HookStep, params: MaintainParams, ports: HookPorts[K, RR, RB, B]) -> Ending:
    """Runs `step` of the run `params` over `ports`; never raises."""
    try:
        if step == HookStep.prepare():
            _prepare(params, ports.kinds)
            return Ending.done()
        if step == HookStep.cutover():
            return _cutover(params, ports)
        _verify(params, ports)
        return Ending.done()
    except ended:
        return ended^


def main_with[
    K: KindSet, RR: RunRecord, RB: Rebooter, B: BootIdSource, S: ParamsInput
](step: HookStep, input: S, ports: HookPorts[K, RR, RB, B], mut stdout: String) -> Outcome:
    """Reads the parameters from `input` (a failure is `failed(params_invalid, the ParamsError text)`), runs the step, appends the
    report line and "\\n" to `stdout`, returns the outcome."""
    var ending = Ending.done()
    try:
        var params = MaintainParams.read(input)
        ending = run_step(step, params, ports)
    except e:
        ending = Ending.failed(String(REASON_PARAMS_INVALID), String(e))
    stdout += ending.line()
    stdout += "\n"
    return ending.outcome
