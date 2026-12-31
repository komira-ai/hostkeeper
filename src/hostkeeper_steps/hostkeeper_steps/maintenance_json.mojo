# =============================================================================
# maintenance_json.mojo -- the maintenance record's JSON, both ways: serde_json's bytes out, what serde accepts in.
# =============================================================================
#
# What `#[derive(Serialize, Deserialize)]` of record.rs 1-246 (crates/hostkeeper-steps/src/maintenance/) and its two `with`
# modules (`boot_id_text`, `service_names`) do, written by hand over komira's `json.JsonValue` as `record_json` does for the
# step record:
#   * writing: members in field order (`schema`, `run_id`, `order_id`, `order_try`, `kinds`, `services`, `drained`, `step`,
#     `running`, then `deferred`, `halted`, `put_back` only when set); a `KindProgress` is `kind`, `applied`, then
#     `reboot_under_way` only when set; kinds and steps are their snake_case words; `record_to_pretty` is
#     `serde_json::to_vec_pretty` (the bytes `MaintenanceStore.save()` writes);
#   * reading: unknown members are ignored at every level; `deferred`, `halted`, `put_back` and `reboot_under_way` are none
#     when absent or `null`; every other member is required (`missing field`, in the order of the struct); a number is held
#     to its type's range (`order_try` is a u64, `schema` a u32); a boot id that is empty or all white space and a service
#     name that breaks the grammar are refused (`BootId.new()`, `ServiceName.parse`: the message is the error's text, as
#     `D::Error::custom` gives it).
# `MaintenanceRecord.check` is NOT run here (the Rust reader does not either: the store runs it and calls a failure corrupt).
#
# Deviations from serde: a struct is read from a JSON object only (not from an array of its fields); a syntax error's text is
# komira's; `record_from_value` takes a parsed `JsonValue` (the store parses, as `load` does); a kind or step that is not a
# string is `invalid type: <found>, expected string or map`.
# =============================================================================

from json import JSON_NUMBER, JSON_OBJECT, JSON_STRING, JsonValue, parse_uint64_text

from hostkeeper_config.names import ServiceName

from hostkeeper_steps._json import (
    JsonShape,
    _member,
    _present,
    expect_object,
    opt_string,
    req_array,
    req_bool,
    req_string,
    req_u32,
    req_u64,
    to_pretty,
)
from hostkeeper_steps.clock import BootId
from hostkeeper_steps.maintenance_record import (
    MAINTENANCE_SCHEMA,
    Kind,
    KindProgress,
    MaintenanceRecord,
    RunStep,
)
from hostkeeper_steps.record_json import _unknown_variant


def _text(text: String) -> JsonValue:
    return JsonValue.from_string(text.copy())


def _opt_text_member(mut out: JsonValue, key: String, text: Optional[String]) raises:
    """Sets the member `key` when `text` is set; an absent one is not written."""
    if text:
        out.set_member(key, _text(text.value()))


def _word_of(value: JsonValue) raises JsonShape -> String:
    """The word a unit-variant enum is read from: a string."""
    if value.kind != JSON_STRING:
        raise JsonShape.invalid_type(value, "string or map")
    return value.text.copy()


def kind_to_value(kind: Kind) -> JsonValue:
    """A kind as the string of its word."""
    return _text(kind.name())


def kind_from_value(value: JsonValue) raises JsonShape -> Kind:
    """The kind a JSON string names; `invalid type` for a non-string, `unknown variant ... expected one of ...` otherwise."""
    var word = _word_of(value)
    var found = Kind.from_name(word)
    if not found:
        raise _unknown_variant(word, Kind.names())
    return found.value()


def step_to_value(step: RunStep) -> JsonValue:
    """A step as the string of its serde word."""
    return _text(step.name())


def step_from_value(value: JsonValue) raises JsonShape -> RunStep:
    """The step a JSON string names; `invalid type` for a non-string, `unknown variant ... expected one of ...` otherwise."""
    var word = _word_of(value)
    var found = RunStep.from_name(word)
    if not found:
        raise _unknown_variant(word, RunStep.names())
    return found.value()


def _progress_to_value(progress: KindProgress) raises -> JsonValue:
    var out = JsonValue.empty_object()
    out.set_member("kind", kind_to_value(progress.kind))
    out.set_member("applied", JsonValue.from_bool(progress.applied))
    if progress.reboot_under_way:
        out.set_member("reboot_under_way", _text(progress.reboot_under_way.value().as_str()))
    return out^


