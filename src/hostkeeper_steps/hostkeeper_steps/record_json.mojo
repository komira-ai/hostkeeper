# =============================================================================
# record_json.mojo -- the step record's JSON, both ways: serde_json's bytes out,
# what serde accepts in.
# =============================================================================
#
# The Rust crate derives `Serialize` and `Deserialize` for the record and the
# types in it (record.rs, force.rs) and takes the hook's types (`Step`, `Phase`,
# `Class`, `Verdict`) from `hostkeeper-hook`, which derives them too. This module
# writes those forms by hand over komira's `json.JsonValue`:
#
#   * writing: an object's members in the field order of the struct, the
#     additive fields only when set (`order_try`, `forced`, `force`,
#     `after_force_untold`, `awaiting_restart`, `report_order_id`, `activate`,
#     `detail`, `deferrals`, `cause`, `stderr_tail`, `cause_stderr_tail`,
#     `rollback_deferred`, `unbounded`, and the optional members of the small
#     structs), `null` for every other `Option`; `record_to_pretty` is
#     `serde_json::to_vec_pretty` (the bytes `RecordStore.save()` writes),
#     `record_to_json` the compact `serde_json::to_string` a test pins;
#   * reading: unknown members are ignored at every level, an `Option` that is
#     absent or `null` is none, a member that is not an `Option` and has no
#     `#[serde(default)]` is required (`missing field`), a `default` member is
#     read as what it is when it is present (`null` is not a bool), and a number
#     is held to the range of its type. `State` is internally tagged (`state`
#     first), `Verdict` externally tagged (`"Halt"`, or one member named for the
#     variant), `ForceVerdict` internally tagged (`verdict`).
#
# Deviations from serde: a struct is read from a JSON object only (serde also
# reads one from an array of its fields in order; no writer of this crate writes
# that); the text of a syntax error is komira's.
# =============================================================================

from json import (
    JSON_NULL,
    JSON_NUMBER,
    JSON_OBJECT,
    JSON_STRING,
    JsonValue,
    parse_uint64_text,
)

from hostkeeper_hook import Class, Phase, Step, Verdict, VerdictKind

from hostkeeper_steps._json import (
    JsonShape,
    _member,
    _present,
    expect_object,
    opt_i32,
    opt_object,
    opt_string,
    opt_u32,
    opt_u64,
    parse,
    req_array,
    req_bool,
    req_object,
    req_string,
    req_u32,
    req_u64,
    to_pretty,
)
from hostkeeper_steps.clock import Stamp
from hostkeeper_steps.force import ForceFailure, ForcePhase, ForceRecord, ForceVerdict
from hostkeeper_steps.record import (
    AwaitingRestart,
    Deferrals,
    HookDetail,
    HookSel,
    PendingActivate,
    Progress,
    Record,
    State,
)


# ---- small writers -----------------------------------------------------------


def _text(text: String) -> JsonValue:
    return JsonValue.from_string(text.copy())


def _opt_text(text: Optional[String]) -> JsonValue:
    """A string, or `null` for none."""
    if text:
        return JsonValue.from_string(text.value().copy())
    return JsonValue.null()


def _opt_u64_value(n: Optional[UInt64]) -> JsonValue:
    if n:
        return JsonValue.from_u64(n.value())
    return JsonValue.null()


def _opt_stamp_value(stamp: Optional[Stamp]) raises -> JsonValue:
    if stamp:
        return stamp.value().to_value()
    return JsonValue.null()


def _list_value(items: List[String]) raises -> JsonValue:
    var out = JsonValue.empty_array()
    for i in range(len(items)):
        out.push(_text(items[i]))
    return out^


# ---- small readers -----------------------------------------------------------


def _unknown_variant(name: String, expected: List[String]) -> JsonShape:
    """serde's `unknown variant` message: the name, and the names there are."""
    var message = "unknown variant `" + name + "`, expected "
    if len(expected) == 2:
        return JsonShape(message + "`" + expected[0] + "` or `" + expected[1] + "`")
    if len(expected) > 2:
        message += "one of "
    for i in range(len(expected)):
        if i > 0:
            message += ", "
        message += "`" + expected[i] + "`"
    return JsonShape(message)


