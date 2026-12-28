# =============================================================================
# policy.mojo -- the rollout policy of a host group.
# =============================================================================
#
# The port of the policy closure of crates/hostkeeper-coordinator/src: `Advance` (stages.rs), `Rollback` and
# `FailThreshold` (reconcile.rs), `FailedHosts` (failed_hosts.rs), `DeferBackoff` (defer.rs), then `PolicyStage`,
# `PolicyCanary`, `PolicyError` and `Policy` (host_groups.rs), with the serde form of each (the keys at their default
# are not written, `deny_unknown_fields`, `{}` reads as the default) and `Policy.check`. The `Maintenance` table is in
# policy_maintenance.mojo.
#
# `Policy.plan` is not ported as a value: nothing in the store reads a `Plan`. What `Policy.check` takes of it, the
# refusal of a list of stages (`Plan::read`), is `Policy.check_stages`. Not ported: `changed_keys` and the logic of the
# plan, the failed-host ceiling, the backoff's `wait` and `FailThreshold.hosts` (the service logic the store never
# calls).
# =============================================================================

from json import JsonValue

from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    bool_or,
    deny_unknown,
    field_names,
    json_array,
    json_string,
    member,
    present,
    read_array,
    read_u32,
    req_u32,
    struct_object,
    u32_or,
    u64_or,
    unknown_variant,
    variant_name,
)
from hostkeeper_coordinator_store.errors import MAX_COUNT
from hostkeeper_coordinator_store.policy_maintenance import Maintenance, RangeError

comptime MAX_STAGES: Int = 16
"""The most stages a plan may have."""

comptime MAX_BAKE_BEATS: UInt32 = 100
"""The most healthy beats a stage bakes (bake.rs)."""

comptime MAX_LIVE_ROLLOUTS: UInt32 = 16
"""The most packages of one group that may roll at once, when its policy names a number."""

comptime DEFAULT_MAX_UPDATING: UInt32 = MAX_COUNT
"""A group's `max_updating` when its policy names none: the whole stage."""

comptime MAX_BACKOFF_SECS: UInt64 = 7 * 24 * 3600
"""The longest cap a definition may set: a week."""

comptime MAX_FACTOR: UInt32 = 16
"""The largest factor a definition may set."""


def GROUP_DEFAULT_STAGES() -> List[UInt32]:
    """The percents of a group's stages when its policy names none: half the hosts, then all of them."""
    var out = List[UInt32]()
    out.append(50)
    out.append(100)
    return out^


struct Advance(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """How the plan enters a stage: by itself once the stage before is done (`auto`, the default), or by an operator
    (`manual`)."""

    var _index: Int

    comptime AUTO = Advance(0)
    comptime MANUAL = Advance(1)

    def __init__(out self, index: Int):
        self._index = index

    @staticmethod
    def from_json(value: JsonValue) raises JsonError -> Self:
        """The mode a JSON string names (`auto` or `manual`)."""
        var name = variant_name(value)
        if name == "auto":
            return Self.AUTO
        if name == "manual":
            return Self.MANUAL
        raise unknown_variant(name, field_names("auto manual"))

    def as_text(self) -> String:
        """The mode's name as written."""
        if self._index == 0:
            return String("auto")
        return String("manual")

    def to_json(self) -> JsonValue:
        """The mode as a JSON string."""
        return json_string(self.as_text())

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_text())


struct Rollback(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Whether the coordinator may roll a service back by itself: `manual` (the default) or `automatic`."""

    var _index: Int

    comptime MANUAL = Rollback(0)
    comptime AUTOMATIC = Rollback(1)

    def __init__(out self, index: Int):
        self._index = index

    @staticmethod
    def from_json(value: JsonValue) raises JsonError -> Self:
        """The mode a JSON string names (`manual` or `automatic`)."""
        var name = variant_name(value)
        if name == "manual":
            return Self.MANUAL
        if name == "automatic":
            return Self.AUTOMATIC
        raise unknown_variant(name, field_names("manual automatic"))

    def as_text(self) -> String:
        """The mode's name as written."""
        if self._index == 0:
            return String("manual")
        return String("automatic")

    def to_json(self) -> JsonValue:
        """The mode as a JSON string."""
        return json_string(self.as_text())

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_text())


