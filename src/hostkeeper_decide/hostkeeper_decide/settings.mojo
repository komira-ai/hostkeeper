# =============================================================================
# settings.mojo -- the settings a service definition holds: canary, deferral backoff, rollback
# threshold, version scheme, failed-hosts setting, and the group a definition was made for.
# =============================================================================
#
# The port of the data of crates/hostkeeper-coordinator/src/canary.rs (`Canary`), defer.rs
# (`DeferBackoff`, with `wait` and `check`), reconcile.rs (`Rollback`, `FailThreshold`),
# services.rs (`VersionScheme`), failed_hosts.rs (`FailedHosts`, `clears_by_itself`),
# host_groups.rs (`GroupName`) and group_scope.rs (`GroupScope`, the data only).
# =============================================================================

from hostkeeper_wire import Outcome, Phase, RoleName, UpdateResult, Version

from hostkeeper_decide.consts import (
    CLEARS_BY_ITSELF,
    MAX_BACKOFF_SECS,
    MAX_FACTOR,
    sat_add,
    sat_mul,
    sat_pow,
    sat_sub,
)


@fieldwise_init
struct Canary(Copyable, Equatable, Movable):
    """The hosts of a service that go alone first: `canary = { count = n }` (canary.rs)."""

    var count: Int
    """How many hosts."""

    def __eq__(self, other: Self) -> Bool:
        return self.count == other.count

    def __ne__(self, other: Self) -> Bool:
        return self.count != other.count