def _name_of(value: JsonValue, expected: String) raises JsonShape -> String:
    """The word `value` holds, for the enum `expected` (a unit-variant enum is read from a string)."""
    if value.kind != JSON_STRING:
        raise JsonShape.invalid_type(value, "a " + expected + " name")
    return value.text.copy()


def _opt_stamp(obj: JsonValue, key: String) raises JsonShape -> Optional[Stamp]:
    """The stamp member `key`; absent or `null` is none."""
    var member = opt_object(obj, key, "struct Stamp")
    if not member:
        return None
    return Optional[Stamp](Stamp.from_value(member.value()))


def _string_list(obj: JsonValue, key: String) raises JsonShape -> List[String]:
    """The list of strings in member `key`; absent is empty (a `#[serde(default)]` `Vec`)."""
    var out = List[String]()
    if not obj.has(key):
        return out^
    var array = req_array(obj, key)
    for i in range(len(array.children)):
        if array.children[i].kind != JSON_STRING:
            raise JsonShape.invalid_type(array.children[i], "a string")
        out.append(array.children[i].text.copy())
    return out^


def _default_bool(obj: JsonValue, key: String) raises JsonShape -> Bool:
    """The bool member `key`; absent is false (a `#[serde(default)]` `bool`; a present `null` is not a bool)."""
    if not obj.has(key):
        return False
    return req_bool(obj, key)


# ---- Step, Phase, Class, HookSel ---------------------------------------------


def _all_steps() -> List[Step]:
    return [
        Step.PREPARE,
        Step.CUTOVER,
        Step.VERIFY,
        Step.ROLLBACK,
        Step.CLEANUP,
        Step.UNINSTALL,
        Step.DRAIN,
        Step.RESUME,
    ]


def _all_phases() -> List[Phase]:
    return [Phase.BEFORE_COMMIT, Phase.GATE_RELEASE, Phase.GATE_ENVIRONMENT, Phase.AFTER_COMMIT, Phase.HALT]


def step_to_value(step: Step) -> JsonValue:
    """A step as it is on disk: its lower-case name."""
    return _text(String(step.name()))


def step_from_value(value: JsonValue) raises JsonShape -> Step:
    """The step named by the string `value`: any of the eight (`Step.parse` knows the five of an update only)."""
    var name = _name_of(value, "Step")
    var names = List[String]()
    for step in _all_steps():
        if String(step.name()) == name:
            return step
        names.append(String(step.name()))
    raise _unknown_variant(name, names)


def phase_to_value(phase: Phase) -> JsonValue:
    """A phase as it is on disk: its snake-case name."""
    return _text(String(phase))


def phase_from_value(value: JsonValue) raises JsonShape -> Phase:
    """The phase named by the string `value`."""
    var name = _name_of(value, "Phase")
    var names = List[String]()
    for phase in _all_phases():
        if String(phase) == name:
            return phase
        names.append(String(phase))
    raise _unknown_variant(name, names)


def class_to_value(class_: Class) -> JsonValue:
    """A class as it is on disk: `release` or `environment`."""
    return _text(String(class_.as_str()))


def class_from_value(value: JsonValue) raises JsonShape -> Class:
    """The class named by the string `value`."""
    var name = _name_of(value, "Class")
    if name == "release":
        return Class.RELEASE
    if name == "environment":
        return Class.ENVIRONMENT
    var names: List[String] = ["release", "environment"]
    raise _unknown_variant(name, names)


def hook_sel_to_value(hook: HookSel) -> JsonValue:
    """A hook choice as it is on disk: `new` or `previous`."""
    return _text(hook.name())


def hook_sel_from_value(value: JsonValue) raises JsonShape -> HookSel:
    """The hook choice named by the string `value`."""
    var name = _name_of(value, "HookSel")
    if name == "new":
        return HookSel.NEW
    if name == "previous":
        return HookSel.PREVIOUS
    var names: List[String] = ["new", "previous"]
    raise _unknown_variant(name, names)


