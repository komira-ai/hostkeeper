# =============================================================================
# group_converge.mojo -- the reads of a package's convergence and release that name a host group or none.
# =============================================================================
#
# The port of the methods of `Coordinator` in crates/hostkeeper-coordinator/src/group_converge.rs that answer a call: `release_verified_in`,
# `convergence_in` and `write_record_in` (with `release_verified` and `convergence_verified` of service_ci.rs, which are the
# call of a coordinator that names no group). The scope of a call (`scope_of`), the read over the groups (`read_groups`) and the
# fold of several convergences (`aggregate`) are the fleet's (core_read.mojo, group_converge.mojo of the fleet package).
#
# A call that names a group reads that group, which must list the package (`not_in_host_group`, which an unknown group is too);
# one that names none reads every group that lists it and has a desired version of it, or, for a coordinator that holds no host
# group, the service the rollout file defines. The release is the package's, not the group's, so a group only has to list it.
#
# Not here: `group_statuses` and the status it feeds (the operator's views, H11).
#
# Differences from the Rust: the methods are free functions over the `Coordinator`; their refusals are `ConvergenceError` and
# `ReleaseError` values, and a call reads the definition of a package in a group through the fleet's `Seams`.
# =============================================================================

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.releases import Release
from hostkeeper_coordinator_store.write_record import WriteRecord

from hostkeeper_coordinator_fleet.converge_types import Convergence
from hostkeeper_coordinator_fleet.core_read import convergence_of_def, read_groups, scope_of
from hostkeeper_coordinator_fleet.group_converge import Scope, Unreached
from hostkeeper_coordinator_fleet.seams import Seams

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.service_groups import group_record


struct ConvergenceError(Copyable, Equatable, Movable, Writable):
    """Why the convergence was not read."""

    comptime UNKNOWN_SERVICE = 0
    """The coordinator manages no such service."""
    comptime NOT_IN_HOST_GROUP = 1
    """The host group named is not held or does not list the service."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.UNKNOWN_SERVICE:
            writer.write("no such service")
        else:
            writer.write("the service is not in the host group")


struct ReleaseError(Copyable, Equatable, Movable, Writable):
    """Why a release was not read."""

    comptime UNKNOWN_SERVICE = 0
    """The coordinator manages no such service."""
    comptime UNKNOWN = 1
    """The version was never set with targets, or its release was dropped at the cap."""
    comptime NOT_IN_HOST_GROUP = 2
    """The host group named is not held or does not list the service."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.UNKNOWN_SERVICE:
            writer.write("unknown_service")
        elif self.kind == Self.UNKNOWN:
            writer.write("unknown")
        else:
            writer.write("not_in_host_group")


def release_verified[B: Backend](c: Coordinator[B], service: String, version: String) raises ReleaseError -> Release:
    """The release `version` of `service` was set with. Raises `UNKNOWN_SERVICE` for a service the rollout file does not define,
    `UNKNOWN` when the version was never set with targets or its release was dropped at the cap."""
    if not c.core.services.get(service):
        raise ReleaseError(ReleaseError.UNKNOWN_SERVICE)
    var found = c.core.desired.release(service, version)
    if not found:
        raise ReleaseError(ReleaseError.UNKNOWN)
    return found.take()


def release_verified_in[
    B: Backend
](c: Coordinator[B], host_group: String, service: String, version: String) raises ReleaseError -> Release:
    """The release `version` of `service` as a call that names the group `host_group` (empty: none) reads it: the release is
    the package's, not the group's, so the group only has to list the package."""
    var scope: Scope
    try:
        scope = scope_of(c.core, host_group, service)
    except why:
        if why == Unreached.NOT_IN_HOST_GROUP:
            raise ReleaseError(ReleaseError.NOT_IN_HOST_GROUP)
        raise ReleaseError(ReleaseError.UNKNOWN_SERVICE)
    if scope.kind == Scope.SERVICE:
        return release_verified(c, service, version)
    var found = c.core.desired.release(service, version)
    if not found:
        raise ReleaseError(ReleaseError.UNKNOWN)
    return found.take()


def convergence_in[
    B: Backend, S: Seams
](c: Coordinator[B], mut seams: S, host_group: String, service: String) raises ConvergenceError -> Convergence:
    """Where the hosts of `service` stand, as a call that names the group `host_group` (empty: none) reads it, once the caller is
    checked. Raises `UNKNOWN_SERVICE` and `NOT_IN_HOST_GROUP`."""
    var scope: Scope
    try:
        scope = scope_of(c.core, host_group, service)
    except why:
        if why == Unreached.NOT_IN_HOST_GROUP:
            raise ConvergenceError(ConvergenceError.NOT_IN_HOST_GROUP)
        raise ConvergenceError(ConvergenceError.UNKNOWN_SERVICE)
    if scope.kind == Scope.SERVICE:
        var def_ = c.core.services.get(service)
        if not def_:
            raise ConvergenceError(ConvergenceError.UNKNOWN_SERVICE)
        return convergence_of_def(c.core, seams, def_.take())
    return read_groups(c.core, seams, service, scope, Optional[String]()).convergence.copy()


def convergence_verified[
    B: Backend, S: Seams
](c: Coordinator[B], mut seams: S, service: String) raises ConvergenceError -> Convergence:
    """Where the hosts of `service` stand, as `Releases.Converge` answers once the CI token is checked: with host groups, over
    every group that lists the service and has a desired version of it."""
    return convergence_in(c, seams, String(), service)


def write_record_in[B: Backend](c: Coordinator[B], host_group: String, service: String) -> Optional[WriteRecord]:
    """How the writes of `service` are recorded, as the call that names the group `host_group` (empty: none) shows them: the
    group's, or, with none named, the only group's that has a desired version of the package; none when several have."""
    try:
        var scope = scope_of(c.core, host_group, service)
        if scope.kind == Scope.ONE:
            return group_record(c, GroupName(_checked=scope.group), service)
        if scope.kind == Scope.ALL:
            var records = List[WriteRecord]()
            var groups = c.core.desired.held_copy().host_groups.groups.copy()
            for i in range(len(groups)):
                var one = group_record(c, GroupName(_checked=groups.key_at(i)), service)
                if one:
                    records.append(one.take())
            if len(records) == 1:
                return Optional[WriteRecord](records[0].copy())
            return Optional[WriteRecord]()
    except _:
        pass
    return c.core.desired.write_record(service)
