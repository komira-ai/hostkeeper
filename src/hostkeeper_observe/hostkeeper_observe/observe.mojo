# =============================================================================
# observe.mojo -- the values of an observation: one consistent snapshot of a service from the service manager, the running
# process and the health URL (design section 5.8).
# =============================================================================
#
# The port of the types of crates/hostkeeper-observe/src/observe.rs; the observer that makes them is `observer`. The rules of
# a round, in order, are documented there.
#
# Deviations from the Rust: an enum with data is a struct with a `kind` and the fields of every case (H16's shape), the fields
# of a case that is not the value's own holding their defaults, which equality ignores; the one enum with no data and its
# `token()` is a struct over an integer; `VersionView` keeps the version of both `RECORDED` and `MISMATCH` in `version` (a
# field `recorded` would clash with the constructor of that name); `Ports` is the four type parameters of `Observer`;
# `ObserveOptions` is `ObserveOptions()` for the Rust `Default`.
# =============================================================================

from hostkeeper_config import debug_str
from hostkeeper_config._text import same_optional
from hostkeeper_config.manifest import Manifest

from hostkeeper_observe.limits import debug_text
from hostkeeper_observe.ports import UnitRestarts

comptime PORT_PLACEHOLDER = "{port}"
"""The placeholder of the health URL that each instance's port replaces."""


struct Current(Copyable, Equatable, Movable, Writable):
    """What the manifest of `current` says the observer needs."""

    var run: List[String]
    """`[units] run`."""
    var health_url: Optional[String]
    """`[health] url`, if any."""

    def __init__(out self, run: List[String], health_url: Optional[String]):
        self.run = run.copy()
        self.health_url = health_url.copy()

    @staticmethod
    def from_manifest(manifest: Manifest) -> Current:
        """The part of a loaded manifest the observer reads."""
        return Current(manifest.run.copy(), manifest.health_url.copy())

    def __eq__(self, other: Self) -> Bool:
        return self.run == other.run and same_optional(self.health_url, other.health_url)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        writer.write("Current { run: ", _debug_list(self.run), ", health_url: ", debug_text(self.health_url), " }")


def _debug_list(items: List[String]) -> String:
    """The texts as Rust's `Debug` writes a `Vec<String>`."""
    var out = String("[")
    for i in range(len(items)):
        if i > 0:
            out += ", "
        out += debug_str(items[i])
    out += "]"
    return out^


struct ServiceInput(Copyable, Equatable, Movable, Writable):
    """One service to observe."""

    var service: String
    """The service's name."""
    var current: Optional[Current]
    """The manifest of `current`; none when the service has no `current`."""
    var recorded_version: Optional[String]
    """The version the step record says is installed, if it says one."""

    def __init__(out self, service: String, current: Optional[Current], recorded_version: Optional[String]):
        self.service = service.copy()
        self.current = current.copy()
        self.recorded_version = recorded_version.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.service == other.service
            and same_optional(self.current, other.current)
            and same_optional(self.recorded_version, other.recorded_version)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        writer.write("ServiceInput { service: ", debug_str(self.service))
        if self.current:
            writer.write(", current: Some(", self.current.value(), ")")
        else:
            writer.write(", current: None")
        writer.write(", recorded_version: ", debug_text(self.recorded_version), " }")