# ---- Verdict ------------------------------------------------------------------


def verdict_to_value(verdict: Verdict) raises -> JsonValue:
    """A verdict as serde writes it, externally tagged: `"Halt"`, or `{"Succeeded":{...}}`."""
    if verdict.kind == VerdictKind.HALT:
        return _text("Halt")
    var inner = JsonValue.empty_object()
    var name: String
    if verdict.kind == VerdictKind.SUCCEEDED:
        name = "Succeeded"
        inner.set_member("promotion_pending", JsonValue.from_bool(verdict.promotion_pending))
    elif verdict.kind == VerdictKind.FAILED:
        name = "Failed"
        inner.set_member("phase", phase_to_value(verdict.phase))
        inner.set_member("class", class_to_value(verdict.class_))
    else:
        name = "Deferred"
        inner.set_member("retry_after_secs", _opt_u64_value(verdict.retry_after_secs))
    var out = JsonValue.empty_object()
    out.set_member(name^, inner^)
    return out^


def verdict_from_value(value: JsonValue) raises JsonShape -> Verdict:
    """The verdict `value` holds: the string `"Halt"`, or an object of one member named for a variant."""
    var names: List[String] = ["Succeeded", "Failed", "Deferred", "Halt"]
    if value.kind == JSON_STRING:
        if value.text == "Halt":
            return Verdict.halt()
        for name in names:
            if value.text == name:
                raise JsonShape("invalid type: unit variant, expected struct variant")
        raise _unknown_variant(value.text, names)
    if value.kind != JSON_OBJECT:
        raise JsonShape.invalid_type(value, "externally tagged enum Verdict")
    if len(value.children) != 1:
        raise JsonShape.invalid_value(value, "map with a single key")
    var key = value.obj_keys[0].copy()
    var inner = value.children[0].copy()
    if key == "Halt":
        if inner.kind != JSON_NULL:
            raise JsonShape.invalid_type(inner, "unit variant")
        return Verdict.halt()
    if key == "Succeeded":
        expect_object(inner, "struct variant Verdict::Succeeded")
        return Verdict.succeeded(req_bool(inner, "promotion_pending"))
    if key == "Failed":
        expect_object(inner, "struct variant Verdict::Failed")
        var phase = phase_from_value(_required(inner, "phase"))
        var class_ = class_from_value(_required(inner, "class"))
        return Verdict.failed(phase, class_)
    if key == "Deferred":
        expect_object(inner, "struct variant Verdict::Deferred")
        return Verdict.deferred(opt_u64(inner, "retry_after_secs"))
    raise _unknown_variant(key, names)


def _required(obj: JsonValue, key: String) raises JsonShape -> JsonValue:
    """The member `key` of `obj`, whatever it is; absent is `missing field`."""
    var member = _member(obj, key)
    if not member:
        raise JsonShape.missing(key)
    return member.take()


# ---- State --------------------------------------------------------------------


def state_to_value(state: State) raises -> JsonValue:
    """A state as serde writes it, internally tagged: `state` first."""
    var out = JsonValue.empty_object()
    if state.kind == State.PENDING:
        out.set_member("state", _text("pending"))
    elif state.kind == State.RUNNING:
        out.set_member("state", _text("running"))
        out.set_member("started", state.started.to_value())
        out.set_member("deadline_secs", JsonValue.from_u64(state.deadline_secs))
        if state.unbounded:
            out.set_member("unbounded", JsonValue.from_bool(True))
    elif state.kind == State.DONE:
        out.set_member("state", _text("done"))
        if state.code:
            out.set_member("code", JsonValue.from_i64(Int64(state.code.value())))
        else:
            out.set_member("code", JsonValue.null())
        out.set_member("last_line", _opt_text(state.last_line))
    else:
        out.set_member("state", _text("finished"))
        out.set_member("verdict", verdict_to_value(state.verdict))
        out.set_member("reason", _opt_text(state.reason))
    return out^