struct FailedHosts(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What a host that failed does to the rest of its stage: `stop` holds it, `continue` (the default) goes on."""

    var _index: Int

    comptime STOP = FailedHosts(0)
    comptime CONTINUE = FailedHosts(1)

    def __init__(out self, index: Int):
        self._index = index

    @staticmethod
    def from_json(value: JsonValue) raises JsonError -> Self:
        """The mode a JSON string names (`stop` or `continue`)."""
        var name = variant_name(value)
        if name == "stop":
            return Self.STOP
        if name == "continue":
            return Self.CONTINUE
        raise unknown_variant(name, field_names("stop continue"))

    def as_text(self) -> String:
        """The mode's name as written."""
        if self._index == 0:
            return String("stop")
        return String("continue")

    def to_json(self) -> JsonValue:
        """The mode as a JSON string."""
        return json_string(self.as_text())

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_text())


struct FailThreshold(Copyable, Equatable, Movable):
    """How many hosts must fail an update to the desired version before an `automatic` service rolls back: the larger
    of `min_hosts` and `percent` of the live hosts, rounded up. `deny_unknown_fields`; every key defaulted."""

    var percent: UInt32
    """The share of live hosts, 1 to 100."""
    var min_hosts: UInt32
    """The fewest hosts, at least 1."""

    def __init__(out self):
        """A quarter of the hosts and at least two."""
        self.percent = 25
        self.min_hosts = 2

    def __init__(out self, percent: UInt32, min_hosts: UInt32):
        self.percent = percent
        self.min_hosts = min_hosts

    @staticmethod
    def from_json(value: JsonValue, strict: Bool) raises JsonError -> Self:
        """The threshold a JSON object holds."""
        var obj = struct_object(value, "struct FailThreshold", "percent? min_hosts?", strict)
        deny_unknown(obj, field_names("percent min_hosts"))
        return Self(u32_or(obj, "percent", 25, strict), u32_or(obj, "min_hosts", 2, strict))

    def to_json(self) -> JsonValue:
        """Both keys, as the derive writes them."""
        var w = ObjectWriter(False)
        w.put_u32("percent", self.percent)
        w.put_u32("min_hosts", self.min_hosts)
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return self.percent == other.percent and self.min_hosts == other.min_hosts

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct DeferBackoff(Copyable, Equatable, Movable):
    """How long a deferred host is left alone before it is ordered again. `deny_unknown_fields`; every key defaulted."""

    var initial_secs: UInt64
    """The wait after the first deferral of a version, in seconds."""
    var factor: UInt32
    """What each further deferral of the same version multiplies the wait by."""
    var max_secs: UInt64
    """The longest the backoff grows to, in seconds."""

    def __init__(out self):
        """300 seconds, doubling, capped at 3600."""
        self.initial_secs = 300
        self.factor = 2
        self.max_secs = 3600

    def __init__(out self, initial_secs: UInt64, factor: UInt32, max_secs: UInt64):
        self.initial_secs = initial_secs
        self.factor = factor
        self.max_secs = max_secs

    @staticmethod
    def from_json(value: JsonValue, strict: Bool) raises JsonError -> Self:
        """The backoff a JSON object holds."""
        var obj = struct_object(value, "struct DeferBackoff", "initial_secs? factor? max_secs?", strict)
        deny_unknown(obj, field_names("initial_secs factor max_secs"))
        return Self(
            u64_or(obj, "initial_secs", 300, strict),
            u32_or(obj, "factor", 2, strict),
            u64_or(obj, "max_secs", 3600, strict),
        )

    def to_json(self) -> JsonValue:
        """All three keys, as the derive writes them."""
        var w = ObjectWriter(False)
        w.put_u64("initial_secs", self.initial_secs)
        w.put_u32("factor", self.factor)
        w.put_u64("max_secs", self.max_secs)
        return w^.build()

    def check(self) raises RangeError:
        """Why the values cannot be used, if they cannot: an initial wait of zero would not wait, a factor of zero or
        over `MAX_FACTOR` is a typo, and the cap must hold the initial wait and stay within `MAX_BACKOFF_SECS`."""
        if self.initial_secs == 0:
            raise RangeError("initial_secs is 0")
        if self.factor < 1 or self.factor > MAX_FACTOR:
            raise RangeError(String("factor is not 1 to ") + String(MAX_FACTOR))
        if self.max_secs < self.initial_secs:
            raise RangeError("max_secs is under initial_secs")
        if self.max_secs > MAX_BACKOFF_SECS:
            raise RangeError(String("max_secs is over ") + String(MAX_BACKOFF_SECS))

    def __eq__(self, other: Self) -> Bool:
        return (
            self.initial_secs == other.initial_secs
            and self.factor == other.factor
            and self.max_secs == other.max_secs
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct PolicyStage(Copyable, Equatable, Movable):
    """One stage of a group's update plan: the percent of the group's eligible hosts it reaches, and how the plan enters
    it. `deny_unknown_fields`."""

    var percent: UInt32
    """1 to 100, rising from one stage to the next, the last 100."""
    var advance: Advance
    """By itself (the default, not written) or by an operator."""

    def __init__(out self, percent: UInt32, advance: Advance = Advance.AUTO):
        self.percent = percent
        self.advance = advance

    @staticmethod
    def from_json(value: JsonValue, strict: Bool) raises JsonError -> Self:
        """The stage a JSON object holds."""
        var obj = struct_object(value, "struct PolicyStage", "percent advance?", strict)
        deny_unknown(obj, field_names("percent advance"))
        var percent = req_u32(obj, "percent", strict)
        var advance = Advance.AUTO
        var found = member(obj, "advance", strict)
        if found:
            advance = Advance.from_json(found.value())
        return Self(percent, advance)

    def to_json(self) -> JsonValue:
        """`percent`, and `advance` unless it is `auto`."""
        var w = ObjectWriter(False)
        w.put_u32("percent", self.percent)
        if self.advance != Advance.AUTO:
            w.put("advance", self.advance.to_json())
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return self.percent == other.percent and self.advance == other.advance

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct PolicyCanary(Copyable, Equatable, Movable):
    """A group's canary: the hosts that go alone first. `deny_unknown_fields`."""

    var count: UInt32
    """1 to `MAX_COUNT`."""

    def __init__(out self, count: UInt32):
        self.count = count

    @staticmethod
    def from_json(value: JsonValue, strict: Bool) raises JsonError -> Self:
        """The canary a JSON object holds."""
        var obj = struct_object(value, "struct PolicyCanary", "count", strict)
        deny_unknown(obj, field_names("count"))
        return Self(req_u32(obj, "count", strict))

    def to_json(self) -> JsonValue:
        """`{"count": n}`."""
        var w = ObjectWriter(False)
        w.put_u32("count", self.count)
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return self.count == other.count

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct PolicyError(Copyable, Equatable, Movable, Writable):
    """A policy key out of its range: the key, and why. Its text is `<key>: <why>`."""

    var key: String
    """The key, as the policy spells it."""
    var why: String
    """What is wrong with it."""

    def __init__(out self, var key: String, var why: String):
        self.key = key^
        self.why = why^

    def __eq__(self, other: Self) -> Bool:
        return self.key == other.key and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.key, ": ", self.why)