@fieldwise_init
struct VersionScheme(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """How the versions of a service are ordered: `SEMVER`, the one scheme and the default (services.rs)."""

    var _index: Int

    comptime SEMVER = VersionScheme(0)
    """Semantic versions, as `Version` reads them."""

    def parses(self, version: Version) -> Bool:
        """Whether the scheme can order `version`, which `Version.parse` has accepted already. `SEMVER`: the version
        starts with its release numbers, one or more decimal numbers split by single dots, each fitting 64 bits and
        without a leading zero (`0` itself is one), and then ends or goes on with `-`, `+` or `~`: `1.0`,
        `0.1.10+g0123456789ab-8` and `1.2.3~rc1-1` are read; `1..2`, `1.`, `1.0a`, `01.2` and a number past 64 bits
        are not."""
        var text = version.as_str()
        var bytes = text.as_bytes()
        var end = 0
        while end < len(bytes):
            var byte = Int(bytes[end])
            if not (byte >= 48 and byte <= 57) and byte != 46:
                break
            end += 1
        var part = String()
        for i in range(end + 1):
            if i < end and Int(bytes[i]) != 46:
                part += chr(Int(bytes[i]))
                continue
            if not _is_u64_part(part):
                return False
            part = String()
        if end < len(bytes):
            var next = Int(bytes[end])
            return next == 45 or next == 43 or next == 126
        return True

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index


def _is_u64_part(part: String) -> Bool:
    """Whether `part` is a decimal number that fits 64 bits, with no leading zero unless it is `0`."""
    var bytes = part.as_bytes()
    if len(bytes) == 0:
        return False
    if len(bytes) > 1 and Int(bytes[0]) == 48:
        return False
    if len(bytes) > 20:
        return False
    if len(bytes) == 20:
        return part <= String("18446744073709551615")
    return True


@fieldwise_init
struct Rollback(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """Whether the coordinator may roll a service back by itself: `MANUAL` (the default) or `AUTOMATIC`
    (reconcile.rs)."""

    var _index: Int

    comptime MANUAL = Rollback(0)
    """Only an operator or CI sets an older desired version."""
    comptime AUTOMATIC = Rollback(1)
    """The coordinator sets the last good version when a release fails on enough hosts."""

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def as_str(self) -> StaticString:
        """The word of the rollout file."""
        if self._index == 0:
            return "manual"
        return "automatic"


@fieldwise_init
struct FailThreshold(Copyable, Equatable, Movable):
    """How many hosts must fail an update to the desired version before an `automatic` service rolls back: the larger
    of `min_hosts` and `percent` of the live hosts, rounded up (reconcile.rs)."""

    var percent: Int
    """The share of live hosts, 1 to 100."""
    var min_hosts: Int
    """The fewest hosts, at least 1."""

    @staticmethod
    def default() -> Self:
        """A quarter of the hosts and at least two."""
        return Self(25, 2)

    def hosts(self, live: Int) -> Int:
        """How many failed hosts it takes when `live` hosts are live."""
        var share = (self.percent * live + 99) // 100
        if share > self.min_hosts:
            return share
        return self.min_hosts

    def __eq__(self, other: Self) -> Bool:
        return self.percent == other.percent and self.min_hosts == other.min_hosts

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct DeferBackoff(Copyable, Equatable, Movable):
    """How long a deferred host is left alone before it is ordered again (defer.rs)."""

    var initial_secs: Int
    """The wait after the first deferral of a version, in seconds."""
    var factor: Int
    """What each further deferral of the same version multiplies the wait by."""
    var max_secs: Int
    """The longest the backoff grows to, in seconds. It does not cap the host's own `retry_after_secs`."""

    @staticmethod
    def default() -> Self:
        """300 seconds, doubling, capped at 3600."""
        return Self(300, 2, 3600)

    def wait(self, episodes: Int, retry_after_secs: Int) -> Int:
        """The wait after the `episodes`-th deferral of one version, when the host asked for `retry_after_secs`: the
        grown backoff, capped at `max_secs`, or the host's number if larger. Only the backoff is capped."""
        var growth = sat_pow(self.factor, sat_sub(episodes, 1))
        var grown = sat_mul(self.initial_secs, growth)
        var capped = grown
        if self.max_secs < capped:
            capped = self.max_secs
        if retry_after_secs > capped:
            return retry_after_secs
        return capped

    def check(self) -> Optional[String]:
        """Why the values cannot be used, if they cannot: an initial wait of zero, a factor of zero or over
        `MAX_FACTOR`, a cap under the initial wait or over `MAX_BACKOFF_SECS`."""
        if self.initial_secs == 0:
            return Optional[String]("initial_secs is 0")
        if self.factor < 1 or self.factor > MAX_FACTOR:
            return Optional[String](String("factor is not 1 to ", MAX_FACTOR))
        if self.max_secs < self.initial_secs:
            return Optional[String]("max_secs is under initial_secs")
        if self.max_secs > MAX_BACKOFF_SECS:
            return Optional[String](String("max_secs is over ", MAX_BACKOFF_SECS))
        return Optional[String]()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.initial_secs == other.initial_secs
            and self.factor == other.factor
            and self.max_secs == other.max_secs
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct FailedHosts(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """What a host that failed the desired version does to the rest of its stage: `STOP` or `CONTINUE`, a host group's
    `failed_hosts` (failed_hosts.rs)."""

    var _index: Int

    comptime STOP = FailedHosts(0)
    """It holds its stage until an operator resolves it."""
    comptime CONTINUE = FailedHosts(1)
    """Its stage counts it as done, failed, and the plan goes on (a group's default)."""

    @staticmethod
    def default() -> Self:
        """`CONTINUE`, the policy a group has when it names none (`#[default]` of failed_hosts.rs)."""
        return Self.CONTINUE

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index


def clears_by_itself(report: UpdateResult) -> Bool:
    """Whether `report` is a failure the host can clear by itself: its reason is one of `CLEARS_BY_ITSELF`, and it
    failed before it changed anything (no phase, or before the commit)."""
    if report.outcome != Outcome.FAILED:
        return False
    if report.phase:
        if report.phase.value() != Phase.BEFORE_COMMIT:
            return False
    if not report.reason:
        return False
    var reasons = CLEARS_BY_ITSELF()
    for i in range(len(reasons)):
        if report.reason.value().as_str() == reasons[i]:
            return True
    return False


struct BadGroupName(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The text is no group name: a group is named as a role is."""

    def __init__(out self):
        pass

    def __eq__(self, other: Self) -> Bool:
        return True

    def __ne__(self, other: Self) -> Bool:
        return False

    def write_to(self, mut writer: Some[Writer]):
        writer.write("not a host group name: 1 to 32 bytes of a-z, 0-9 and -, starting with a letter")


struct GroupName(Copyable, Equatable, Movable, Writable):
    """The name of a host group: any `RoleName` (host_groups.rs)."""

    var _name: String

    def __init__(out self, *, _checked: String):
        """For `parse` alone, with a text that is a role name."""
        self._name = _checked.copy()

    @staticmethod
    def parse(text: String) raises BadGroupName -> Self:
        """The group name `text` is, or the refusal."""
        try:
            _ = RoleName.parse(text)
        except:
            raise BadGroupName()
        return Self(_checked=text)

    def as_str(self) -> String:
        """The name as text."""
        return self._name.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._name == other._name

    def __ne__(self, other: Self) -> Bool:
        return self._name != other._name

    def __lt__(self, other: Self) -> Bool:
        return self._name < other._name

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._name)


struct GroupScope(Copyable, Equatable, Movable):
    """The host group a `ServiceDef` was made for, and what the group's policy says that no key of the definition does
    (group_scope.rs; the data only)."""

    var group: GroupName
    """The group."""
    var live_rollouts: Optional[Int]
    """How many of the group's packages may roll at once; none: the coordinator's `--live-rollouts`."""
    var max_updating: Int
    """How many hosts of the group may hold a slot of one package at once: the policy's `max_updating`."""
    var failed_hosts: FailedHosts
    """What a host that failed the desired version does to the rest of its stage: the policy's `failed_hosts`."""
    var self_heal_paused: Bool
    """Whether the group pauses self-healing: the policy's `self_heal_paused`."""

    def __init__(
        out self,
        var group: GroupName,
        live_rollouts: Optional[Int],
        max_updating: Int,
        failed_hosts: FailedHosts,
        self_heal_paused: Bool,
    ):
        self.group = group^
        self.live_rollouts = live_rollouts
        self.max_updating = max_updating
        self.failed_hosts = failed_hosts
        self.self_heal_paused = self_heal_paused

    def __eq__(self, other: Self) -> Bool:
        return (
            self.group == other.group
            and self.live_rollouts == other.live_rollouts
            and self.max_updating == other.max_updating
            and self.failed_hosts == other.failed_hosts
            and self.self_heal_paused == other.self_heal_paused
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