def state_from_value(value: JsonValue) raises JsonShape -> State:
    """The state the object `value` holds, by its `state` member."""
    expect_object(value, "internally tagged enum State")
    var tag = req_string(value, "state")
    if tag == "pending":
        return State.pending()
    if tag == "running":
        var started = Stamp.from_value(req_object(value, "started", "struct Stamp"))
        var deadline_secs = req_u64(value, "deadline_secs")
        return State.running(started, deadline_secs, _default_bool(value, "unbounded"))
    if tag == "done":
        return State.done(opt_i32(value, "code"), opt_string(value, "last_line"))
    if tag == "finished":
        var verdict = verdict_from_value(_required(value, "verdict"))
        return State.finished(verdict, opt_string(value, "reason"))
    var names: List[String] = ["pending", "running", "done", "finished"]
    raise _unknown_variant(tag, names)


# ---- the small structs of the progress ----------------------------------------


def hook_detail_to_value(detail: HookDetail) raises -> JsonValue:
    """A hook detail: `reason` only when set, then `text`."""
    var out = JsonValue.empty_object()
    if detail.reason:
        out.set_member("reason", _text(detail.reason.value()))
    out.set_member("text", _text(detail.text))
    return out^


def hook_detail_from_value(value: JsonValue) raises JsonShape -> HookDetail:
    """The hook detail the object `value` holds."""
    expect_object(value, "struct HookDetail")
    return HookDetail(opt_string(value, "reason"), req_string(value, "text"))


def deferrals_to_value(deferrals: Deferrals) raises -> JsonValue:
    """The deferrals: `reason` and `detail` only when set, `attempt` last."""
    var out = JsonValue.empty_object()
    out.set_member("count", JsonValue.from_u64(UInt64(deferrals.count)))
    out.set_member("since", deferrals.since.to_value())
    out.set_member("class", class_to_value(deferrals.class_))
    if deferrals.reason:
        out.set_member("reason", _text(deferrals.reason.value()))
    if deferrals.detail:
        out.set_member("detail", _text(deferrals.detail.value()))
    out.set_member("attempt", JsonValue.from_u64(UInt64(deferrals.attempt)))
    return out^


def deferrals_from_value(value: JsonValue) raises JsonShape -> Deferrals:
    """The deferrals the object `value` holds."""
    expect_object(value, "struct Deferrals")
    var count = req_u32(value, "count")
    var since = Stamp.from_value(req_object(value, "since", "struct Stamp"))
    var class_ = class_from_value(_required(value, "class"))
    var reason = opt_string(value, "reason")
    var detail = opt_string(value, "detail")
    return Deferrals(count, since^, class_, reason^, detail^, req_u32(value, "attempt"))


def pending_activate_to_value(pending: PendingActivate) raises -> JsonValue:
    """A pending `activate`: `order_id` only when set."""
    var out = JsonValue.empty_object()
    out.set_member("version", _text(pending.version))
    out.set_member("verdict_promotion_pending", JsonValue.from_bool(pending.verdict_promotion_pending))
    if pending.order_id:
        out.set_member("order_id", _text(pending.order_id.value()))
    return out^


def pending_activate_from_value(value: JsonValue) raises JsonShape -> PendingActivate:
    """The pending `activate` the object `value` holds."""
    expect_object(value, "struct PendingActivate")
    return PendingActivate(
        req_string(value, "version"), req_bool(value, "verdict_promotion_pending"), opt_string(value, "order_id")
    )


def awaiting_restart_to_value(awaiting: AwaitingRestart) raises -> JsonValue:
    """An update waiting for the restart: `order_id`, `next` and `starts` only when set."""
    var out = JsonValue.empty_object()
    out.set_member("version", _text(awaiting.version))
    out.set_member("verdict_promotion_pending", JsonValue.from_bool(awaiting.verdict_promotion_pending))
    if awaiting.order_id:
        out.set_member("order_id", _text(awaiting.order_id.value()))
    if awaiting.next:
        out.set_member("next", _text(awaiting.next.value()))
    if awaiting.starts:
        out.set_member("starts", JsonValue.from_u64(UInt64(awaiting.starts.value())))
    return out^


