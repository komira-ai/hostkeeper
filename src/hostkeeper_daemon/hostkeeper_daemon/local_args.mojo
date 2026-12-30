# =============================================================================
# local_args.mojo -- the flags of the verbs root runs on the host itself, and of the maintenance hook.
# =============================================================================
#
# The port of `ActivateArgs`, `PinArgs`, `UnpinArgs`, `RenewArgs` and `LocalVerb` of crates/hostkeeper-daemon/src/local.rs
# (lines 72 to 170) and of `HookArgs` of maintenance_hook.rs (line 139). Each command has a flag table (the rows are the
# Rust fields in declaration order, so the help lists them in that order) and a function that reads the `Matches` of
# `read_flags` into its struct.
#
# Deviations from the Rust:
#   * The two value parsers of local.rs (`service_name`, `version`) are judged by `read_flags` (kinds `SERVICE` and `VERSION`
#     of `flag_table`); here they are applied once more to build the typed value, and a refusal is the same `UsageError`.
#   * `HookArgs.step` is text (`prepare`, `cutover` or `verify`), set by `cli_parse` from the line's one positional word:
#     `hook_args` leaves it empty. The hook that reads it is `maintenance_hook_host.hook_main`.
#   * The structs have explicit constructors, their fields in the order of the Rust structs.
# =============================================================================

from hostkeeper_config.names import ServiceName, Version

from hostkeeper_daemon.defaults import (
    DEFAULT_CONFIG,
    DEFAULT_FACTS_FILE,
    DEFAULT_LAUNCHD_UNLOAD_SECS,
    DEFAULT_PACKAGES_DIR,
    DEFAULT_STATE_DIR,
    MAX_PACKAGE_LOCK_WAIT_SECS,
    PKI_DIR,
)
from hostkeeper_daemon.flag_table import FlagSpec, Matches
from hostkeeper_daemon.platform import HostPlatform
from hostkeeper_daemon.prune import DEFAULT_KEEP_VERSIONS
from hostkeeper_daemon.settings import DEFAULT_PACKAGE_LOCK_WAIT_SECS, Settings
from hostkeeper_daemon.usage_error import UsageError


