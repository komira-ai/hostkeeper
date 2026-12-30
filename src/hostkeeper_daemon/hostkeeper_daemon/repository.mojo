# =============================================================================
# repository.mojo -- the repository installer in the daemon: the one method table of an order whose entry is a repository entry.
# =============================================================================
#
# The port of the `Repository` struct and its methods of crates/hostkeeper-daemon/src/repository.rs (packages-repositories.md
# section 4): an order whose entry is a repository entry (`apt`) is staged, activated, rolled back, removed and observed by the
# repository installer over its backend, with the daemon's ports. An order whose entry is a `macos-pkg` entry goes through the
# same steps, each run by the `macos-pkg` installer instead (step H29); `native_of_entry` tells the two apart.
#
# | Where | What the daemon does for a repository version |
# |---|---|
# | the update's `prepare` (`stage`) | the order of the entry; the version staged into an empty staging directory by the installer's `stage`, the entry written beside it as `target.json`, sealed and published as any version is (`repository_stage`) |
# | an `install` of an installed package (`adoptable`, `adopt_installed`) | the package the host already has, which hostkeeper did not install, is staged as a version of the service, held and recorded, and `current` names it (`repository_adopt`) |
# | the switch before `cutover` (`activate`) | the installer's `activate` of the version, then `current` switched to it (`repository_switch`) |
# | the switch before `rollback` (`back`) | the installer's `activate` of the previous version from its sealed directory, no fetch, then `current` switched back; for a first install, the `run` units stopped and the package removed, then `current` |
# | the uninstall's step 5 (`remove`) | the installer's `remove`, within the `remove_secs` of the version `current` names |
# | each heartbeat (`drift`) | the installed version against the recorded one: drift, reported as `ServiceBeat.drift` |
#
# A step's `Failure` keeps its outcome, class and reason. Before the runner it is the order's verdict (`finished`); in the switch
# it is the step's exit (`exit_of`). The callers apply `repository_verdict.finished` or `repository_verdict.switch_error` where
# the Rust `map_err` stands: no method here maps a `Failure` into a `Reply` or a `SwitchError` but the ones that are the Rust's own.
#
# Deviations from the Rust:
#   * Mojo cannot spread one struct over files, so the bodies are the free functions of `repository_stage`, `repository_switch`
#     and `repository_adopt` over `RepositoryParts` (the fields), and every method here forwards to the one of its name.
#   * `Repository` holds `parts` (a value of handles) where the Rust is `Clone` over `Arc`s; a copy shares what the parts share.
#   * Rust's `Result<T, E>` is `raises E -> T`; `stage_with`'s `fetch_failed` closure is a `FetchFailed`, `adopt`'s `accept`
#     closure an `Accept`.
#   * `BackTo` (the Rust `Option<(&Version, &Path, &Target)>` of `back`) is defined in `repository_switch` and re-exported.
#   * `placer()` and `records()` are the Rust `pub(crate)` ones; `unpend` forwards to `PlacedRecords.unpend`.
# =============================================================================

from hostkeeper_config.names import ServiceName, Version
from hostkeeper_install.repository import Drift
from hostkeeper_install.repository_backend import Backend
from hostkeeper_install.repository_outcome import Failure
from hostkeeper_install.repository_record import RecordError
from hostkeeper_placed.placer import Placer
from hostkeeper_proto.release import Target
from hostkeeper_steps.artifact import Staged
from hostkeeper_steps.order import UpdateOrder
from hostkeeper_steps.switch import SwitchError

from hostkeeper_daemon.own_package_rules import Accept
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.repository_adopt import (
    Adoption,
    adopt as adopt_fn,
    adopt_installed as adopt_installed_fn,
    adoptable as adoptable_fn,
)
from hostkeeper_daemon.repository_parts import RepositoryParts
from hostkeeper_daemon.repository_records import PlacedRecords, placer_of, records_of
from hostkeeper_daemon.repository_stage import (
    stage as stage_fn,
    stage_failed as stage_failed_fn,
    stage_with as stage_with_fn,
)
from hostkeeper_daemon.repository_switch import (
    BackTo,
    activate as activate_fn,
    activate_installed as activate_installed_fn,
    activate_version as activate_version_fn,
    back as back_fn,
    drift as drift_fn,
    remove as remove_fn,
    take_repaired as take_repaired_fn,
)
from hostkeeper_daemon.repository_verdict import FetchFailed, Native


