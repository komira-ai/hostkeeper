# =============================================================================
# heartbeat_read.mojo -- the heartbeat as the coordinator reads it.
# =============================================================================
#
# The port of `read_heartbeat` and its loose read from
# crates/hostkeeper-wire/src/wire.rs.
#
# `read_heartbeat` reads a heartbeat strictly (`Heartbeat.from_json`) and, when
# that refuses it, reads it again loosely: the `services` list and each of the
# optional facts (`agent_features`, `step`, `commit`, `step_secs`,
# `promotion_pending`, `deferred`, `agent`) that is bad is dropped on its own,
# and the reason is kept, so a host never loses its legacy-service updates to a
# field the coordinator could do without. A bad new fact inside one entry of the
# `services` list costs that fact alone (`scrub_service_facts`); the structural
# rules of the list (names, duplicates, the count) still drop the whole list.
#
# The loose read is the Rust `HeartbeatLoose`: it reads every other field as
# `Heartbeat` does, duplicate keys included (a field named twice is refused),
# and each droppable value as a `serde_json::Value`, in which a key named twice
# keeps its last value.
# =============================================================================

from json import JsonValue, parse_json_bytes

from hostkeeper_wire._json_read import WireError, present, read_bool, required, struct_object
from hostkeeper_wire.version import Version
from hostkeeper_wire.wire import (
    Agent,
    HEARTBEAT_FIELDS,
    Health,
    Heartbeat,
    ServiceBeat,
    UpdateResult,
    lenient_local_halt,
    lenient_string,
    read_platform,
    read_renew_error,
    read_services,
)
from hostkeeper_wire.wire_report import (
    CommitState,
    DeferredReport,
    ORDER_FEATURE,
    StepRun,
    StepSecs,
    lenient_u64,
    put_member,
    read_features,
)


@fieldwise_init
struct HeartbeatRead(Copyable, Movable):
    """A heartbeat as the coordinator reads it."""

    var beat: Heartbeat
    """The heartbeat. A field that was dropped is none (or empty, for a list)."""
    var services_dropped: Optional[String]
    """Why the `services` list was dropped, if it was."""
    var extras_dropped: Optional[String]
    """Why one of the optional facts (`agent_features`, `step`, `commit`, `step_secs`, `promotion_pending`,
    `deferred`, `agent`) was dropped, if one was: `<fact>: <error>` for a fact of the top level and
    `services[<name>].<fact>: <error>` for one of a service entry, joined with `; `."""
    var extras_dropped_facts: List[String]
    """The names of the facts `extras_dropped` is about, sorted by bytes, each once: `step`, `commit`, `step_secs`,
    `promotion_pending`, `deferred`, `agent` or `agent_features`, whether the bad one was at the top level or in a
    service entry."""


def _joined(parts: List[String]) -> String:
    """`parts` joined with `; `."""
    var out = String()
    for i in range(len(parts)):
        if i > 0:
            out += "; "
        out += parts[i]
    return out^


def _last_member(obj: JsonValue, key: String) -> Optional[JsonValue]:
    """The value of the member `key` of `obj`, the last of them when it is named twice (what a `serde_json::Value`
    keeps); none when `obj` has none (or is no object).
    """
    var found = Optional[JsonValue]()
    for i in range(len(obj.obj_keys)):
        if obj.obj_keys[i] == key:
            found = Optional[JsonValue](obj.children[i].copy())
    return found^


def _service_facts() -> List[String]:
    """The new facts of a service entry that `scrub_service_facts` checks, in the order it checks them."""
    var facts = List[String]()
    facts.append("step")
    facts.append("commit")
    facts.append("step_secs")
    facts.append("promotion_pending")
    facts.append("deferred")
    return facts^


def _fact_error(fact: String, value: JsonValue) -> Optional[String]:
    """The text of the error reading `value` as the fact `fact` of a service entry, none when it reads. `null` is
    none of every fact (an `Option`, or the default of a `bool` or a map): it reads."""
    if value.is_null():
        return Optional[String]()
    try:
        if fact == "step":
            _ = StepRun.from_json(value, False)
        elif fact == "commit":
            _ = CommitState.from_json(value)
        elif fact == "step_secs":
            _ = StepSecs.from_json(Optional[JsonValue](value.copy()), False)
        elif fact == "promotion_pending":
            _ = read_bool(value)
        else:
            _ = DeferredReport.from_json(value, False)
    except e:
        return Optional[String](e.text.copy())
    return Optional[String]()