@fieldwise_init
struct UnobservedReason(Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a round was discarded."""

    var _value: Int

    comptime MANAGER_ERROR = UnobservedReason(0)
    """The service manager could not be asked."""
    comptime PROC_ERROR = UnobservedReason(1)
    """The main process could not be read."""
    comptime HEALTH_ERROR = UnobservedReason(2)
    """A health probe could not be made."""
    comptime CHANGED_DURING_ROUND = UnobservedReason(3)
    """A unit's activity or main pid changed between the two reads of the unit set."""

    def token(self) -> String:
        """The reason as a stable token."""
        if self._value == 0:
            return "manager_error"
        if self._value == 1:
            return "proc_error"
        if self._value == 2:
            return "health_error"
        return "changed_during_round"

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        if self._value == 0:
            writer.write("ManagerError")
        elif self._value == 1:
            writer.write("ProcError")
        elif self._value == 2:
            writer.write("HealthError")
        else:
            writer.write("ChangedDuringRound")


struct ServiceState(Copyable, Equatable, Movable, Writable):
    """The service's state in one round."""

    comptime ABSENT: Int = 0
    """No `current`, or the manager knows none of the run units."""
    comptime STOPPED: Int = 1
    """Every run unit is inactive, failed or unknown to the manager."""
    comptime TRANSITIONING: Int = 2
    """A run unit is starting or stopping."""
    comptime UNOBSERVED: Int = 3
    """The round could not be observed; `detail` says what failed, for the operator."""
    comptime UNMONITORED: Int = 4
    """The manifest has no run units: there is nothing to observe."""
    comptime LIVE: Int = 5
    """At least one run unit is active."""
    var kind: Int
    """Which state this is."""
    var reason: UnobservedReason
    """Why the round was discarded, of `UNOBSERVED`."""
    var detail: String
    """What failed, of `UNOBSERVED`."""

    def __init__(out self, kind: Int, reason: UnobservedReason, detail: String):
        self.kind = kind
        self.reason = reason
        self.detail = detail.copy()

    @staticmethod
    def absent() -> Self:
        """No `current`, or no run unit known to the manager."""
        return Self(Self.ABSENT, UnobservedReason.MANAGER_ERROR, String())

    @staticmethod
    def stopped() -> Self:
        """Every run unit is stopped."""
        return Self(Self.STOPPED, UnobservedReason.MANAGER_ERROR, String())

    @staticmethod
    def transitioning() -> Self:
        """A run unit is starting or stopping."""
        return Self(Self.TRANSITIONING, UnobservedReason.MANAGER_ERROR, String())

    @staticmethod
    def unobserved(reason: UnobservedReason, detail: String) -> Self:
        """The round was discarded for `reason`; `detail` says what failed."""
        return Self(Self.UNOBSERVED, reason, detail)

    @staticmethod
    def unmonitored() -> Self:
        """The manifest runs no unit."""
        return Self(Self.UNMONITORED, UnobservedReason.MANAGER_ERROR, String())

    @staticmethod
    def live() -> Self:
        """At least one run unit is active."""
        return Self(Self.LIVE, UnobservedReason.MANAGER_ERROR, String())

    def token(self) -> String:
        """The state as a stable token."""
        if self.kind == Self.ABSENT:
            return "absent"
        if self.kind == Self.STOPPED:
            return "stopped"
        if self.kind == Self.TRANSITIONING:
            return "transitioning"
        if self.kind == Self.UNOBSERVED:
            return "unobserved"
        if self.kind == Self.UNMONITORED:
            return "unmonitored"
        return "live"

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.UNOBSERVED:
            return self.reason == other.reason and self.detail == other.detail
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        if self.kind == Self.ABSENT:
            writer.write("Absent")
        elif self.kind == Self.STOPPED:
            writer.write("Stopped")
        elif self.kind == Self.TRANSITIONING:
            writer.write("Transitioning")
        elif self.kind == Self.UNOBSERVED:
            writer.write(
                "Unobserved { reason: ", self.reason, ", detail: ",
                debug_str(self.detail), " }",
            )
        elif self.kind == Self.UNMONITORED:
            writer.write("Unmonitored")
        else:
            writer.write("Live")


struct VersionView(Copyable, Equatable, Movable, Writable):
    """What the round says of the running version."""

    comptime RECORDED: Int = 0
    """The version the step record names; `confirmed` when the running executable's digest is the sealed one, false when there
    was nothing to compare with or the check is off."""
    comptime MISMATCH: Int = 1
    """The running executable is not the one sealed for the recorded version."""
    comptime UNKNOWN: Int = 2
    """Live, but the version cannot be told: no main process, no recorded version, or the process changed while it was read."""
    comptime NOT_LIVE: Int = 3
    """Not live, or not observed."""
    var kind: Int
    """Which view this is."""
    var version: String
    """The recorded version, of `RECORDED` and `MISMATCH`."""
    var confirmed: Bool
    """Whether the digest confirmed it, of `RECORDED`."""
    var observed_note: String
    """What the digest was and was not, of `MISMATCH`."""

    def __init__(out self, kind: Int, version: String, confirmed: Bool, observed_note: String):
        self.kind = kind
        self.version = version.copy()
        self.confirmed = confirmed
        self.observed_note = observed_note.copy()

    @staticmethod
    def recorded(version: String, confirmed: Bool) -> Self:
        """The recorded version, confirmed or not."""
        return Self(Self.RECORDED, version, confirmed, String())

    @staticmethod
    def mismatch(recorded: String, observed_note: String) -> Self:
        """The running executable is not the sealed one of the `recorded` version."""
        return Self(Self.MISMATCH, recorded, False, observed_note)

    @staticmethod
    def unknown() -> Self:
        """Live, but the version cannot be told."""
        return Self(Self.UNKNOWN, String(), False, String())

    @staticmethod
    def not_live() -> Self:
        """Not live, or not observed."""
        return Self(Self.NOT_LIVE, String(), False, String())

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.RECORDED:
            return self.version == other.version and self.confirmed == other.confirmed
        if self.kind == Self.MISMATCH:
            return self.version == other.version and self.observed_note == other.observed_note
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it, but `confirmed`, a `Bool`, which Mojo writes `True` or `False` where Rust writes `true` or
        `false`."""
        if self.kind == Self.RECORDED:
            writer.write("Recorded { version: ", _quoted(self.version), ", confirmed: ", self.confirmed, " }")
        elif self.kind == Self.MISMATCH:
            writer.write("Mismatch { recorded: ", _quoted(self.version), ", observed_note: ", _quoted(self.observed_note), " }")
        elif self.kind == Self.UNKNOWN:
            writer.write("Unknown")
        else:
            writer.write("NotLive")


def _quoted(text: String) -> String:
    """`text` as Rust's `Debug` writes a `String`."""
    return debug_str(text)


@fieldwise_init
struct UnhealthyReason(Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a probed service is unhealthy."""

    var _value: Int

    comptime STATUS_NON_2XX = UnhealthyReason(0)
    """A status outside 2xx (and outside 3xx)."""
    comptime REDIRECT = UnhealthyReason(1)
    """A 3xx: a redirect, not followed."""
    comptime UNREACHABLE = UnhealthyReason(2)
    """An active instance's URL did not answer."""
    comptime URL_INVALID = UnhealthyReason(3)
    """The URL cannot be made for an instance: `{port}` with no port number after its `@`, or a URL `HealthUrl` refuses."""

    def token(self) -> String:
        """The reason as a stable token."""
        if self._value == 0:
            return "status_non_2xx"
        if self._value == 1:
            return "redirect"
        if self._value == 2:
            return "unreachable"
        return "url_invalid"

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        if self._value == 0:
            writer.write("StatusNon2xx")
        elif self._value == 1:
            writer.write("Redirect")
        elif self._value == 2:
            writer.write("Unreachable")
        else:
            writer.write("UrlInvalid")


struct HealthView(Copyable, Equatable, Movable, Writable):
    """What the round says of the health URL."""

    comptime HEALTHY: Int = 0
    """Every active instance answered 2xx."""
    comptime UNHEALTHY: Int = 1
    """An instance did not; the reason of the first, in run order."""
    comptime NOT_PROBED: Int = 2
    """No `[health]` section, or the service is neither live nor unmonitored."""
    var kind: Int
    """Which view this is."""
    var reason: UnhealthyReason
    """Why, of `UNHEALTHY`."""

    def __init__(out self, kind: Int, reason: UnhealthyReason):
        self.kind = kind
        self.reason = reason

    @staticmethod
    def healthy() -> Self:
        """Every active instance answered 2xx."""
        return Self(Self.HEALTHY, UnhealthyReason.STATUS_NON_2XX)

    @staticmethod
    def unhealthy(reason: UnhealthyReason) -> Self:
        """An instance did not answer well, for `reason`."""
        return Self(Self.UNHEALTHY, reason)

    @staticmethod
    def not_probed() -> Self:
        """Nothing was probed."""
        return Self(Self.NOT_PROBED, UnhealthyReason.STATUS_NON_2XX)

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.UNHEALTHY:
            return self.reason == other.reason
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        if self.kind == Self.HEALTHY:
            writer.write("Healthy")
        elif self.kind == Self.UNHEALTHY:
            writer.write("Unhealthy { reason: ", self.reason, " }")
        else:
            writer.write("NotProbed")


struct RunUnitRestarts(Copyable, Equatable, Movable, Writable):
    """The restarts of one run unit, as the service manager counted them."""

    var unit: String
    """The unit, as `[units] run` names it."""
    var restarts: UnitRestarts
    """Its restarts."""

    def __init__(out self, unit: String, restarts: UnitRestarts):
        self.unit = unit.copy()
        self.restarts = restarts.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.unit == other.unit and self.restarts == other.restarts

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        writer.write("RunUnitRestarts { unit: ", _quoted(self.unit), ", restarts: ", self.restarts, " }")


struct Observation(Copyable, Equatable, Movable, Writable):
    """One consistent snapshot of a service."""

    var service: String
    """The service."""
    var state: ServiceState
    """Its state."""
    var version: VersionView
    """What the round says of the running version."""
    var health: HealthView
    """What the round says of the health URL."""
    var recorded: Optional[String]
    """The version the step record names, as given."""
    var health_body: Optional[String]
    """The first bytes of the body of the health URL's answer that made the service unhealthy (a status that is not 2xx), as
    text: invalid UTF-8 replaced, every control character a space, white space trimmed at both ends, at most
    `MAX_HEALTH_BODY` bytes cut at a character's boundary. None when the health is not unhealthy by a status, or the body is
    empty."""
    var restarts: List[RunUnitRestarts]
    """The restarts of the run units the manager counts restarts of, in run order, from the round's last read of the unit set
    that succeeded; empty when no read did, the service has no run unit, or the manager keeps no counter."""

    def __init__(
        out self,
        service: String,
        state: ServiceState,
        version: VersionView,
        health: HealthView,
        recorded: Optional[String],
        health_body: Optional[String],
        restarts: List[RunUnitRestarts],
    ):
        self.service = service.copy()
        self.state = state.copy()
        self.version = version.copy()
        self.health = health.copy()
        self.recorded = recorded.copy()
        self.health_body = health_body.copy()
        self.restarts = restarts.copy()

    def reason_token(self) -> Optional[String]:
        """The one token that says why the service is not plainly live, healthy and confirmed, or none when it is. Not live:
        the state's token (`absent`, `stopped`, `transitioning`, `unobserved`, `unmonitored`), except that an unmonitored
        service whose health URL failed gives the health reason. Live: `version_mismatch`, then the health reason, then
        `version_unknown` or `version_unconfirmed`."""
        if self.state.kind != ServiceState.LIVE:
            if self.state.kind == ServiceState.UNMONITORED and self.health.kind == HealthView.UNHEALTHY:
                return Optional[String](self.health.reason.token())
            return Optional[String](self.state.token())
        if self.version.kind == VersionView.MISMATCH:
            return Optional[String]("version_mismatch")
        if self.health.kind == HealthView.UNHEALTHY:
            return Optional[String](self.health.reason.token())
        if self.version.kind == VersionView.UNKNOWN:
            return Optional[String]("version_unknown")
        if self.version.kind == VersionView.RECORDED and not self.version.confirmed:
            return Optional[String]("version_unconfirmed")
        return None

    def __eq__(self, other: Self) -> Bool:
        return (
            self.service == other.service
            and self.state == other.state
            and self.version == other.version
            and self.health == other.health
            and same_optional(self.recorded, other.recorded)
            and same_optional(self.health_body, other.health_body)
            and self.restarts == other.restarts
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        writer.write(
            "Observation { service: ", _quoted(self.service), ", state: ", self.state, ", version: ", self.version,
            ", health: ", self.health, ", recorded: ", debug_text(self.recorded), ", health_body: ",
            debug_text(self.health_body), ", restarts: [",
        )
        for i in range(len(self.restarts)):
            if i > 0:
                writer.write(", ")
            writer.write(self.restarts[i])
        writer.write("] }")


struct ObserveOptions(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What the observer is allowed to do."""

    var confirm_exe_hash: Bool
    """Confirm the recorded version by hashing the running executable."""

    def __init__(out self, confirm_exe_hash: Bool = True):
        self.confirm_exe_hash = confirm_exe_hash

    def __eq__(self, other: Self) -> Bool:
        return self.confirm_exe_hash == other.confirm_exe_hash

    def __ne__(self, other: Self) -> Bool:
        return self.confirm_exe_hash != other.confirm_exe_hash

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        writer.write("ObserveOptions { confirm_exe_hash: ", self.confirm_exe_hash, " }")