def awaiting_restart_from_value(value: JsonValue) raises JsonShape -> AwaitingRestart:
    """The update waiting for the restart the object `value` holds."""
    expect_object(value, "struct AwaitingRestart")
    var version = req_string(value, "version")
    var promotion = req_bool(value, "verdict_promotion_pending")
    var order_id = opt_string(value, "order_id")
    var next = opt_string(value, "next")
    return AwaitingRestart(version^, promotion, order_id^, next^, opt_u32(value, "starts"))


# ---- Progress -----------------------------------------------------------------


def progress_to_value(progress: Progress) raises -> JsonValue:
    """The progress: the first seven members always, the additive ones only when set."""
    var out = JsonValue.empty_object()
    out.set_member("committed", JsonValue.from_bool(progress.committed))
    out.set_member("promotion_pending", JsonValue.from_bool(progress.promotion_pending))
    if progress.then:
        out.set_member("then", verdict_to_value(progress.then.value()))
    else:
        out.set_member("then", JsonValue.null())
    out.set_member("retry", JsonValue.from_u64(UInt64(progress.retry)))
    out.set_member("verify_started", _opt_stamp_value(progress.verify_started))
    out.set_member("watching", _opt_stamp_value(progress.watching))
    out.set_member("reason", _opt_text(progress.reason))
    if progress.awaiting_restart:
        out.set_member("awaiting_restart", awaiting_restart_to_value(progress.awaiting_restart.value()))
    if progress.report_order_id:
        out.set_member("report_order_id", _text(progress.report_order_id.value()))
    if progress.activate:
        out.set_member("activate", pending_activate_to_value(progress.activate.value()))
    if progress.detail:
        out.set_member("detail", hook_detail_to_value(progress.detail.value()))
    if progress.deferrals:
        out.set_member("deferrals", deferrals_to_value(progress.deferrals.value()))
    if progress.cause:
        out.set_member("cause", hook_detail_to_value(progress.cause.value()))
    if len(progress.stderr_tail) > 0:
        out.set_member("stderr_tail", _list_value(progress.stderr_tail))
    if len(progress.cause_stderr_tail) > 0:
        out.set_member("cause_stderr_tail", _list_value(progress.cause_stderr_tail))
    if progress.rollback_deferred:
        out.set_member("rollback_deferred", progress.rollback_deferred.value().to_value())
    return out^


def progress_from_value(value: JsonValue) raises JsonShape -> Progress:
    """The progress the object `value` holds."""
    expect_object(value, "struct Progress")
    var progress = Progress()
    progress.committed = req_bool(value, "committed")
    progress.promotion_pending = req_bool(value, "promotion_pending")
    var then = _present(value, "then")
    if then:
        progress.then = Optional[Verdict](verdict_from_value(then.value()))
    progress.retry = req_u32(value, "retry")
    progress.verify_started = _opt_stamp(value, "verify_started")
    progress.watching = _opt_stamp(value, "watching")
    progress.reason = opt_string(value, "reason")
    var awaiting = opt_object(value, "awaiting_restart", "struct AwaitingRestart")
    if awaiting:
        progress.awaiting_restart = Optional[AwaitingRestart](awaiting_restart_from_value(awaiting.value()))
    progress.report_order_id = opt_string(value, "report_order_id")
    var activate = opt_object(value, "activate", "struct PendingActivate")
    if activate:
        progress.activate = Optional[PendingActivate](pending_activate_from_value(activate.value()))
    var detail = opt_object(value, "detail", "struct HookDetail")
    if detail:
        progress.detail = Optional[HookDetail](hook_detail_from_value(detail.value()))
    var deferrals = opt_object(value, "deferrals", "struct Deferrals")
    if deferrals:
        progress.deferrals = Optional[Deferrals](deferrals_from_value(deferrals.value()))
    var cause = opt_object(value, "cause", "struct HookDetail")
    if cause:
        progress.cause = Optional[HookDetail](hook_detail_from_value(cause.value()))
    progress.stderr_tail = _string_list(value, "stderr_tail")
    progress.cause_stderr_tail = _string_list(value, "cause_stderr_tail")
    progress.rollback_deferred = _opt_stamp(value, "rollback_deferred")
    return progress^


