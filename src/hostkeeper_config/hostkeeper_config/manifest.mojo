# =============================================================================
# manifest.mojo -- the manifest of an installed version and the rules a release
# shares with it.
# =============================================================================
#
# The port of crates/hostkeeper-config/src/manifest.rs (the version of
# hostkeeper is in hostkeeper_version.mojo): the service's lifecycle, its hook
# and bounds, its units and files, and the rules the release's own checks share
# with it.
#
#   * `Manifest`, `Hook`, `Timeouts` and `FileEntry` are the value; `Expected`
#     is the order it is read for.
#   * `ManifestRefusal` says why a version is refused, with its class (`Class`)
#     and its reason token.
#   * `check_health_url`, `is_boot_step`, `is_drain_step`, `is_resume_step` and
#     `refused_prefixes` are the rules of a health URL, of the names of a hook's
#     boot, drain and resume steps and of the paths a package may not place a
#     file at, which a release manifest is checked by as well.
#
# This module reads no file.
# =============================================================================

from toml import TomlValue

from hostkeeper_config._text import same_optional
from hostkeeper_config.debug_text import debug_str
from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_config.ip import IpAddr
from hostkeeper_config.names import ServiceName, UnitName, Version
from hostkeeper_config.platform import Platform
from hostkeeper_config.url import _Parts, _url_parts

comptime DRAIN_STEP = "drain"
"""The word of the contract's `drain` step."""
comptime RESUME_STEP = "resume"
"""The word of the contract's `resume` step."""
comptime MAX_BOOT_NAME: Int = 64
"""The most bytes of the name of the `boot`, `drain` or `resume` step."""


def refused_prefixes() -> List[String]:
    """The directories a placed file's path may not be, or lie below: hostkeeper's and the updater's own, the unit directory, the system's and the services' data."""
    var out = List[String]()
    out.append("/etc/hostkeeper")
    out.append("/etc/updater")
    out.append("/var/lib/hostkeeper")
    out.append("/var/lib/updater")
    out.append("/etc/systemd/system")
    out.append("/usr")
    out.append("/boot")
    out.append("/var/lib")
    return out^


def step_names() -> List[String]:
    """The words of the contract's own steps: the steps of an update, `uninstall`, and the `drain` and `resume` of a maintenance run. `boot` may name none of them."""
    var out = List[String]()
    out.append("prepare")
    out.append("cutover")
    out.append("verify")
    out.append("rollback")
    out.append("cleanup")
    out.append("uninstall")
    out.append(String(DRAIN_STEP))
    out.append(String(RESUME_STEP))
    return out^