def scrub_service_facts(mut value: JsonValue, mut facts: List[String], mut whys: List[String]):
    """Removes from each entry of the `services` list in `value` every new fact that does not read, and records it
    in `facts` (its name) and `whys` (`services[<name>].<fact>: <error>`). The structural rules of the list (names,
    duplicates, the count) are left to `read_services`, so a bad fact costs that fact and never the host's services.
    A `value` that is no list is left as it is.
    """
    if not value.is_array():
        return
    var names = _service_facts()
    for i in range(len(value.children)):
        var entry = value.children[i].copy()
        if not entry.is_object():
            continue
        var name = String()
        var named = _last_member(entry, "name")
        if named and named.value().is_string():
            name = named.value().text.copy()
        var bad = List[String]()
        for f in range(len(names)):
            var fact_value = _last_member(entry, names[f])
            if not fact_value:
                continue
            var error = _fact_error(names[f], fact_value.value())
            if error:
                bad.append(names[f])
                facts.append(names[f])
                whys.append(String("services[") + name + "]." + names[f] + ": " + error.value())
        if len(bad) == 0:
            continue
        # The entry without the facts that did not read.
        var kept = JsonValue.empty_object()
        for m in range(len(entry.obj_keys)):
            var drop = False
            for b in range(len(bad)):
                if entry.obj_keys[m] == bad[b]:
                    drop = True
            if not drop:
                put_member(kept, entry.obj_keys[m], entry.children[m].copy())
        value.children[i] = kept^


def _sorted_once(facts: List[String]) -> List[String]:
    """`facts` sorted by bytes, each once."""
    var out = List[String]()
    for i in range(len(facts)):
        var seen = False
        for j in range(len(out)):
            if out[j] == facts[i]:
                seen = True
        if seen:
            continue
        var at = len(out)
        for j in range(len(out)):
            if facts[i] < out[j]:
                at = j
                break
        out.insert(at, facts[i].copy())
    return out^


def _loose(raw: JsonValue) raises WireError -> HeartbeatRead:
    """The `HeartbeatLoose` read of `raw`, an object or its array form: every field but the droppable ones as `Heartbeat.from_json` reads it,
    a field named twice refused, and each bad droppable value dropped with its reason.
    """
    var document = struct_object(raw, "struct HeartbeatLoose", HEARTBEAT_FIELDS, True)
    var platform = read_platform(required(document, "platform", True))
    var version = Version.from_json(required(document, "version", True))
    var health = Health.from_json(required(document, "health", True))
    var beat = Heartbeat(platform, version^, health)
    var last_update = present(document, "last_update", True)
    if last_update:
        beat.last_update = Optional[UpdateResult](UpdateResult.from_json(last_update.value(), True))
    var updating = present(document, "updating", True)
    if updating:
        beat.updating = Optional[Version](Version.from_json(updating.value(), True))
    var services_value = present(document, "services", True)
    var features_value = present(document, "agent_features", True)
    var step_value = present(document, "step", True)
    var commit_value = present(document, "commit", True)
    var step_secs_value = present(document, "step_secs", True)
    var pending_value = present(document, "promotion_pending", True)
    var deferred_value = present(document, "deferred", True)
    var agent_value = present(document, "agent", True)
    beat.sent_unix = lenient_u64(document, "sent_unix", True)
    beat.cert_not_after_unix = lenient_u64(document, "cert_not_after_unix", True)
    beat.last_renew_error = read_renew_error(document, True)
    beat.record_try = lenient_u64(document, "record_try", True)
    beat.local_halt = lenient_local_halt(document, "local_halt", True)
    beat.maintenance = lenient_string(document, "maintenance", True)

    # The facts that did not read, with the error of each, in the order the Rust crate meets them.
    var facts = List[String]()
    var whys = List[String]()
    var services_why = List[String]()
    if services_value:
        var entries = services_value.take()
        scrub_service_facts(entries, facts, whys)
        try:
            beat.services = read_services(Optional[JsonValue](entries^), False)
        except e:
            services_why.append(e.text.copy())
    try:
        beat.agent_features = read_features(features_value^, False)
    except e:
        facts.append("agent_features")
        whys.append(String("agent_features: ") + e.text)
    if step_value:
        try:
            beat.step = Optional[StepRun](StepRun.from_json(step_value.value(), False))
        except e:
            facts.append("step")
            whys.append(String("step: ") + e.text)
    if commit_value:
        try:
            beat.commit = Optional[CommitState](CommitState.from_json(commit_value.value()))
        except e:
            facts.append("commit")
            whys.append(String("commit: ") + e.text)
    try:
        beat.step_secs = StepSecs.from_json(step_secs_value^, False)
    except e:
        facts.append("step_secs")
        whys.append(String("step_secs: ") + e.text)
    if pending_value:
        try:
            beat.promotion_pending = read_bool(pending_value.value())
        except e:
            facts.append("promotion_pending")
            whys.append(String("promotion_pending: ") + e.text)
    if deferred_value:
        try:
            beat.deferred = Optional[DeferredReport](DeferredReport.from_json(deferred_value.value(), False))
        except e:
            facts.append("deferred")
            whys.append(String("deferred: ") + e.text)
    if agent_value:
        try:
            beat.agent = Optional[Agent](Agent.from_json(agent_value.value(), False))
        except e:
            facts.append("agent")
            whys.append(String("agent: ") + e.text)

    var services_dropped = Optional[String]()
    if len(services_why) > 0:
        services_dropped = Optional[String](_joined(services_why))
    var extras_dropped = Optional[String]()
    if len(whys) > 0:
        extras_dropped = Optional[String](_joined(whys))
    return HeartbeatRead(beat^, services_dropped^, extras_dropped^, _sorted_once(facts))