# ---- the force record ---------------------------------------------------------


def force_phase_to_value(phase: ForcePhase) -> JsonValue:
    """A force phase as it is on disk."""
    return _text(phase.token())


def force_phase_from_value(value: JsonValue) raises JsonShape -> ForcePhase:
    """The force phase named by the string `value`."""
    var name = _name_of(value, "ForcePhase")
    var names = List[String]()
    for phase in ForcePhase.all():
        if phase.token() == name:
            return phase
        names.append(phase.token())
    raise _unknown_variant(name, names)


def _all_failures() -> List[ForceFailure]:
    return [ForceFailure.LINK_FAILED, ForceFailure.DAEMON_RELOAD_FAILED, ForceFailure.START_FAILED]


def force_failure_from_value(value: JsonValue) raises JsonShape -> ForceFailure:
    """The force failure named by the string `value`."""
    var name = _name_of(value, "ForceFailure")
    var names = List[String]()
    for failure in _all_failures():
        if failure.token() == name:
            return failure
        names.append(failure.token())
    raise _unknown_variant(name, names)


def force_verdict_to_value(verdict: ForceVerdict) raises -> JsonValue:
    """A force verdict, internally tagged: `verdict` first, then `reason` of a failure."""
    var out = JsonValue.empty_object()
    if verdict.kind == ForceVerdict.SUCCEEDED:
        out.set_member("verdict", _text("succeeded"))
    else:
        out.set_member("verdict", _text("failed"))
        out.set_member("reason", _text(verdict.reason.token()))
    return out^


def force_verdict_from_value(value: JsonValue) raises JsonShape -> ForceVerdict:
    """The force verdict the object `value` holds."""
    expect_object(value, "internally tagged enum ForceVerdict")
    var tag = req_string(value, "verdict")
    if tag == "succeeded":
        return ForceVerdict.succeeded()
    if tag == "failed":
        return ForceVerdict.failed(force_failure_from_value(_required(value, "reason")))
    var names: List[String] = ["succeeded", "failed"]
    raise _unknown_variant(tag, names)


def force_record_to_value(force: ForceRecord) raises -> JsonValue:
    """The force record: `order_id` only when set, `verdict` null until the force has ended."""
    var out = JsonValue.empty_object()
    out.set_member("target_version", _text(force.target_version))
    out.set_member("target_digest", _text(force.target_digest))
    out.set_member("from_version", _opt_text(force.from_version))
    out.set_member("phase", force_phase_to_value(force.phase))
    out.set_member("order_try", JsonValue.from_u64(force.order_try))
    out.set_member("halt_generation", JsonValue.from_u64(force.halt_generation))
    if force.order_id:
        out.set_member("order_id", _text(force.order_id.value()))
    if force.verdict:
        out.set_member("verdict", force_verdict_to_value(force.verdict.value()))
    else:
        out.set_member("verdict", JsonValue.null())
    return out^


def force_record_from_value(value: JsonValue) raises JsonShape -> ForceRecord:
    """The force record the object `value` holds."""
    expect_object(value, "struct ForceRecord")
    var target_version = req_string(value, "target_version")
    var target_digest = req_string(value, "target_digest")
    var from_version = opt_string(value, "from_version")
    var phase = force_phase_from_value(_required(value, "phase"))
    var order_try = req_u64(value, "order_try")
    var halt_generation = req_u64(value, "halt_generation")
    var order_id = opt_string(value, "order_id")
    var verdict = Optional[ForceVerdict]()
    var member = opt_object(value, "verdict", "internally tagged enum ForceVerdict")
    if member:
        verdict = Optional[ForceVerdict](force_verdict_from_value(member.value()))
    return ForceRecord(
        target_version^, target_digest^, from_version^, phase, order_try, halt_generation, order_id^, verdict^
    )