struct ActivateArgs(Copyable, Equatable, Movable):
    """The flags of `hostkeeper activate`."""

    var config: String
    """The daemon config, as the daemon is given it."""
    var state_dir: String
    """The daemon's `--state-dir`: the step records and the lock. The pins are beside it."""
    var packages_dir: String
    """The daemon's `--packages-dir`: the versions the host keeps."""
    var service: ServiceName
    """The service to switch."""
    var version: Version
    """The version to switch it to: one the host keeps whole."""
    var pin: Bool
    """Pin the service at the version first."""

    def __init__(
        out self,
        config: String,
        state_dir: String,
        packages_dir: String,
        var service: ServiceName,
        var version: Version,
        pin: Bool,
    ):
        self.config = config.copy()
        self.state_dir = state_dir.copy()
        self.packages_dir = packages_dir.copy()
        self.service = service^
        self.version = version^
        self.pin = pin

    def settings(self) -> Settings:
        """The daemon's settings these flags name; the daemon config is trusted when root owns it."""
        return Settings(
            self.config,
            self.state_dir,
            self.packages_dir,
            DEFAULT_FACTS_FILE,
            HostPlatform.host().run_dir,
            0,
            DEFAULT_PACKAGE_LOCK_WAIT_SECS,
            DEFAULT_KEEP_VERSIONS,
            DEFAULT_LAUNCHD_UNLOAD_SECS,
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.config == other.config
            and self.state_dir == other.state_dir
            and self.packages_dir == other.packages_dir
            and self.service == other.service
            and self.version == other.version
            and self.pin == other.pin
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct PinArgs(Copyable, Equatable, Movable):
    """The flags of `hostkeeper pin`."""

    var state_dir: String
    """The daemon's `--state-dir`. The pins are beside it."""
    var packages_dir: String
    """The daemon's `--packages-dir`: the versions the host keeps."""
    var service: ServiceName
    """The service to pin."""
    var version: Version
    """The version to pin it at: one the host keeps whole."""

    def __init__(out self, state_dir: String, packages_dir: String, var service: ServiceName, var version: Version):
        self.state_dir = state_dir.copy()
        self.packages_dir = packages_dir.copy()
        self.service = service^
        self.version = version^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.state_dir == other.state_dir
            and self.packages_dir == other.packages_dir
            and self.service == other.service
            and self.version == other.version
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct UnpinArgs(Copyable, Equatable, Movable):
    """The flags of `hostkeeper unpin`."""

    var state_dir: String
    """The daemon's `--state-dir`. The pins are beside it."""
    var service: ServiceName
    """The service to unpin."""

    def __init__(out self, state_dir: String, var service: ServiceName):
        self.state_dir = state_dir.copy()
        self.service = service^

    def __eq__(self, other: Self) -> Bool:
        return self.state_dir == other.state_dir and self.service == other.service

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct RenewArgs(Copyable, Equatable, Movable):
    """The flags of `hostkeeper renew`."""

    var pki_dir: String
    """The daemon's pki directory: the host's key and certificate generations."""

    def __init__(out self, pki_dir: String):
        self.pki_dir = pki_dir.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.pki_dir == other.pki_dir

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct HookArgs(Copyable, Equatable, Movable):
    """The arguments of `hostkeeper maintenance-hook`; `step` is mapped to a `HookStep` by `maintenance_hook_host`."""

    var step: String
    """The step to run: `prepare`, `cutover` or `verify`."""
    var params: String
    """The file of the run's parameters, `-` for standard input."""
    var package_lock_wait_secs: UInt64
    """The seconds a package manager's program waits at most for the package manager's lock, 1 to 3600."""

    def __init__(out self, step: String, params: String, package_lock_wait_secs: UInt64):
        self.step = step.copy()
        self.params = params.copy()
        self.package_lock_wait_secs = package_lock_wait_secs

    def __eq__(self, other: Self) -> Bool:
        return (
            self.step == other.step
            and self.params == other.params
            and self.package_lock_wait_secs == other.package_lock_wait_secs
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct LocalVerb(Copyable, Equatable, Movable):
    """The verbs root runs on the host itself: `activate`, `pin`, `unpin` and `renew`."""

    comptime ACTIVATE: Int = 0
    """`hostkeeper activate`."""
    comptime PIN: Int = 1
    """`hostkeeper pin`."""
    comptime UNPIN: Int = 2
    """`hostkeeper unpin`."""
    comptime RENEW: Int = 3
    """`hostkeeper renew`."""

    var kind: Int
    """Which verb."""
    var activate: Optional[ActivateArgs]
    """The arguments of `ACTIVATE`."""
    var pin: Optional[PinArgs]
    """The arguments of `PIN`."""
    var unpin: Optional[UnpinArgs]
    """The arguments of `UNPIN`."""
    var renew: Optional[RenewArgs]
    """The arguments of `RENEW`."""

    def __init__(
        out self,
        kind: Int,
        var activate: Optional[ActivateArgs],
        var pin: Optional[PinArgs],
        var unpin: Optional[UnpinArgs],
        var renew: Optional[RenewArgs],
    ):
        self.kind = kind
        self.activate = activate^
        self.pin = pin^
        self.unpin = unpin^
        self.renew = renew^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.activate == other.activate
            and self.pin == other.pin
            and self.unpin == other.unpin
            and self.renew == other.renew
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def activate_table() -> List[FlagSpec]:
    """The flags of `hostkeeper activate`, in the order of the Rust fields."""
    var table = List[FlagSpec]()
    table.append(FlagSpec.path("--config", DEFAULT_CONFIG))
    table.append(FlagSpec.path("--state-dir", DEFAULT_STATE_DIR))
    table.append(FlagSpec.path("--packages-dir", DEFAULT_PACKAGES_DIR))
    table.append(FlagSpec.service("--service"))
    table.append(FlagSpec.version("--version"))
    table.append(FlagSpec.switch("--pin", List[String]()))
    return table^


def pin_table() -> List[FlagSpec]:
    """The flags of `hostkeeper pin`."""
    var table = List[FlagSpec]()
    table.append(FlagSpec.path("--state-dir", DEFAULT_STATE_DIR))
    table.append(FlagSpec.path("--packages-dir", DEFAULT_PACKAGES_DIR))
    table.append(FlagSpec.service("--service"))
    table.append(FlagSpec.version("--version"))
    return table^


def unpin_table() -> List[FlagSpec]:
    """The flags of `hostkeeper unpin`."""
    var table = List[FlagSpec]()
    table.append(FlagSpec.path("--state-dir", DEFAULT_STATE_DIR))
    table.append(FlagSpec.service("--service"))
    return table^


def renew_table() -> List[FlagSpec]:
    """The flag of `hostkeeper renew`."""
    var table = List[FlagSpec]()
    table.append(FlagSpec.path("--pki-dir", PKI_DIR))
    return table^


def hook_table() -> List[FlagSpec]:
    """The flags of `hostkeeper maintenance-hook` (its step is a positional word, `cli_parse` reads it)."""
    var table = List[FlagSpec]()
    table.append(FlagSpec.required_path("--params"))
    table.append(FlagSpec.bounded("--package-lock-wait-secs", 1, MAX_PACKAGE_LOCK_WAIT_SECS, DEFAULT_PACKAGE_LOCK_WAIT_SECS))
    return table^


def _service(matches: Matches, flag: String) raises UsageError -> ServiceName:
    """The service name `flag` was given: the value parser of local.rs `service_name`."""
    var text = matches.path(flag)
    try:
        return ServiceName.parse(text)
    except e:
        raise UsageError.invalid_value(flag + " <" + String("SERVICE") + ">", text, String(e))


def _version(matches: Matches, flag: String) raises UsageError -> Version:
    """The version `flag` was given: the value parser of local.rs `version`."""
    var text = matches.path(flag)
    try:
        return Version.parse(text)
    except e:
        raise UsageError.invalid_value(flag + " <" + String("VERSION") + ">", text, String(e))


def activate_args(matches: Matches) raises UsageError -> ActivateArgs:
    """The arguments of `activate` from the flags `read_flags` read."""
    return ActivateArgs(
        matches.path("--config"),
        matches.path("--state-dir"),
        matches.path("--packages-dir"),
        _service(matches, "--service"),
        _version(matches, "--version"),
        matches.given("--pin"),
    )


def pin_args(matches: Matches) raises UsageError -> PinArgs:
    """The arguments of `pin` from the flags `read_flags` read."""
    return PinArgs(
        matches.path("--state-dir"),
        matches.path("--packages-dir"),
        _service(matches, "--service"),
        _version(matches, "--version"),
    )


def unpin_args(matches: Matches) raises UsageError -> UnpinArgs:
    """The arguments of `unpin` from the flags `read_flags` read."""
    return UnpinArgs(matches.path("--state-dir"), _service(matches, "--service"))


def renew_args(matches: Matches) raises UsageError -> RenewArgs:
    """The arguments of `renew` from the flags `read_flags` read."""
    return RenewArgs(matches.path("--pki-dir"))


def hook_args(matches: Matches) raises UsageError -> HookArgs:
    """The arguments of `maintenance-hook` from the flags `read_flags` read; the step is empty, `cli_parse` sets it."""
    return HookArgs(String(), matches.path("--params"), matches.number("--package-lock-wait-secs"))