def _same_canary(a: Optional[PolicyCanary], b: Optional[PolicyCanary]) -> Bool:
    if a:
        if b:
            return a.value() == b.value()
        return False
    if b:
        return False
    return True


def _same_u32(a: Optional[UInt32], b: Optional[UInt32]) -> Bool:
    if a:
        if b:
            return a.value() == b.value()
        return False
    if b:
        return False
    return True


struct Policy(Copyable, Equatable, Movable):
    """The rollout policy of every package of a group. Each key at its default is not written, so a group that names none
    is written `{}`. `deny_unknown_fields`; every key defaulted."""

    var stages: List[PolicyStage]
    """The stages; none is the group's default plan, 50 and 100 percent (`GROUP_DEFAULT_STAGES`)."""
    var canary: Optional[PolicyCanary]
    """The canary, which goes before the first stage."""
    var bake_beats: UInt32
    """Healthy beats before a stage is done, 0 to `MAX_BAKE_BEATS`."""
    var rollback: Rollback
    """Whether the coordinator rolls back by itself."""
    var rollback_after_failed: FailThreshold
    """How many failed hosts make an automatic rollback."""
    var failed_hosts: FailedHosts
    """What a host that failed does to the rest of its stage."""
    var defer_backoff: DeferBackoff
    """How long a deferred host is left alone."""
    var max_updating: UInt32
    """The most hosts of the group updating one package at once, 0 to `MAX_COUNT`; 0 holds the group; the default is the
    whole stage (`DEFAULT_MAX_UPDATING`)."""
    var min_up: UInt32
    """The fewest of the group's live hosts that stay up for a package, 0 to `MAX_COUNT`."""
    var live_rollouts: Optional[UInt32]
    """How many of the group's packages may roll at once, 1 to `MAX_LIVE_ROLLOUTS`; none: the coordinator's."""
    var maintenance: Maintenance
    """The maintenance settings of the group's hosts."""
    var self_heal_paused: Bool
    """Whether what the coordinator does by itself to get a service serving again is paused for the group's hosts."""

    def __init__(out self):
        """The default policy: every key at its default."""
        self.stages = List[PolicyStage]()
        self.canary = Optional[PolicyCanary]()
        self.bake_beats = 0
        self.rollback = Rollback.MANUAL
        self.rollback_after_failed = FailThreshold()
        self.failed_hosts = FailedHosts.CONTINUE
        self.defer_backoff = DeferBackoff()
        self.max_updating = DEFAULT_MAX_UPDATING
        self.min_up = 0
        self.live_rollouts = Optional[UInt32]()
        self.maintenance = Maintenance()
        self.self_heal_paused = False

    @staticmethod
    def from_json(value: JsonValue, strict: Bool) raises JsonError -> Self:
        """The policy a JSON value holds (`strict`: serde reading the text itself, so a key named twice is refused)."""
        var obj = struct_object(
            value,
            "struct Policy",
            "stages? canary? bake_beats? rollback? rollback_after_failed? failed_hosts? defer_backoff? max_updating?"
            " min_up? live_rollouts? maintenance? self_heal_paused?",
            strict,
        )
        deny_unknown(
            obj,
            field_names(
                "stages canary bake_beats rollback rollback_after_failed failed_hosts defer_backoff max_updating"
                " min_up live_rollouts maintenance self_heal_paused"
            ),
        )
        var out = Self()
        var stages = member(obj, "stages", strict)
        if stages:
            var items = read_array(stages.value())
            for i in range(len(items)):
                out.stages.append(PolicyStage.from_json(items[i], strict))
        var canary = present(obj, "canary", strict)
        if canary:
            out.canary = Optional[PolicyCanary](PolicyCanary.from_json(canary.value(), strict))
        out.bake_beats = u32_or(obj, "bake_beats", 0, strict)
        var rollback = member(obj, "rollback", strict)
        if rollback:
            out.rollback = Rollback.from_json(rollback.value())
        var threshold = member(obj, "rollback_after_failed", strict)
        if threshold:
            out.rollback_after_failed = FailThreshold.from_json(threshold.value(), strict)
        var failed = member(obj, "failed_hosts", strict)
        if failed:
            out.failed_hosts = FailedHosts.from_json(failed.value())
        var backoff = member(obj, "defer_backoff", strict)
        if backoff:
            out.defer_backoff = DeferBackoff.from_json(backoff.value(), strict)
        out.max_updating = u32_or(obj, "max_updating", DEFAULT_MAX_UPDATING, strict)
        out.min_up = u32_or(obj, "min_up", 0, strict)
        var live = present(obj, "live_rollouts", strict)
        if live:
            out.live_rollouts = Optional[UInt32](read_u32(live.value()))
        var maintenance = member(obj, "maintenance", strict)
        if maintenance:
            out.maintenance = Maintenance.from_json(maintenance.value(), strict)
        out.self_heal_paused = bool_or(obj, "self_heal_paused", False, strict)
        return out^

    def to_json(self) -> JsonValue:
        """The policy as serde writes it: each key at its default left out, the others in the order of the struct."""
        var w = ObjectWriter(False)
        if len(self.stages) > 0:
            var items = List[JsonValue]()
            for i in range(len(self.stages)):
                items.append(self.stages[i].to_json())
            w.put("stages", json_array(items^))
        if self.canary:
            w.put("canary", self.canary.value().to_json())
        if self.bake_beats != 0:
            w.put_u32("bake_beats", self.bake_beats)
        if self.rollback != Rollback.MANUAL:
            w.put("rollback", self.rollback.to_json())
        if self.rollback_after_failed != FailThreshold():
            w.put("rollback_after_failed", self.rollback_after_failed.to_json())
        if self.failed_hosts != FailedHosts.CONTINUE:
            w.put("failed_hosts", self.failed_hosts.to_json())
        if self.defer_backoff != DeferBackoff():
            w.put("defer_backoff", self.defer_backoff.to_json())
        if self.max_updating != DEFAULT_MAX_UPDATING:
            w.put_u32("max_updating", self.max_updating)
        if self.min_up != 0:
            w.put_u32("min_up", self.min_up)
        if self.live_rollouts:
            w.put_u32("live_rollouts", self.live_rollouts.value())
        if self.maintenance != Maintenance():
            w.put("maintenance", self.maintenance.to_json())
        if self.self_heal_paused:
            w.put_bool("self_heal_paused", True)
        return w^.build()

    def check_stages(self) raises PolicyError:
        """Whether the stages make a plan (`Policy::plan`'s refusals, `Plan::read`): none is the default plan (50 and
        100); else 1 to `MAX_STAGES` stages, each a percent from 1 to 100 that rises, the last 100."""
        if len(self.stages) == 0:
            return
        if len(self.stages) > MAX_STAGES:
            raise PolicyError("stages", String("stages lists 1 to ") + String(MAX_STAGES) + " stages")
        var last = UInt32(0)
        for i in range(len(self.stages)):
            var percent = self.stages[i].percent
            if percent < 1 or percent > 100 or percent <= last:
                raise PolicyError("stages", "stages are percents from 1 to 100 that rise")
            last = percent
        if last != 100:
            raise PolicyError("stages", "the last stage is 100")

    def check(self) raises PolicyError:
        """Whether every key is in its range; the first key, in the order of the policy, that is not is named."""
        self.check_stages()
        if self.canary:
            var count = self.canary.value().count
            if count < 1 or count > MAX_COUNT:
                raise PolicyError("canary", String("the count is not 1 to ") + String(MAX_COUNT))
        if self.bake_beats > MAX_BAKE_BEATS:
            raise PolicyError("bake_beats", String("is over ") + String(MAX_BAKE_BEATS))
        var threshold = self.rollback_after_failed.copy()
        if threshold.percent < 1 or threshold.percent > 100:
            raise PolicyError("rollback_after_failed", "percent is not 1 to 100")
        if threshold.min_hosts < 1 or threshold.min_hosts > MAX_COUNT:
            raise PolicyError("rollback_after_failed", String("min_hosts is not 1 to ") + String(MAX_COUNT))
        try:
            self.defer_backoff.check()
        except e:
            raise PolicyError("defer_backoff", e.why.copy())
        if self.max_updating > MAX_COUNT:
            raise PolicyError("max_updating", String("is over ") + String(MAX_COUNT))
        if self.min_up > MAX_COUNT:
            raise PolicyError("min_up", String("is over ") + String(MAX_COUNT))
        if self.live_rollouts:
            var n = self.live_rollouts.value()
            if n < 1 or n > MAX_LIVE_ROLLOUTS:
                raise PolicyError("live_rollouts", String("is not 1 to ") + String(MAX_LIVE_ROLLOUTS))
        try:
            self.maintenance.check()
        except e:
            raise PolicyError("maintenance", e.why.copy())

    def __eq__(self, other: Self) -> Bool:
        return (
            self.stages == other.stages
            and _same_canary(self.canary, other.canary)
            and self.bake_beats == other.bake_beats
            and self.rollback == other.rollback
            and self.rollback_after_failed == other.rollback_after_failed
            and self.failed_hosts == other.failed_hosts
            and self.defer_backoff == other.defer_backoff
            and self.max_updating == other.max_updating
            and self.min_up == other.min_up
            and _same_u32(self.live_rollouts, other.live_rollouts)
            and self.maintenance == other.maintenance
            and self.self_heal_paused == other.self_heal_paused
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