struct Repository[P: DaemonPorts](Copyable, Movable):
    """The repository installer with the daemon's ports, for every service."""

    var parts: RepositoryParts[Self.P]
    """The launcher, the ports, the package store, the clock, the roots, the filesystem, the units, the counters and the log."""

    def __init__(out self, var parts: RepositoryParts[Self.P]):
        self.parts = parts^

    def placer(self) -> Placer[Self.P.Files, Self.P.Units]:
        """The placer of the host's roots, filesystem and units."""
        return placer_of(self.parts)

    def records(self) -> PlacedRecords[Self.P.Files, Self.P.Units]:
        """The `installed` entries of `placed.json` as the repository installer reads them."""
        return records_of(self.parts)

    # --- the order's checks (stage, adopt)

    def stage(
        self, native: Native, service: ServiceName, version: Version, entry: Target
    ) raises Reply -> Staged:
        """The sealed version directory of `entry` for `service` at `version`, staged by its native installer `native` when it
        is not on the host. The error is the order's reply; a refusal of the package store (the fetch of a `.pkg`) is refused
        with its token."""
        return stage_fn(self.parts, native, service, version, entry)

    def stage_with[
        F: FetchFailed
    ](
        self, native: Native, service: ServiceName, version: Version, entry: Target, fetch_failed: F
    ) raises Reply -> Staged:
        """`stage`, with `fetch_failed` the reply to a refusal of the package store (a force keeps its class)."""
        return stage_with_fn(self.parts, native, service, version, entry, fetch_failed)

    def adoptable(
        self, backend: Backend, service: ServiceName, version: Version, entry: Target, target: Staged
    ) raises Reply -> Optional[Adoption]:
        """The package of `entry`, when the host's package manager shows it installed whole, staged as the version of
        `service` it is; `None` for a first install, for a package `placed.json` records from a repository, and for an order
        whose own checks fail."""
        return adoptable_fn(self.parts, backend, service, version, entry, target)

    def adopt_installed(self, native: Native, service: ServiceName, adoption: Adoption) raises Reply:
        """The adoption of `adoption`: its package held and recorded as installed by the installer for `service`, then
        `current` made to name its version."""
        adopt_installed_fn(self.parts, native, service, adoption)

    def stage_failed(self, service: ServiceName, failure: Failure) -> Reply:
        """The verdict of a stage of `service` that ended with `failure`, said in the log with its detail."""
        return stage_failed_fn(self.parts, service, failure)

    # --- the switch

    def activate(self, order: UpdateOrder, entry: Target) raises SwitchError:
        """The switch before `cutover` of `order`, whose version directory holds `entry`."""
        activate_fn(self.parts, order, entry)

    def activate_version(
        self, service: ServiceName, version: Version, dir: String, entry: Target
    ) raises SwitchError:
        """The installer's `activate` of the version `dir` holds for `entry`, then `current` switched to `version`."""
        activate_version_fn(self.parts, service, version, dir, entry)

    def activate_installed(
        self, service: ServiceName, version: Version, dir: String, entry: Target
    ) raises Failure:
        """`activate_version` with the installer's failure as it is."""
        activate_installed_fn(self.parts, service, version, dir, entry)

    def back(self, order: UpdateOrder, entry: Target, previous: Optional[BackTo]) raises SwitchError:
        """The switch before `rollback` of `order`: the previous version activated again, or for a first install the `run`
        units stopped and the package removed."""
        back_fn(self.parts, order, entry, previous)

    def remove(self, service: ServiceName, entry: Target) raises Failure:
        """The installer's `remove` of `service`, installed from `entry`, within its `remove_secs`."""
        remove_fn(self.parts, service, entry)

    def drift(self, service: ServiceName, entry: Target) raises Failure -> Optional[Drift]:
        """The drift of `service`, whose `current` version holds `entry`, at this heartbeat."""
        return drift_fn(self.parts, service, entry)

    def take_repaired(self, service: ServiceName) -> Optional[Drift]:
        """The drift the last `activate` of `service` repaired, taken."""
        return take_repaired_fn(self.parts, service)

    # --- the adoption of an installed package (the daemon's own)

    def adopt[
        A: Accept
    ](
        self, backend: Backend, service: ServiceName, package: String, accept: A
    ) raises Failure -> Optional[String]:
        """The adoption of a package the host's setup installed with no record: held, then recorded as installed by `backend`
        for `service` from no repository, when it is installed whole and `accept` takes its version."""
        return adopt_fn(self.parts, backend, service, package, accept)

    def unpend(self, service: ServiceName) raises RecordError -> Bool:
        """The record of `service` written whole again when an `activate` left it `pending`; `False` when there was none."""
        return records_of(self.parts).unpend(service)
