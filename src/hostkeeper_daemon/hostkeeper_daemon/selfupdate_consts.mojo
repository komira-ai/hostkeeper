# =============================================================================
# selfupdate_consts.mojo -- the constants and pure rules of the daemon's own
# update that the rest of the daemon needs below `ctx`.
# =============================================================================
#
# The port of the constants and the pure functions of
# crates/hostkeeper-daemon/src/selfupdate.rs (lines 125-241): where the release
# binary lies in a staged version, the reasons and the alert of the update,
# `LEGACY_FLOOR`, `judge`, `release_binary`, `builtin_steps`, `binary_dir`,
# `runner_for` and `fallback_verdict`. A leaf over `order_types`: `ctx`, `place`,
# `verbs_update`, `boot` and `selfupdate` import it, and it imports none of them
# (`Restart` is `restart`; the steps of the update are `selfupdate`).
#
# Deviations from the Rust:
#   * `LEGACY_FLOOR` is the function `legacy_floor()` (Mojo has no `const`
#     struct value of another package).
#   * `Judgement` is a struct with a `kind` and comptime constants; it prints
#     Rust's `Debug` text (`Accepted`, `Unsupported`).
#   * `release_binary` takes the `Target` of the order's entry
#     (`hostkeeper_proto.release.Target`), whose `installer` is the token text.
#   * `runner_for` takes the runner by value and returns it.
# =============================================================================

from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_config.names import ServiceName
from hostkeeper_hook import Class, Phase, Verdict
from hostkeeper_proto.release import Target
from hostkeeper_release.installer import Installer
from hostkeeper_steps._sys import join
from hostkeeper_steps.clock import StepClock
from hostkeeper_steps.launcher import StepLauncher
from hostkeeper_steps.reader import oldest_reader
from hostkeeper_steps.runner import StepRunner
from hostkeeper_steps.switch import BuiltinPort, SwitchPort

from hostkeeper_daemon.order_types import SELF_SERVICE

comptime APT_RELEASE_BINARY = "tree/usr/bin/hostkeeper"
"""The hostkeeper binary in a version of the service `hostkeeper` staged from its `.deb` (`apt`): the package's `/usr/bin/hostkeeper`
in the version's tree (docs/design/packages-native.md, section 10.4, step 1)."""
comptime PKG_RELEASE_BINARY = "tree/usr/local/bin/hostkeeper"
"""The hostkeeper binary in a version of the service `hostkeeper` staged from its `.pkg` (`macos-pkg`): the package's
`/usr/local/bin/hostkeeper` in the version's tree."""
comptime BINARY_DIR = "bin"
"""The binary directory's name in the state directory of the service `hostkeeper`."""
comptime REASON_AWAITING_RESTART = "awaiting_restart"
"""The reason of the `Deferred` of an update whose new binary has not run yet."""
comptime REASON_PROTOCOL_UNSUPPORTED = "protocol_unsupported"
"""The reason of the `Failed` of a release this daemon cannot fall back to, or that could not read this daemon's files: one older
than the oldest reader."""
comptime REASON_SELF_BINARY_MISSING = "self_binary_missing"
"""The reason of the `Failed` of a release that has no hostkeeper binary to stage."""
comptime ALERT_SELF_UPDATE = "self_update_unsettled"
"""The alert of an update that waits for the restart and could not be settled at start, or of a deferral a confirmed self-update
could not clear."""


def legacy_floor() -> HostkeeperVersion:
    """The floor every release of hostkeeper before stage 2 of docs/design/two-programs.md declares (`min_hostkeeper` of its package),
    0.1.53: a release whose floor is above it runs built-in steps (`builtin_steps`); one whose floor is this or lower runs its hook's
    command."""
    return HostkeeperVersion(0, 1, 53)


@fieldwise_init
struct Judgement(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """How step 7 judges a release of hostkeeper (`judge`)."""

    var kind: Int
    """Which: `ACCEPTED` or `UNSUPPORTED`."""

    comptime ACCEPTED = Judgement(0)
    """It goes on to its steps."""
    comptime UNSUPPORTED = Judgement(1)
    """It is `Failed` before the commit, of class release (`REASON_PROTOCOL_UNSUPPORTED`)."""

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: `Accepted` or `Unsupported`."""
        if self.kind == 0:
            writer.write("Accepted")
        else:
            writer.write("Unsupported")


def judge(running: HostkeeperVersion, version: String) -> Judgement:
    """How a daemon of version `running` judges the release `version` of hostkeeper (step 7 of the module): the version that runs is
    `ACCEPTED` with no check; a release older than the oldest reader, or whose version is not `major.minor.patch`, is `UNSUPPORTED`
    (the backward rule, since it could not read this daemon's files), and any other is `ACCEPTED`. The forward rule, a floor above
    `running`, is the manifest loader's, before this."""
    try:
        var target = HostkeeperVersion.parse(version)
        if target == running or target >= oldest_reader():
            return Judgement.ACCEPTED
    except:
        pass
    return Judgement.UNSUPPORTED


def release_binary(staged: Target) -> String:
    """The hostkeeper binary of a version of the service `hostkeeper` staged as `staged` (its entry), relative to the version's
    directory: `PKG_RELEASE_BINARY` for a `macos-pkg` version, and `APT_RELEASE_BINARY` for any other, which only `apt` stages."""
    try:
        if Installer.parse(staged.installer) == Installer.MACOS_PKG:
            return String(PKG_RELEASE_BINARY)
    except:
        pass
    return String(APT_RELEASE_BINARY)


def builtin_steps(service: ServiceName, floor: HostkeeperVersion) -> Bool:
    """Whether the update of `service` to a release whose floor is `floor` runs built-in steps: hostkeeper's own package whose floor
    is above `legacy_floor()`, whose hook's command no daemon runs (docs/design/two-programs.md, section 4.4)."""
    return service.as_str() == SELF_SERVICE and floor > legacy_floor()


def binary_dir(state_dir: String) -> String:
    """The binary directory of hostkeeper's own update under the state directory `state_dir`: `<state-dir>/hostkeeper/bin`, with
    `versions/<version>`, `current` and `previous`. Its parent is the state directory of the service `hostkeeper`, where the step
    record and the list of bad versions are."""
    return join(join(state_dir, SELF_SERVICE), BINARY_DIR)


def runner_for[
    L: StepLauncher, C: StepClock, S: SwitchPort, B: BuiltinPort
](var runner: StepRunner[L, C, S, B], service: ServiceName) -> StepRunner[L, C, S, B]:
    """The runner of `service` as the daemon makes it: for the service `hostkeeper`, the success of an update is held back for the new
    binary to record (`StepRunner.with_held_success`)."""
    if service.as_str() == SELF_SERVICE:
        return runner^.with_held_success()
    return runner^


def fallback_verdict() -> Verdict:
    """The verdict a version that fell back is answered with: `Failed` after the commit, of class release."""
    return Verdict.failed(Phase.AFTER_COMMIT, Class.RELEASE)