def _names_to_value(names: List[ServiceName]) raises -> JsonValue:
    var out = JsonValue.empty_array()
    for i in range(len(names)):
        out.push(_text(names[i].as_str()))
    return out^


def record_to_value(record: MaintenanceRecord) raises -> JsonValue:
    """The record as a JSON object, members in serde's order."""
    var out = JsonValue.empty_object()
    out.set_member("schema", JsonValue.from_u64(UInt64(record.schema)))
    out.set_member("run_id", _text(record.run_id))
    out.set_member("order_id", _text(record.order_id))
    out.set_member("order_try", JsonValue.from_u64(record.order_try))
    var kinds = JsonValue.empty_array()
    for i in range(len(record.kinds)):
        kinds.push(_progress_to_value(record.kinds[i]))
    out.set_member("kinds", kinds^)
    out.set_member("services", _names_to_value(record.services))
    out.set_member("drained", _names_to_value(record.drained))
    out.set_member("step", step_to_value(record.step))
    out.set_member("running", JsonValue.from_bool(record.running))
    _opt_text_member(out, "deferred", record.deferred)
    _opt_text_member(out, "halted", record.halted)
    _opt_text_member(out, "put_back", record.put_back)
    return out^


def record_to_pretty(record: MaintenanceRecord) raises -> List[UInt8]:
    """The bytes `serde_json::to_vec_pretty` writes for the record: what `MaintenanceStore.save()` writes."""
    return to_pretty(record_to_value(record))


def record_to_json(record: MaintenanceRecord) raises -> String:
    """The record as `serde_json::to_string` writes it: one line, no spaces."""
    return record_to_value(record).serialize()


def _boot_from(obj: JsonValue) raises JsonShape -> Optional[BootId]:
    """The `reboot_under_way` member; absent or `null` is none, an empty one is refused (`BootId.new()`)."""
    var text = opt_string(obj, "reboot_under_way")
    if not text:
        return None
    try:
        return Optional[BootId](BootId.new("the maintenance record", text.value()))
    except e:
        raise JsonShape(String(e))


def _progress_from_value(value: JsonValue) raises JsonShape -> KindProgress:
    expect_object(value, "struct KindProgress")
    var kind_member = _member(value, "kind")
    if not kind_member:
        raise JsonShape.missing("kind")
    var kind = kind_from_value(kind_member.value())
    var applied = req_bool(value, "applied")
    return KindProgress(kind, applied, _boot_from(value))


def _names_from(obj: JsonValue, key: String) raises JsonShape -> List[ServiceName]:
    """The service names of the array member `key`: a non-string element is `invalid type`, a bad name its own error."""
    var array = req_array(obj, key)
    var out = List[ServiceName]()
    for i in range(len(array.children)):
        var element = array.children[i].copy()
        if element.kind != JSON_STRING:
            raise JsonShape.invalid_type(element, "a string")
        try:
            out.append(ServiceName.parse(element.text))
        except e:
            raise JsonShape(String(e))
    return out^


def record_from_value(value: JsonValue) raises JsonShape -> MaintenanceRecord:
    """The record the object `value` holds (the rules of `MaintenanceRecord.check` are not run)."""
    expect_object(value, "struct MaintenanceRecord")
    var schema = req_u32(value, "schema")
    var run_id = req_string(value, "run_id")
    var order_id = req_string(value, "order_id")
    var order_try = req_u64(value, "order_try")
    var array = req_array(value, "kinds")
    var kinds = List[KindProgress]()
    for i in range(len(array.children)):
        kinds.append(_progress_from_value(array.children[i]))
    var services = _names_from(value, "services")
    var drained = _names_from(value, "drained")
    var step_member = _member(value, "step")
    if not step_member:
        raise JsonShape.missing("step")
    var step = step_from_value(step_member.value())
    var running = req_bool(value, "running")
    var deferred = opt_string(value, "deferred")
    var halted = opt_string(value, "halted")
    var put_back = opt_string(value, "put_back")
    return MaintenanceRecord(
        schema,
        run_id^,
        order_id^,
        order_try,
        kinds^,
        services^,
        drained^,
        step,
        running,
        deferred^,
        halted^,
        put_back^,
    )


def maintenance_newer_schema(value: JsonValue) -> Optional[UInt64]:
    """The `schema` of a record when it is a whole number above what this binary writes (`schema > MAINTENANCE_SCHEMA` of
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
    if n > UInt64(MAINTENANCE_SCHEMA):
        return Optional[UInt64](n)
    return None