# ---- Record -------------------------------------------------------------------


def record_to_value(record: Record) raises -> JsonValue:
    """The record, its members in the order of the struct."""
    var out = JsonValue.empty_object()
    out.set_member("schema", JsonValue.from_u64(UInt64(record.schema)))
    out.set_member("service", _text(record.service))
    out.set_member("target_version", _text(record.target_version))
    out.set_member("artifact_digest", _text(record.artifact_digest))
    out.set_member("tarball_digest", _text(record.tarball_digest))
    out.set_member("previous_digest", _opt_text(record.previous_digest))
    out.set_member("generation", JsonValue.from_u64(record.generation))
    out.set_member("params", _text(record.params))
    out.set_member("step", step_to_value(record.step))
    out.set_member("attempt", JsonValue.from_u64(UInt64(record.attempt)))
    out.set_member("state", state_to_value(record.state))
    out.set_member("hook", hook_sel_to_value(record.hook))
    out.set_member("progress", progress_to_value(record.progress))
    if record.order_try:
        out.set_member("order_try", JsonValue.from_u64(record.order_try.value()))
    if record.forced:
        out.set_member("forced", JsonValue.from_bool(True))
    if record.force:
        out.set_member("force", force_record_to_value(record.force.value()))
    if record.after_force_untold:
        out.set_member("after_force_untold", JsonValue.from_bool(True))
    return out^


def record_from_value(value: JsonValue) raises JsonShape -> Record:
    """The record the object `value` holds."""
    expect_object(value, "struct Record")
    var schema = req_u32(value, "schema")
    var service = req_string(value, "service")
    var target_version = req_string(value, "target_version")
    var artifact_digest = req_string(value, "artifact_digest")
    var tarball_digest = req_string(value, "tarball_digest")
    var previous_digest = opt_string(value, "previous_digest")
    var generation = req_u64(value, "generation")
    var params = req_string(value, "params")
    var step = step_from_value(_required(value, "step"))
    var attempt = req_u32(value, "attempt")
    var state = state_from_value(_required(value, "state"))
    var hook = hook_sel_from_value(_required(value, "hook"))
    var progress = progress_from_value(_required(value, "progress"))
    var record = Record(
        schema,
        service^,
        target_version^,
        artifact_digest^,
        tarball_digest^,
        previous_digest^,
        generation,
        params^,
        step,
        attempt,
        state^,
        hook,
        progress^,
    )
    record.order_try = opt_u64(value, "order_try")
    record.forced = _default_bool(value, "forced")
    var force = opt_object(value, "force", "struct ForceRecord")
    if force:
        record.force = Optional[ForceRecord](force_record_from_value(force.value()))
    record.after_force_untold = _default_bool(value, "after_force_untold")
    return record^


def record_to_pretty(record: Record) raises -> List[UInt8]:
    """The bytes `serde_json::to_vec_pretty` writes for the record: what `RecordStore.save()` writes."""
    return to_pretty(record_to_value(record))


def record_to_json(record: Record) raises -> String:
    """The record as `serde_json::to_string` writes it: one line, no spaces."""
    return record_to_value(record).serialize()


def record_from_json(text: String) raises JsonShape -> Record:
    """The record the JSON text `text` holds."""
    return record_from_value(parse(text))


def newer_schema(value: JsonValue) -> Optional[UInt64]:
    """The `schema` of a record when it is a whole number that is above what this binary writes (`schema > SCHEMA` of
    `Value::as_u64`): none for a record of this schema or an older one, and for a `schema` that is missing, negative,
    fractional, not a number or beyond 64 bits (the full read then refuses it)."""
    if value.kind != JSON_OBJECT or not value.has("schema"):
        return None
    var member = _present(value, "schema")
    if not member:
        return None
    var schema = member.take()
    if schema.kind != JSON_NUMBER or not schema.is_integral_number() or schema.text.startswith("-"):
        return None
    var n: UInt64
    try:
        n = parse_uint64_text(schema.text)
    except:
        return None
    if n > UInt64(1):
        return Optional[UInt64](n)
    return None