def without_droppable(document: JsonValue) -> Optional[HeartbeatRead]:
    """The heartbeat in `document` with each bad droppable value dropped, if what is left is a heartbeat; none when it
    is not (a document that is no heartbeat beyond its droppable values).
    """
    try:
        return Optional[HeartbeatRead](_loose(document))
    except:
        return Optional[HeartbeatRead]()


def drop_legacy_entry(mut read: HeartbeatRead, legacy: String):
    """Drops the `services` list of `read` if it names `legacy`. A list that is still there has not been dropped for
    another reason, so its reason is the only one.
    """
    var names_it = False
    if read.beat.services:
        ref list = read.beat.services.value()
        for i in range(len(list)):
            if list[i].name == legacy:
                names_it = True
    if names_it:
        read.beat.services = Optional[List[ServiceBeat]]()
        read.services_dropped = Optional[String](legacy + " is the top level of a heartbeat, not a service")


def read_heartbeat(body: List[UInt8], legacy: Optional[String]) raises WireError -> HeartbeatRead:
    """Reads a heartbeat, keeping a host whose `services` list, or one of its optional facts, is bad.

    A bad list (see the field `services` of `Heartbeat`) is dropped and the rest is read, so the host is answered as a
    legacy-service-only host and its legacy updates go on. A bad optional fact is dropped the same way, on its own: a
    host never loses its legacy updates to a field the coordinator could do without. Anything else that is wrong with
    the heartbeat is an error, as for `Heartbeat.from_json`: the strict read's.

    `legacy` is the legacy service (the coordinator's `--legacy-service`), whose state is the top level of a heartbeat
    and so is no entry of its list: a list that names it is dropped like a bad one, with the reason `<name> is the top
    level of a heartbeat, not a service`. With none no name is reserved. The name is not applied to a heartbeat that
    announces `ORDER_FEATURE` in `agent_features`: its top level is the agent itself, so a list that names the legacy
    service is kept.
    """
    var document: JsonValue
    try:
        document = parse_json_bytes(body)
    except e:
        raise WireError(String(e))
    var strict_error = Optional[WireError]()
    var read = Optional[HeartbeatRead]()
    try:
        read = Optional[HeartbeatRead](
            HeartbeatRead(Heartbeat.from_json(document, True), Optional[String](), Optional[String](), List[String]())
        )
    except why:
        strict_error = Optional[WireError](why^)
    if strict_error:
        var loose = without_droppable(document)
        if not loose:
            raise strict_error.take()
        if not loose.value().services_dropped and not loose.value().extras_dropped:
            # Nothing the loose read dropped explains the refusal.
            raise strict_error.take()
        read = loose^
    var result = read.take()
    if legacy:
        var announces_order = False
        for i in range(len(result.beat.agent_features)):
            if result.beat.agent_features[i] == String(ORDER_FEATURE):
                announces_order = True
        if not announces_order:
            drop_legacy_entry(result, legacy.value())
    return result^