@fieldwise_init
struct Expected(Copyable, Equatable, Movable):
    """The order a manifest is read for: the service and the version the daemon was told to install, and the platform of the host."""

    var name: ServiceName
    """The service."""
    var version: Version
    """The version."""
    var platform: Platform
    """The platform of the host."""

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.version == other.version and self.platform == other.platform

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Class(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The kind of a refusal, as a step record reports it: the package is bad (`RELEASE`), or the host cannot take it yet (`ENVIRONMENT`)."""

    var _value: Int

    comptime ENVIRONMENT = Class(0)
    """The host cannot take the package yet."""
    comptime RELEASE = Class(1)
    """The package is bad."""

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut writer: Some[Writer]):
        if self._value == 0:
            writer.write("Environment")
        else:
            writer.write("Release")


struct ManifestRefusal(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a manifest was refused. `class_` and `reason` say how a step record reports it; the text says what was wrong."""

    comptime UNREADABLE: Int = 0
    """The manifest cannot be read."""
    comptime INVALID: Int = 1
    """A key of the manifest is not what it must be."""
    comptime DAEMON_TOO_OLD: Int = 2
    """The package needs a newer daemon."""

    var kind: Int
    """Which refusal this is."""
    var why: String
    """For `UNREADABLE` and `INVALID`: what was wrong."""
    var key: String
    """For `INVALID`: the dotted key (`hook.timeout_secs.verify`)."""
    var needs: HostkeeperVersion
    """For `DAEMON_TOO_OLD`: the version the package needs."""
    var running: HostkeeperVersion
    """For `DAEMON_TOO_OLD`: the version of this daemon."""

    def __init__(
        out self,
        kind: Int,
        why: String,
        key: String,
        needs: HostkeeperVersion,
        running: HostkeeperVersion,
    ):
        self.kind = kind
        self.why = why.copy()
        self.key = key.copy()
        self.needs = needs
        self.running = running

    @staticmethod
    def unreadable(why: String) -> Self:
        """The refusal of a manifest that cannot be read, for `why`."""
        var zero = HostkeeperVersion(UInt64(0), UInt64(0), UInt64(0))
        return Self(Self.UNREADABLE, why, String(), zero, zero)

    @staticmethod
    def invalid(key: String, why: String) -> Self:
        """The refusal of the dotted `key`, for `why`."""
        var zero = HostkeeperVersion(UInt64(0), UInt64(0), UInt64(0))
        return Self(Self.INVALID, why, key, zero, zero)

    @staticmethod
    def daemon_too_old(needs: HostkeeperVersion, running: HostkeeperVersion) -> Self:
        """The refusal of a package that needs hostkeeper `needs` on a daemon that is `running`."""
        return Self(Self.DAEMON_TOO_OLD, String(), String(), needs, running)

    def class_(self) -> Class:
        """`Class.ENVIRONMENT` for `DAEMON_TOO_OLD`, `Class.RELEASE` for every other refusal."""
        if self.kind == Self.DAEMON_TOO_OLD:
            return Class.ENVIRONMENT
        return Class.RELEASE

    def reason(self) -> String:
        """The reason token: `daemon_too_old` for a daemon older than `min_hostkeeper`, the host's to fix, and `manifest_mismatch` for every refusal of the package itself."""
        if self.kind == Self.DAEMON_TOO_OLD:
            return String("daemon_too_old")
        return String("manifest_mismatch")

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.UNREADABLE:
            writer.write("the manifest cannot be read: ", self.why)
        elif self.kind == Self.INVALID:
            writer.write("the manifest's ", self.key, " ", self.why)
        else:
            writer.write("the package needs hostkeeper ", self.needs, "; this daemon is ", self.running)


@fieldwise_init
struct Timeouts(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """The bound of each step, in seconds; every number that is given is from 1."""

    var prepare: Optional[UInt64]
    """Nothing is `prepare = 0`, which the updater runs under its ceiling."""
    var cutover: UInt64
    """The bound of `cutover`."""
    var verify: UInt64
    """The bound of `verify`."""
    var rollback: UInt64
    """The bound of `rollback`."""
    var cleanup: UInt64
    """The bound of `cleanup`."""
    var uninstall: Optional[UInt64]
    """Nothing when the manifest has no `uninstall` step."""

    def __eq__(self, other: Self) -> Bool:
        return (
            same_optional(self.prepare, other.prepare)
            and self.cutover == other.cutover
            and self.verify == other.verify
            and self.rollback == other.rollback
            and self.cleanup == other.cleanup
            and same_optional(self.uninstall, other.uninstall)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Hook(Copyable, Equatable, Movable):
    """The `[hook]` table."""

    var command: List[String]
    """The program, relative to the version directory, and its leading arguments."""
    var boot: Optional[String]
    """The step run from `current` at daemon start, if any."""
    var drain: Optional[String]
    """The step a maintenance run takes the service out of service with, if any; named with `resume` or not at all."""
    var resume: Optional[String]
    """The step a maintenance run puts the service back with."""
    var verify_deadline_secs: UInt64
    """How long `verify` may take."""
    var promotion_ceiling_secs: Optional[UInt64]
    """Nothing means no ceiling."""
    var cleanup_retries: UInt32
    """How many times `cleanup` is tried again."""
    var timeout_secs: Timeouts
    """The bound of each step."""
    var rollback_defer: Optional[UInt64]
    """How long a `rollback` that defers is run again, as the hook declares it; nothing when it declares none."""

    def rollback_defer_secs(self) -> UInt64:
        """How long a `rollback` that defers is run again from its first deferral: what the hook declares, and the bound of one `rollback` when it declares none."""
        if self.rollback_defer:
            return self.rollback_defer.value()
        return self.timeout_secs.rollback

    def __eq__(self, other: Self) -> Bool:
        return (
            self.command == other.command
            and same_optional(self.boot, other.boot)
            and same_optional(self.drain, other.drain)
            and same_optional(self.resume, other.resume)
            and self.verify_deadline_secs == other.verify_deadline_secs
            and same_optional(self.promotion_ceiling_secs, other.promotion_ceiling_secs)
            and self.cleanup_retries == other.cleanup_retries
            and self.timeout_secs == other.timeout_secs
            and same_optional(self.rollback_defer, other.rollback_defer)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct FileEntry(Copyable, Equatable, Movable):
    """One `[[files]]` entry: `source` under `files/` of the version directory, placed at `path`."""

    var source: String
    """Where the file is under `files/`."""
    var path: String
    """Where it is placed."""

    def __eq__(self, other: Self) -> Bool:
        return self.source == other.source and self.path == other.path

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Manifest(Copyable, Movable):
    """A manifest that passed every load rule."""

    var name: ServiceName
    """The service."""
    var version: Version
    """The version."""
    var platform: Platform
    """The operating system and CPU family the package was built for."""
    var min_hostkeeper: HostkeeperVersion
    """The oldest daemon that may install it."""
    var hook: Hook
    """The `[hook]` table."""
    var unit_files: List[String]
    """The names of the files in `units/`, each the service's, sorted and without repeats."""
    var run: List[String]
    """`[units] run`: each a unit file or an instance of a template among them."""
    var health_url: Optional[String]
    """`[health] url`, if any."""
    var files: List[FileEntry]
    """The `[[files]]` entries."""
    var params: TomlValue
    """`[params]`: a table of scalars, no `updater.*` key."""


def is_boot_step(name: String) -> Bool:
    """Whether `name` may name a hook's additive boot step: 1 to `MAX_BOOT_NAME` bytes of `[a-z0-9_]`, and none of `step_names`."""
    var bytes = name.as_bytes()
    if len(bytes) < 1 or len(bytes) > MAX_BOOT_NAME:
        return False
    for i in range(len(bytes)):
        var byte = Int(bytes[i])
        if not ((byte >= 97 and byte <= 122) or (byte >= 48 and byte <= 57) or byte == 95):
            return False
    var steps = step_names()
    for i in range(len(steps)):
        if steps[i] == name:
            return False
    return True


def is_drain_step(name: String) -> Bool:
    """Whether `name` may name a hook's `drain` step: `DRAIN_STEP` itself, or any name `boot` may take."""
    return name == DRAIN_STEP or is_boot_step(name)


def is_resume_step(name: String) -> Bool:
    """Whether `name` may name a hook's `resume` step: `RESUME_STEP` itself, or any name `boot` may take."""
    return name == RESUME_STEP or is_boot_step(name)


def _is_loopback(host: String) -> Bool:
    """Whether `host` is a loopback literal: the address `127.0.0.1`, or `::1` in brackets in any spelling."""
    var v4 = IpAddr.parse_v4(host)
    if v4 and v4.value() == IpAddr.v4(UInt8(127), UInt8(0), UInt8(0), UInt8(1)):
        return True
    if host.startswith("[") and host.endswith("]"):
        var v6 = IpAddr.parse_v6(String(host[byte=1 : host.byte_length() - 1]))
        var segments = List[UInt16]()
        for _ in range(7):
            segments.append(UInt16(0))
        segments.append(UInt16(1))
        return Bool(v6) and v6.value() == IpAddr.v6(segments)
    return False


struct HealthUrlError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a health URL is refused."""

    comptime SYNTAX: Int = 0
    """It is not a URL of the grammar."""
    comptime NOT_LOOPBACK: Int = 1
    """Another scheme than `http`, or a host that is not a loopback literal."""
    comptime PORT_WITHOUT_INSTANCE: Int = 2
    """`{port}` in the port's place, and a run unit that is not an instance named by its port."""

    var kind: Int
    """Which refusal this is."""
    var reason: String
    """For `SYNTAX`: the reason, as a phrase after the URL."""
    var unit: String
    """For `PORT_WITHOUT_INSTANCE`: the first such unit."""

    def __init__(out self, kind: Int, reason: String, unit: String):
        self.kind = kind
        self.reason = reason.copy()
        self.unit = unit.copy()

    @staticmethod
    def syntax(reason: String) -> Self:
        """The refusal of a URL outside the grammar, for `reason`."""
        return Self(Self.SYNTAX, reason, String())

    @staticmethod
    def not_loopback() -> Self:
        """The refusal of a URL that is not `http://` to a loopback literal."""
        return Self(Self.NOT_LOOPBACK, String(), String())

    @staticmethod
    def port_without_instance(unit: String) -> Self:
        """The refusal of a `{port}` URL whose run unit `unit` has no port."""
        return Self(Self.PORT_WITHOUT_INSTANCE, String(), unit)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.SYNTAX:
            writer.write(self.reason)
        elif self.kind == Self.NOT_LOOPBACK:
            writer.write("is not an http:// URL to a loopback address (127.0.0.1 or [::1])")
        else:
            writer.write("has {port}, but the run unit ", debug_str(self.unit), " is not an instance with a port number")


def check_health_url(service: String, run: List[String], text: String) raises HealthUrlError:
    """The rule of a health URL, `[health] url` here and a release manifest's `health_url`: `http://` to a loopback literal. A `{port}` in the port's place needs every unit of `run` to be an instance whose name is its port; with no run unit there is nothing to probe, and the URL passes."""
    var parts: _Parts
    try:
        parts = _url_parts(text, True)
    except e:
        raise HealthUrlError.syntax(e.reason)
    if parts.scheme != "http" or not _is_loopback(parts.host):
        raise HealthUrlError.not_loopback()
    if parts.port and parts.port.value() == "{port}":
        for i in range(len(run)):
            var has_port = False
            try:
                has_port = Bool(UnitName.of(service, run[i], False).port())
            except:
                has_port = False
            if not has_port:
                raise HealthUrlError.port_without_instance(run[i])
