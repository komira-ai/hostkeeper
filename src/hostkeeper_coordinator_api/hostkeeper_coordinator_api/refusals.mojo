# =============================================================================
# refusals.mojo -- the gRPC code and the token of every value of the refusal enums of the operator API and of the agent.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/grpc/refusal.rs (the 17 `refusal::<service>` matches, tabled in docs/gateway.md
# section 4) and of the agent's `CoordinatorRefusal` (crates/hostkeeper-proto/proto/hostkeeper/agent/v1/agent.proto). Each value of
# each enum answers the gRPC code its proto comment names and, as the whole message, its name less the enum's prefix in lower
# case: `HOSTS_REFUSAL_UNKNOWN_HOST` is NOT_FOUND `unknown_host`. A status carries no detail.
#
# A handler raises the NUMBER of its service's enum; `refusal_of(SVC_HOSTS, number)` is the answer. The numbers are those of
# `hostkeeper_proto`. `UNSPECIFIED` (0) is INTERNAL `unspecified`, and so is every number a table does not hold (ARCH decision 12): the
# Rust match is exhaustive and cannot meet one, so this is the one defined answer where Rust has none. `UNSPECIFIED` has no row of its
# own, it is that answer.
#
# Not here: `MdmRefusal` (the service is retired and has no mapping, as in the Rust).
# =============================================================================

from hostkeeper_proto.accounts import ApiTokensRefusal, UsersRefusal
from hostkeeper_proto.agent import CoordinatorRefusal
from hostkeeper_proto.console import ConsoleRefusal
from hostkeeper_proto.enrollment import EnrollmentRefusal
from hostkeeper_proto.hardware import HardwareRefusal
from hostkeeper_proto.hostgroups import HostGroupsRefusal
from hostkeeper_proto.layout import LayoutRefusal
from hostkeeper_proto.operator import AlertsRefusal, AuditRefusal, HostsRefusal, ReleasesRefusal, ServicesRefusal
from hostkeeper_proto.operator_maintenance import MaintenanceRefusal
from hostkeeper_proto.repositories import RepositoriesRefusal
from hostkeeper_proto.rollouts import RolloutsRefusal
from hostkeeper_proto.ssh import SshRefusal
from hostkeeper_proto.xcode import XcodeRefusal

from hostkeeper_coordinator_api.grpc_status import (
    GRPC_ABORTED,
    GRPC_ALREADY_EXISTS,
    GRPC_FAILED_PRECONDITION,
    GRPC_INTERNAL,
    GRPC_INVALID_ARGUMENT,
    GRPC_NOT_FOUND,
    GRPC_PERMISSION_DENIED,
    GRPC_RESOURCE_EXHAUSTED,
    GRPC_UNAUTHENTICATED,
    GRPC_UNAVAILABLE,
    GrpcStatus,
)
from hostkeeper_coordinator_api.refusal import Refusal

comptime SVC_HOSTS: Int = 0
"""The service constant of the refusals of hosts."""
comptime SVC_RELEASES: Int = 1
"""The service constant of the refusals of releases."""
comptime SVC_SERVICES: Int = 2
"""The service constant of the refusals of services."""
comptime SVC_ENROLLMENT: Int = 3
"""The service constant of the refusals of enrollment."""
comptime SVC_AUDIT: Int = 4
"""The service constant of the refusals of audit."""
comptime SVC_HARDWARE: Int = 5
"""The service constant of the refusals of hardware."""
comptime SVC_ROLLOUTS: Int = 6
"""The service constant of the refusals of rollouts."""
comptime SVC_REPOSITORIES: Int = 7
"""The service constant of the refusals of repositories."""
comptime SVC_HOST_GROUPS: Int = 8
"""The service constant of the refusals of host groups."""
comptime SVC_USERS: Int = 9
"""The service constant of the refusals of users."""
comptime SVC_API_TOKENS: Int = 10
"""The service constant of the refusals of api tokens."""
comptime SVC_SSH: Int = 11
"""The service constant of the refusals of ssh."""
comptime SVC_CONSOLE: Int = 12
"""The service constant of the refusals of console."""
comptime SVC_XCODE: Int = 13
"""The service constant of the refusals of xcode."""
comptime SVC_MAINTENANCE: Int = 14
"""The service constant of the refusals of maintenance."""
comptime SVC_ALERTS: Int = 15
"""The service constant of the refusals of alerts."""
comptime SVC_LAYOUT: Int = 16
"""The service constant of the refusals of layout."""
comptime SVC_AGENT: Int = 17
"""The service constant of the refusals of agent."""

def _hosts(number: Int) -> Refusal:
    """The refusal of `HostsRefusal` value `number`."""
    if number == HostsRefusal.HOSTS_REFUSAL_UNAUTHORIZED:
        return Refusal(GRPC_UNAUTHENTICATED, "unauthorized")
    if number == HostsRefusal.HOSTS_REFUSAL_FORBIDDEN:
        return Refusal(GRPC_PERMISSION_DENIED, "forbidden")
    if number == HostsRefusal.HOSTS_REFUSAL_INVALID_REQUEST:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_request")
    if number == HostsRefusal.HOSTS_REFUSAL_UNKNOWN_SERVICE:
        return Refusal(GRPC_NOT_FOUND, "unknown_service")
    if number == HostsRefusal.HOSTS_REFUSAL_UNKNOWN_HOST:
        return Refusal(GRPC_NOT_FOUND, "unknown_host")
    if number == HostsRefusal.HOSTS_REFUSAL_CAPACITY:
        return Refusal(GRPC_RESOURCE_EXHAUSTED, "capacity")
    if number == HostsRefusal.HOSTS_REFUSAL_STORE_FAILED:
        return Refusal(GRPC_INTERNAL, "store_failed")
    if number == HostsRefusal.HOSTS_REFUSAL_AUDIT_UNAVAILABLE:
        return Refusal(GRPC_UNAVAILABLE, "audit_unavailable")
    if number == HostsRefusal.HOSTS_REFUSAL_DAEMON_TOO_OLD:
        return Refusal(GRPC_FAILED_PRECONDITION, "daemon_too_old")
    if number == HostsRefusal.HOSTS_REFUSAL_NOTHING_TO_RETRY:
        return Refusal(GRPC_FAILED_PRECONDITION, "nothing_to_retry")
    return Refusal.unspecified()


def _releases(number: Int) -> Refusal:
    """The refusal of `ReleasesRefusal` value `number`."""
    if number == ReleasesRefusal.RELEASES_REFUSAL_UNAUTHORIZED:
        return Refusal(GRPC_UNAUTHENTICATED, "unauthorized")
    if number == ReleasesRefusal.RELEASES_REFUSAL_FORBIDDEN:
        return Refusal(GRPC_PERMISSION_DENIED, "forbidden")
    if number == ReleasesRefusal.RELEASES_REFUSAL_KEYS_UNAVAILABLE:
        return Refusal(GRPC_UNAVAILABLE, "keys_unavailable")
    if number == ReleasesRefusal.RELEASES_REFUSAL_INVALID_REQUEST:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_request")
    if number == ReleasesRefusal.RELEASES_REFUSAL_UNKNOWN_SERVICE:
        return Refusal(GRPC_NOT_FOUND, "unknown_service")
    if number == ReleasesRefusal.RELEASES_REFUSAL_GENERATION_CONFLICT:
        return Refusal(GRPC_ABORTED, "generation_conflict")
    if number == ReleasesRefusal.RELEASES_REFUSAL_HELD_BAD:
        return Refusal(GRPC_FAILED_PRECONDITION, "held_bad")
    if number == ReleasesRefusal.RELEASES_REFUSAL_BELOW_MIN_VERSION:
        return Refusal(GRPC_FAILED_PRECONDITION, "below_min_version")
    if number == ReleasesRefusal.RELEASES_REFUSAL_NOT_HALTED:
        return Refusal(GRPC_FAILED_PRECONDITION, "not_halted")
    if number == ReleasesRefusal.RELEASES_REFUSAL_NOT_MARKED_BAD:
        return Refusal(GRPC_FAILED_PRECONDITION, "not_marked_bad")
    if number == ReleasesRefusal.RELEASES_REFUSAL_STORE_FAILED:
        return Refusal(GRPC_INTERNAL, "store_failed")
    if number == ReleasesRefusal.RELEASES_REFUSAL_NO_DIGEST:
        return Refusal(GRPC_FAILED_PRECONDITION, "no_digest")
    if number == ReleasesRefusal.RELEASES_REFUSAL_SELF_SERVICE:
        return Refusal(GRPC_FAILED_PRECONDITION, "self_service")
    if number == ReleasesRefusal.RELEASES_REFUSAL_CONFIRM_MISMATCH:
        return Refusal(GRPC_INVALID_ARGUMENT, "confirm_mismatch")
    if number == ReleasesRefusal.RELEASES_REFUSAL_ALREADY_BAD:
        return Refusal(GRPC_FAILED_PRECONDITION, "already_bad")
    if number == ReleasesRefusal.RELEASES_REFUSAL_ALREADY_HALTED:
        return Refusal(GRPC_FAILED_PRECONDITION, "already_halted")
    if number == ReleasesRefusal.RELEASES_REFUSAL_UNKNOWN_TARGET:
        return Refusal(GRPC_INVALID_ARGUMENT, "unknown_target")
    if number == ReleasesRefusal.RELEASES_REFUSAL_AUDIT_UNAVAILABLE:
        return Refusal(GRPC_UNAVAILABLE, "audit_unavailable")
    if number == ReleasesRefusal.RELEASES_REFUSAL_NOT_IN_CHANNEL:
        return Refusal(GRPC_FAILED_PRECONDITION, "not_in_channel")
    if number == ReleasesRefusal.RELEASES_REFUSAL_CHANNEL_DIGEST_MISMATCH:
        return Refusal(GRPC_FAILED_PRECONDITION, "channel_digest_mismatch")
    if number == ReleasesRefusal.RELEASES_REFUSAL_INDEX_DIGEST_MISMATCH:
        return Refusal(GRPC_INVALID_ARGUMENT, "index_digest_mismatch")
    if number == ReleasesRefusal.RELEASES_REFUSAL_INDEX_INVALID:
        return Refusal(GRPC_INVALID_ARGUMENT, "index_invalid")
    if number == ReleasesRefusal.RELEASES_REFUSAL_INVALID_WAIT:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_wait")
    if number == ReleasesRefusal.RELEASES_REFUSAL_TOO_MANY_WAITS:
        return Refusal(GRPC_FAILED_PRECONDITION, "too_many_waits")
    if number == ReleasesRefusal.RELEASES_REFUSAL_TARGET_INVALID:
        return Refusal(GRPC_INVALID_ARGUMENT, "target_invalid")
    if number == ReleasesRefusal.RELEASES_REFUSAL_RELEASE_EXISTS:
        return Refusal(GRPC_FAILED_PRECONDITION, "release_exists")
    if number == ReleasesRefusal.RELEASES_REFUSAL_RELEASE_UNKNOWN:
        return Refusal(GRPC_NOT_FOUND, "release_unknown")
    if number == ReleasesRefusal.RELEASES_REFUSAL_REPOSITORY_UNKNOWN:
        return Refusal(GRPC_FAILED_PRECONDITION, "repository_unknown")
    if number == ReleasesRefusal.RELEASES_REFUSAL_NOT_IN_HOST_GROUP:
        return Refusal(GRPC_FAILED_PRECONDITION, "not_in_host_group")
    if number == ReleasesRefusal.RELEASES_REFUSAL_AMBIGUOUS_HOST_GROUP:
        return Refusal(GRPC_FAILED_PRECONDITION, "ambiguous_host_group")
    if number == ReleasesRefusal.RELEASES_REFUSAL_LIMITS_IN_HOST_GROUP:
        return Refusal(GRPC_INVALID_ARGUMENT, "limits_in_host_group")
    if number == ReleasesRefusal.RELEASES_REFUSAL_STATE_CHANGED:
        return Refusal(GRPC_ABORTED, "state_changed")
    return Refusal.unspecified()


def _services(number: Int) -> Refusal:
    """The refusal of `ServicesRefusal` value `number`."""
    if number == ServicesRefusal.SERVICES_REFUSAL_UNAUTHORIZED:
        return Refusal(GRPC_UNAUTHENTICATED, "unauthorized")
    if number == ServicesRefusal.SERVICES_REFUSAL_FORBIDDEN:
        return Refusal(GRPC_PERMISSION_DENIED, "forbidden")
    if number == ServicesRefusal.SERVICES_REFUSAL_INVALID_REQUEST:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_request")
    if number == ServicesRefusal.SERVICES_REFUSAL_UNKNOWN_SERVICE:
        return Refusal(GRPC_NOT_FOUND, "unknown_service")
    if number == ServicesRefusal.SERVICES_REFUSAL_UNKNOWN_HOST:
        return Refusal(GRPC_NOT_FOUND, "unknown_host")
    if number == ServicesRefusal.SERVICES_REFUSAL_NOT_ASSIGNED:
        return Refusal(GRPC_FAILED_PRECONDITION, "not_assigned")
    if number == ServicesRefusal.SERVICES_REFUSAL_NOT_HELD:
        return Refusal(GRPC_FAILED_PRECONDITION, "not_held")
    if number == ServicesRefusal.SERVICES_REFUSAL_STORE_FAILED:
        return Refusal(GRPC_INTERNAL, "store_failed")
    if number == ServicesRefusal.SERVICES_REFUSAL_UNKNOWN_ROLE:
        return Refusal(GRPC_NOT_FOUND, "unknown_role")
    if number == ServicesRefusal.SERVICES_REFUSAL_BELOW_MIN_VERSION:
        return Refusal(GRPC_FAILED_PRECONDITION, "below_min_version")
    if number == ServicesRefusal.SERVICES_REFUSAL_AUDIT_UNAVAILABLE:
        return Refusal(GRPC_UNAVAILABLE, "audit_unavailable")
    if number == ServicesRefusal.SERVICES_REFUSAL_PLACED_BY_HOST_GROUP:
        return Refusal(GRPC_FAILED_PRECONDITION, "placed_by_host_group")
    if number == ServicesRefusal.SERVICES_REFUSAL_UNKNOWN_HOST_GROUP:
        return Refusal(GRPC_NOT_FOUND, "unknown_host_group")
    if number == ServicesRefusal.SERVICES_REFUSAL_NOT_IN_HOST_GROUP:
        return Refusal(GRPC_FAILED_PRECONDITION, "not_in_host_group")
    if number == ServicesRefusal.SERVICES_REFUSAL_REPOSITORY_UNKNOWN:
        return Refusal(GRPC_NOT_FOUND, "repository_unknown")
    if number == ServicesRefusal.SERVICES_REFUSAL_IN_USE:
        return Refusal(GRPC_FAILED_PRECONDITION, "in_use")
    if number == ServicesRefusal.SERVICES_REFUSAL_PUBLISHER_UNKNOWN:
        return Refusal(GRPC_NOT_FOUND, "publisher_unknown")
    return Refusal.unspecified()


def _enrollment(number: Int) -> Refusal:
    """The refusal of `EnrollmentRefusal` value `number`."""
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_UNAUTHORIZED:
        return Refusal(GRPC_UNAUTHENTICATED, "unauthorized")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_FORBIDDEN:
        return Refusal(GRPC_PERMISSION_DENIED, "forbidden")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_UNKNOWN_REQUEST:
        return Refusal(GRPC_NOT_FOUND, "unknown_request")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_KEY_MISMATCH:
        return Refusal(GRPC_FAILED_PRECONDITION, "key_mismatch")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_HOST_ID_TAKEN:
        return Refusal(GRPC_ALREADY_EXISTS, "host_id_taken")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_PENDING_FULL:
        return Refusal(GRPC_RESOURCE_EXHAUSTED, "pending_full")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_DUPLICATE_CLAIM:
        return Refusal(GRPC_FAILED_PRECONDITION, "duplicate_claim")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_HOST_ID:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_host_id")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_ROLE:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_role")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_SERVICE:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_service")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_REQUEST:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_request")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_NOT_PENDING:
        return Refusal(GRPC_FAILED_PRECONDITION, "not_pending")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_DENIED:
        return Refusal(GRPC_FAILED_PRECONDITION, "denied")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_STORE_FAILED:
        return Refusal(GRPC_INTERNAL, "store_failed")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_RECORD_EXISTS:
        return Refusal(GRPC_ALREADY_EXISTS, "record_exists")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_RECORD_CONFLICT:
        return Refusal(GRPC_ALREADY_EXISTS, "record_conflict")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_NO_RECORD:
        return Refusal(GRPC_NOT_FOUND, "no_record")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_CAPACITY:
        return Refusal(GRPC_RESOURCE_EXHAUSTED, "capacity")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_AUDIT_UNAVAILABLE:
        return Refusal(GRPC_UNAVAILABLE, "audit_unavailable")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_RECORD_MISMATCH:
        return Refusal(GRPC_FAILED_PRECONDITION, "record_mismatch")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_RECORD_CONTESTED:
        return Refusal(GRPC_FAILED_PRECONDITION, "record_contested")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_WINDOW:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_window")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_RECORD_USED:
        return Refusal(GRPC_FAILED_PRECONDITION, "record_used")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_SERVICES_RETIRED:
        return Refusal(GRPC_INVALID_ARGUMENT, "services_retired")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_HOST_GROUP_DIFFERS:
        return Refusal(GRPC_FAILED_PRECONDITION, "host_group_differs")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_UNKNOWN_HOST_GROUP:
        return Refusal(GRPC_NOT_FOUND, "unknown_host_group")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_PLACEMENT_INVALID:
        return Refusal(GRPC_INVALID_ARGUMENT, "placement_invalid")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_UNKNOWN_RACK:
        return Refusal(GRPC_NOT_FOUND, "unknown_rack")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_PLACEMENT_OVERLAP:
        return Refusal(GRPC_FAILED_PRECONDITION, "placement_overlap")
    if number == EnrollmentRefusal.ENROLLMENT_REFUSAL_PLACEMENT_OUT_OF_RACK:
        return Refusal(GRPC_FAILED_PRECONDITION, "placement_out_of_rack")
    return Refusal.unspecified()


def _audit(number: Int) -> Refusal:
    """The refusal of `AuditRefusal` value `number`."""
    if number == AuditRefusal.AUDIT_REFUSAL_UNAUTHORIZED:
        return Refusal(GRPC_UNAUTHENTICATED, "unauthorized")
    if number == AuditRefusal.AUDIT_REFUSAL_FORBIDDEN:
        return Refusal(GRPC_PERMISSION_DENIED, "forbidden")
    if number == AuditRefusal.AUDIT_REFUSAL_INVALID_REQUEST:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_request")
    if number == AuditRefusal.AUDIT_REFUSAL_STORE_FAILED:
        return Refusal(GRPC_INTERNAL, "store_failed")
    return Refusal.unspecified()


def _hardware(number: Int) -> Refusal:
    """The refusal of `HardwareRefusal` value `number`."""
    if number == HardwareRefusal.HARDWARE_REFUSAL_UNAUTHORIZED:
        return Refusal(GRPC_UNAUTHENTICATED, "unauthorized")
    if number == HardwareRefusal.HARDWARE_REFUSAL_FORBIDDEN:
        return Refusal(GRPC_PERMISSION_DENIED, "forbidden")
    if number == HardwareRefusal.HARDWARE_REFUSAL_INVALID_REQUEST:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_request")
    if number == HardwareRefusal.HARDWARE_REFUSAL_STORE_FAILED:
        return Refusal(GRPC_INTERNAL, "store_failed")
    return Refusal.unspecified()


def _rollouts(number: Int) -> Refusal:
    """The refusal of `RolloutsRefusal` value `number`."""
    if number == RolloutsRefusal.ROLLOUTS_REFUSAL_UNAUTHORIZED:
        return Refusal(GRPC_UNAUTHENTICATED, "unauthorized")
    if number == RolloutsRefusal.ROLLOUTS_REFUSAL_FORBIDDEN:
        return Refusal(GRPC_PERMISSION_DENIED, "forbidden")
    if number == RolloutsRefusal.ROLLOUTS_REFUSAL_INVALID_REQUEST:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_request")
    if number == RolloutsRefusal.ROLLOUTS_REFUSAL_UNKNOWN_SERVICE:
        return Refusal(GRPC_NOT_FOUND, "unknown_service")
    if number == RolloutsRefusal.ROLLOUTS_REFUSAL_NO_DESIRED:
        return Refusal(GRPC_FAILED_PRECONDITION, "no_desired")
    if number == RolloutsRefusal.ROLLOUTS_REFUSAL_NOT_WAITING:
        return Refusal(GRPC_FAILED_PRECONDITION, "not_waiting")
    if number == RolloutsRefusal.ROLLOUTS_REFUSAL_ALREADY_PAUSED:
        return Refusal(GRPC_FAILED_PRECONDITION, "already_paused")
    if number == RolloutsRefusal.ROLLOUTS_REFUSAL_NOT_PAUSED:
        return Refusal(GRPC_FAILED_PRECONDITION, "not_paused")
    if number == RolloutsRefusal.ROLLOUTS_REFUSAL_STORE_FAILED:
        return Refusal(GRPC_INTERNAL, "store_failed")
    if number == RolloutsRefusal.ROLLOUTS_REFUSAL_AUDIT_UNAVAILABLE:
        return Refusal(GRPC_UNAVAILABLE, "audit_unavailable")
    if number == RolloutsRefusal.ROLLOUTS_REFUSAL_AMBIGUOUS_HOST_GROUP:
        return Refusal(GRPC_FAILED_PRECONDITION, "ambiguous_host_group")
    if number == RolloutsRefusal.ROLLOUTS_REFUSAL_NOT_IN_HOST_GROUP:
        return Refusal(GRPC_FAILED_PRECONDITION, "not_in_host_group")
    return Refusal.unspecified()


def _repositories(number: Int) -> Refusal:
    """The refusal of `RepositoriesRefusal` value `number`."""
    if number == RepositoriesRefusal.REPOSITORIES_REFUSAL_UNAUTHORIZED:
        return Refusal(GRPC_UNAUTHENTICATED, "unauthorized")
    if number == RepositoriesRefusal.REPOSITORIES_REFUSAL_FORBIDDEN:
        return Refusal(GRPC_PERMISSION_DENIED, "forbidden")
    if number == RepositoriesRefusal.REPOSITORIES_REFUSAL_INVALID_REQUEST:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_request")
    if number == RepositoriesRefusal.REPOSITORIES_REFUSAL_KEYRING_INVALID:
        return Refusal(GRPC_INVALID_ARGUMENT, "keyring_invalid")
    if number == RepositoriesRefusal.REPOSITORIES_REFUSAL_UNKNOWN_REPOSITORY:
        return Refusal(GRPC_NOT_FOUND, "unknown_repository")
    if number == RepositoriesRefusal.REPOSITORIES_REFUSAL_IN_USE:
        return Refusal(GRPC_FAILED_PRECONDITION, "in_use")
    if number == RepositoriesRefusal.REPOSITORIES_REFUSAL_CONFLICT:
        return Refusal(GRPC_FAILED_PRECONDITION, "conflict")
    if number == RepositoriesRefusal.REPOSITORIES_REFUSAL_CAPACITY:
        return Refusal(GRPC_RESOURCE_EXHAUSTED, "capacity")
    if number == RepositoriesRefusal.REPOSITORIES_REFUSAL_STORE_FAILED:
        return Refusal(GRPC_INTERNAL, "store_failed")
    if number == RepositoriesRefusal.REPOSITORIES_REFUSAL_AUDIT_UNAVAILABLE:
        return Refusal(GRPC_UNAVAILABLE, "audit_unavailable")
    if number == RepositoriesRefusal.REPOSITORIES_REFUSAL_CREDENTIAL_UNUSABLE:
        return Refusal(GRPC_FAILED_PRECONDITION, "credential_unusable")
    if number == RepositoriesRefusal.REPOSITORIES_REFUSAL_DISCOVERY_FAILED:
        return Refusal(GRPC_UNAVAILABLE, "discovery_failed")
    if number == RepositoriesRefusal.REPOSITORIES_REFUSAL_DESCRIPTOR_INVALID:
        return Refusal(GRPC_INVALID_ARGUMENT, "descriptor_invalid")
    if number == RepositoriesRefusal.REPOSITORIES_REFUSAL_DESCRIPTOR_CHANGED:
        return Refusal(GRPC_FAILED_PRECONDITION, "descriptor_changed")
    if number == RepositoriesRefusal.REPOSITORIES_REFUSAL_BUILTIN:
        return Refusal(GRPC_FAILED_PRECONDITION, "builtin")
    return Refusal.unspecified()


def _host_groups(number: Int) -> Refusal:
    """The refusal of `HostGroupsRefusal` value `number`."""
    if number == HostGroupsRefusal.HOST_GROUPS_REFUSAL_UNAUTHORIZED:
        return Refusal(GRPC_UNAUTHENTICATED, "unauthorized")
    if number == HostGroupsRefusal.HOST_GROUPS_REFUSAL_FORBIDDEN:
        return Refusal(GRPC_PERMISSION_DENIED, "forbidden")
    if number == HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_REQUEST:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_request")
    if number == HostGroupsRefusal.HOST_GROUPS_REFUSAL_STORE_FAILED:
        return Refusal(GRPC_INTERNAL, "store_failed")
    if number == HostGroupsRefusal.HOST_GROUPS_REFUSAL_AUDIT_UNAVAILABLE:
        return Refusal(GRPC_UNAVAILABLE, "audit_unavailable")
    if number == HostGroupsRefusal.HOST_GROUPS_REFUSAL_UNKNOWN_HOST_GROUP:
        return Refusal(GRPC_NOT_FOUND, "unknown_host_group")
    if number == HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_HOST_GROUP:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_host_group")
    if number == HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_PACKAGE:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_package")
    if number == HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_POLICY:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_policy")
    if number == HostGroupsRefusal.HOST_GROUPS_REFUSAL_HOSTKEEPER_NOT_LISTED:
        return Refusal(GRPC_FAILED_PRECONDITION, "hostkeeper_not_listed")
    if number == HostGroupsRefusal.HOST_GROUPS_REFUSAL_TOO_MANY_PACKAGES:
        return Refusal(GRPC_INVALID_ARGUMENT, "too_many_packages")
    if number == HostGroupsRefusal.HOST_GROUPS_REFUSAL_GENERATION_MISMATCH:
        return Refusal(GRPC_FAILED_PRECONDITION, "generation_mismatch")
    if number == HostGroupsRefusal.HOST_GROUPS_REFUSAL_NOT_EMPTY:
        return Refusal(GRPC_FAILED_PRECONDITION, "not_empty")
    if number == HostGroupsRefusal.HOST_GROUPS_REFUSAL_UNKNOWN_HOST:
        return Refusal(GRPC_NOT_FOUND, "unknown_host")
    if number == HostGroupsRefusal.HOST_GROUPS_REFUSAL_SAME_HOST_GROUP:
        return Refusal(GRPC_FAILED_PRECONDITION, "same_host_group")
    if number == HostGroupsRefusal.HOST_GROUPS_REFUSAL_RESERVED_HOST_GROUP:
        return Refusal(GRPC_FAILED_PRECONDITION, "reserved_host_group")
    if number == HostGroupsRefusal.HOST_GROUPS_REFUSAL_HOST_IN_MAINTENANCE:
        return Refusal(GRPC_FAILED_PRECONDITION, "host_in_maintenance")
    return Refusal.unspecified()


def _users(number: Int) -> Refusal:
    """The refusal of `UsersRefusal` value `number`."""
    if number == UsersRefusal.USERS_REFUSAL_UNAUTHORIZED:
        return Refusal(GRPC_UNAUTHENTICATED, "unauthorized")
    if number == UsersRefusal.USERS_REFUSAL_FORBIDDEN:
        return Refusal(GRPC_PERMISSION_DENIED, "forbidden")
    if number == UsersRefusal.USERS_REFUSAL_INVALID_REQUEST:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_request")
    if number == UsersRefusal.USERS_REFUSAL_NAME_TAKEN:
        return Refusal(GRPC_ALREADY_EXISTS, "name_taken")
    if number == UsersRefusal.USERS_REFUSAL_UNKNOWN_USER:
        return Refusal(GRPC_NOT_FOUND, "unknown_user")
    if number == UsersRefusal.USERS_REFUSAL_LAST_ENABLED:
        return Refusal(GRPC_FAILED_PRECONDITION, "last_enabled")
    if number == UsersRefusal.USERS_REFUSAL_OWN_PASSWORD:
        return Refusal(GRPC_FAILED_PRECONDITION, "own_password")
    if number == UsersRefusal.USERS_REFUSAL_STORE_FAILED:
        return Refusal(GRPC_INTERNAL, "store_failed")
    if number == UsersRefusal.USERS_REFUSAL_AUDIT_UNAVAILABLE:
        return Refusal(GRPC_UNAVAILABLE, "audit_unavailable")
    return Refusal.unspecified()


def _api_tokens(number: Int) -> Refusal:
    """The refusal of `ApiTokensRefusal` value `number`."""
    if number == ApiTokensRefusal.API_TOKENS_REFUSAL_UNAUTHORIZED:
        return Refusal(GRPC_UNAUTHENTICATED, "unauthorized")
    if number == ApiTokensRefusal.API_TOKENS_REFUSAL_FORBIDDEN:
        return Refusal(GRPC_PERMISSION_DENIED, "forbidden")
    if number == ApiTokensRefusal.API_TOKENS_REFUSAL_INVALID_REQUEST:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_request")
    if number == ApiTokensRefusal.API_TOKENS_REFUSAL_NAME_TAKEN:
        return Refusal(GRPC_ALREADY_EXISTS, "name_taken")
    if number == ApiTokensRefusal.API_TOKENS_REFUSAL_UNKNOWN_TOKEN:
        return Refusal(GRPC_NOT_FOUND, "unknown_token")
    if number == ApiTokensRefusal.API_TOKENS_REFUSAL_STORE_FAILED:
        return Refusal(GRPC_INTERNAL, "store_failed")
    if number == ApiTokensRefusal.API_TOKENS_REFUSAL_AUDIT_UNAVAILABLE:
        return Refusal(GRPC_UNAVAILABLE, "audit_unavailable")
    if number == ApiTokensRefusal.API_TOKENS_REFUSAL_UNKNOWN_OWNER:
        return Refusal(GRPC_FAILED_PRECONDITION, "unknown_owner")
    return Refusal.unspecified()


def _ssh(number: Int) -> Refusal:
    """The refusal of `SshRefusal` value `number`."""
    if number == SshRefusal.SSH_REFUSAL_UNAUTHORIZED:
        return Refusal(GRPC_UNAUTHENTICATED, "unauthorized")
    if number == SshRefusal.SSH_REFUSAL_FORBIDDEN:
        return Refusal(GRPC_PERMISSION_DENIED, "forbidden")
    if number == SshRefusal.SSH_REFUSAL_NOT_PERMITTED:
        return Refusal(GRPC_PERMISSION_DENIED, "not_permitted")
    if number == SshRefusal.SSH_REFUSAL_INVALID_REQUEST:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_request")
    if number == SshRefusal.SSH_REFUSAL_BAD_REASON:
        return Refusal(GRPC_INVALID_ARGUMENT, "bad_reason")
    if number == SshRefusal.SSH_REFUSAL_BAD_KEY:
        return Refusal(GRPC_INVALID_ARGUMENT, "bad_key")
    if number == SshRefusal.SSH_REFUSAL_UNKNOWN_HOST:
        return Refusal(GRPC_NOT_FOUND, "unknown_host")
    if number == SshRefusal.SSH_REFUSAL_NOT_CONFIGURED:
        return Refusal(GRPC_FAILED_PRECONDITION, "not_configured")
    if number == SshRefusal.SSH_REFUSAL_HOST_NOT_LIVE:
        return Refusal(GRPC_FAILED_PRECONDITION, "host_not_live")
    if number == SshRefusal.SSH_REFUSAL_NO_ADDRESS:
        return Refusal(GRPC_FAILED_PRECONDITION, "no_address")
    if number == SshRefusal.SSH_REFUSAL_BAD_SERIAL:
        return Refusal(GRPC_FAILED_PRECONDITION, "bad_serial")
    if number == SshRefusal.SSH_REFUSAL_UNKNOWN_CERT:
        return Refusal(GRPC_NOT_FOUND, "unknown_cert")
    if number == SshRefusal.SSH_REFUSAL_TOO_MANY_TUNNELS:
        return Refusal(GRPC_RESOURCE_EXHAUSTED, "too_many_tunnels")
    if number == SshRefusal.SSH_REFUSAL_DRAINING:
        return Refusal(GRPC_UNAVAILABLE, "draining")
    if number == SshRefusal.SSH_REFUSAL_DIAL_FAILED:
        return Refusal(GRPC_UNAVAILABLE, "dial_failed")
    if number == SshRefusal.SSH_REFUSAL_STORE_FAILED:
        return Refusal(GRPC_INTERNAL, "store_failed")
    if number == SshRefusal.SSH_REFUSAL_AUDIT_UNAVAILABLE:
        return Refusal(GRPC_UNAVAILABLE, "audit_unavailable")
    if number == SshRefusal.SSH_REFUSAL_NOT_REPORTED:
        return Refusal(GRPC_FAILED_PRECONDITION, "not_reported")
    return Refusal.unspecified()


def _console(number: Int) -> Refusal:
    """The refusal of `ConsoleRefusal` value `number`."""
    if number == ConsoleRefusal.CONSOLE_REFUSAL_UNAUTHORIZED:
        return Refusal(GRPC_UNAUTHENTICATED, "unauthorized")
    if number == ConsoleRefusal.CONSOLE_REFUSAL_FORBIDDEN:
        return Refusal(GRPC_PERMISSION_DENIED, "forbidden")
    if number == ConsoleRefusal.CONSOLE_REFUSAL_INVALID_REQUEST:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_request")
    if number == ConsoleRefusal.CONSOLE_REFUSAL_REASON_REQUIRED:
        return Refusal(GRPC_INVALID_ARGUMENT, "reason_required")
    if number == ConsoleRefusal.CONSOLE_REFUSAL_REASON_TOO_LONG:
        return Refusal(GRPC_INVALID_ARGUMENT, "reason_too_long")
    if number == ConsoleRefusal.CONSOLE_REFUSAL_NO_CONSOLE_ACCESS:
        return Refusal(GRPC_PERMISSION_DENIED, "no_console_access")
    if number == ConsoleRefusal.CONSOLE_REFUSAL_POWER_NOT_PERMITTED:
        return Refusal(GRPC_PERMISSION_DENIED, "power_not_permitted")
    if number == ConsoleRefusal.CONSOLE_REFUSAL_HOST_NOT_FOUND:
        return Refusal(GRPC_NOT_FOUND, "host_not_found")
    if number == ConsoleRefusal.CONSOLE_REFUSAL_NO_ADDRESS:
        return Refusal(GRPC_FAILED_PRECONDITION, "no_address")
    if number == ConsoleRefusal.CONSOLE_REFUSAL_NO_BMC_MAC:
        return Refusal(GRPC_FAILED_PRECONDITION, "no_bmc_mac")
    if number == ConsoleRefusal.CONSOLE_REFUSAL_AMBIGUOUS_RECORD:
        return Refusal(GRPC_FAILED_PRECONDITION, "ambiguous_record")
    if number == ConsoleRefusal.CONSOLE_REFUSAL_ADDRESS_MISMATCH:
        return Refusal(GRPC_FAILED_PRECONDITION, "address_mismatch")
    if number == ConsoleRefusal.CONSOLE_REFUSAL_CONSOLE_BUSY:
        return Refusal(GRPC_ALREADY_EXISTS, "console_busy")
    if number == ConsoleRefusal.CONSOLE_REFUSAL_TOO_MANY_SESSIONS:
        return Refusal(GRPC_RESOURCE_EXHAUSTED, "too_many_sessions")
    if number == ConsoleRefusal.CONSOLE_REFUSAL_DEVICE_UNREACHABLE:
        return Refusal(GRPC_UNAVAILABLE, "device_unreachable")
    if number == ConsoleRefusal.CONSOLE_REFUSAL_BMC_BUSY:
        return Refusal(GRPC_UNAVAILABLE, "bmc_busy")
    if number == ConsoleRefusal.CONSOLE_REFUSAL_BMC_AUTH_FAILED:
        return Refusal(GRPC_FAILED_PRECONDITION, "bmc_auth_failed")
    if number == ConsoleRefusal.CONSOLE_REFUSAL_NO_SESSION:
        return Refusal(GRPC_NOT_FOUND, "no_session")
    if number == ConsoleRefusal.CONSOLE_REFUSAL_AUDIT_UNAVAILABLE:
        return Refusal(GRPC_UNAVAILABLE, "audit_unavailable")
    if number == ConsoleRefusal.CONSOLE_REFUSAL_BMC_FAILED:
        return Refusal(GRPC_UNAVAILABLE, "bmc_failed")
    if number == ConsoleRefusal.CONSOLE_REFUSAL_STORE_FAILED:
        return Refusal(GRPC_INTERNAL, "store_failed")
    if number == ConsoleRefusal.CONSOLE_REFUSAL_BMC_SOL_BUSY:
        return Refusal(GRPC_UNAVAILABLE, "bmc_sol_busy")
    return Refusal.unspecified()


def _xcode(number: Int) -> Refusal:
    """The refusal of `XcodeRefusal` value `number`."""
    if number == XcodeRefusal.XCODE_REFUSAL_UNAUTHORIZED:
        return Refusal(GRPC_UNAUTHENTICATED, "unauthorized")
    if number == XcodeRefusal.XCODE_REFUSAL_FORBIDDEN:
        return Refusal(GRPC_PERMISSION_DENIED, "forbidden")
    if number == XcodeRefusal.XCODE_REFUSAL_INVALID_REQUEST:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_request")
    if number == XcodeRefusal.XCODE_REFUSAL_NO_STORE:
        return Refusal(GRPC_FAILED_PRECONDITION, "no_store")
    if number == XcodeRefusal.XCODE_REFUSAL_UNKNOWN_ARCHIVE:
        return Refusal(GRPC_NOT_FOUND, "unknown_archive")
    if number == XcodeRefusal.XCODE_REFUSAL_STORE_FAILED:
        return Refusal(GRPC_INTERNAL, "store_failed")
    if number == XcodeRefusal.XCODE_REFUSAL_AUDIT_UNAVAILABLE:
        return Refusal(GRPC_UNAVAILABLE, "audit_unavailable")
    if number == XcodeRefusal.XCODE_REFUSAL_PARTIAL_LOCKED:
        return Refusal(GRPC_FAILED_PRECONDITION, "partial_locked")
    return Refusal.unspecified()


def _maintenance(number: Int) -> Refusal:
    """The refusal of `MaintenanceRefusal` value `number`."""
    if number == MaintenanceRefusal.MAINTENANCE_REFUSAL_UNAUTHORIZED:
        return Refusal(GRPC_UNAUTHENTICATED, "unauthorized")
    if number == MaintenanceRefusal.MAINTENANCE_REFUSAL_FORBIDDEN:
        return Refusal(GRPC_PERMISSION_DENIED, "forbidden")
    if number == MaintenanceRefusal.MAINTENANCE_REFUSAL_INVALID_REQUEST:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_request")
    if number == MaintenanceRefusal.MAINTENANCE_REFUSAL_UNKNOWN_GROUP:
        return Refusal(GRPC_NOT_FOUND, "unknown_group")
    if number == MaintenanceRefusal.MAINTENANCE_REFUSAL_UNKNOWN_HOST:
        return Refusal(GRPC_NOT_FOUND, "unknown_host")
    if number == MaintenanceRefusal.MAINTENANCE_REFUSAL_UNKNOWN_RUN:
        return Refusal(GRPC_NOT_FOUND, "unknown_run")
    if number == MaintenanceRefusal.MAINTENANCE_REFUSAL_NOTHING_DUE:
        return Refusal(GRPC_FAILED_PRECONDITION, "nothing_due")
    if number == MaintenanceRefusal.MAINTENANCE_REFUSAL_WINDOW_ENDED:
        return Refusal(GRPC_FAILED_PRECONDITION, "window_ended")
    if number == MaintenanceRefusal.MAINTENANCE_REFUSAL_LAST_HOST:
        return Refusal(GRPC_FAILED_PRECONDITION, "last_host")
    if number == MaintenanceRefusal.MAINTENANCE_REFUSAL_HOST_IN_MAINTENANCE:
        return Refusal(GRPC_FAILED_PRECONDITION, "host_in_maintenance")
    if number == MaintenanceRefusal.MAINTENANCE_REFUSAL_RUN_ENDED:
        return Refusal(GRPC_FAILED_PRECONDITION, "run_ended")
    if number == MaintenanceRefusal.MAINTENANCE_REFUSAL_NOT_IN_RUN:
        return Refusal(GRPC_NOT_FOUND, "not_in_run")
    if number == MaintenanceRefusal.MAINTENANCE_REFUSAL_NOT_HALTED:
        return Refusal(GRPC_FAILED_PRECONDITION, "not_halted")
    if number == MaintenanceRefusal.MAINTENANCE_REFUSAL_STORE_FAILED:
        return Refusal(GRPC_INTERNAL, "store_failed")
    if number == MaintenanceRefusal.MAINTENANCE_REFUSAL_AUDIT_UNAVAILABLE:
        return Refusal(GRPC_UNAVAILABLE, "audit_unavailable")
    if number == MaintenanceRefusal.MAINTENANCE_REFUSAL_NOTES_REQUIRED:
        return Refusal(GRPC_INVALID_ARGUMENT, "notes_required")
    if number == MaintenanceRefusal.MAINTENANCE_REFUSAL_REPAIR_RUN:
        return Refusal(GRPC_FAILED_PRECONDITION, "repair_run")
    return Refusal.unspecified()


def _alerts(number: Int) -> Refusal:
    """The refusal of `AlertsRefusal` value `number`."""
    if number == AlertsRefusal.ALERTS_REFUSAL_UNAUTHORIZED:
        return Refusal(GRPC_UNAUTHENTICATED, "unauthorized")
    if number == AlertsRefusal.ALERTS_REFUSAL_FORBIDDEN:
        return Refusal(GRPC_PERMISSION_DENIED, "forbidden")
    if number == AlertsRefusal.ALERTS_REFUSAL_STORE_FAILED:
        return Refusal(GRPC_INTERNAL, "store_failed")
    if number == AlertsRefusal.ALERTS_REFUSAL_NOTES_REQUIRED:
        return Refusal(GRPC_INVALID_ARGUMENT, "notes_required")
    if number == AlertsRefusal.ALERTS_REFUSAL_INVALID_REQUEST:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_request")
    if number == AlertsRefusal.ALERTS_REFUSAL_UNKNOWN_ALERT:
        return Refusal(GRPC_NOT_FOUND, "unknown_alert")
    if number == AlertsRefusal.ALERTS_REFUSAL_UNKNOWN_HOST:
        return Refusal(GRPC_NOT_FOUND, "unknown_host")
    if number == AlertsRefusal.ALERTS_REFUSAL_AUDIT_UNAVAILABLE:
        return Refusal(GRPC_UNAVAILABLE, "audit_unavailable")
    return Refusal.unspecified()


def _layout(number: Int) -> Refusal:
    """The refusal of `LayoutRefusal` value `number`."""
    if number == LayoutRefusal.LAYOUT_REFUSAL_UNAUTHORIZED:
        return Refusal(GRPC_UNAUTHENTICATED, "unauthorized")
    if number == LayoutRefusal.LAYOUT_REFUSAL_FORBIDDEN:
        return Refusal(GRPC_PERMISSION_DENIED, "forbidden")
    if number == LayoutRefusal.LAYOUT_REFUSAL_INVALID_REQUEST:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_request")
    if number == LayoutRefusal.LAYOUT_REFUSAL_STORE_FAILED:
        return Refusal(GRPC_INTERNAL, "store_failed")
    if number == LayoutRefusal.LAYOUT_REFUSAL_AUDIT_UNAVAILABLE:
        return Refusal(GRPC_UNAVAILABLE, "audit_unavailable")
    if number == LayoutRefusal.LAYOUT_REFUSAL_UNKNOWN_ROW:
        return Refusal(GRPC_NOT_FOUND, "unknown_row")
    if number == LayoutRefusal.LAYOUT_REFUSAL_UNKNOWN_RACK:
        return Refusal(GRPC_NOT_FOUND, "unknown_rack")
    if number == LayoutRefusal.LAYOUT_REFUSAL_UNKNOWN_PLACEMENT:
        return Refusal(GRPC_NOT_FOUND, "unknown_placement")
    if number == LayoutRefusal.LAYOUT_REFUSAL_NAME_TAKEN:
        return Refusal(GRPC_ALREADY_EXISTS, "name_taken")
    if number == LayoutRefusal.LAYOUT_REFUSAL_IN_USE:
        return Refusal(GRPC_FAILED_PRECONDITION, "in_use")
    if number == LayoutRefusal.LAYOUT_REFUSAL_OVERLAP:
        return Refusal(GRPC_FAILED_PRECONDITION, "overlap")
    if number == LayoutRefusal.LAYOUT_REFUSAL_OUT_OF_RACK:
        return Refusal(GRPC_FAILED_PRECONDITION, "out_of_rack")
    if number == LayoutRefusal.LAYOUT_REFUSAL_CAPACITY:
        return Refusal(GRPC_FAILED_PRECONDITION, "capacity")
    if number == LayoutRefusal.LAYOUT_REFUSAL_UNKNOWN_DEVICE:
        return Refusal(GRPC_NOT_FOUND, "unknown_device")
    if number == LayoutRefusal.LAYOUT_REFUSAL_UNKNOWN_SLED:
        return Refusal(GRPC_NOT_FOUND, "unknown_sled")
    return Refusal.unspecified()


def _coordinator(number: Int) -> Refusal:
    """The refusal of `CoordinatorRefusal` value `number`."""
    if number == CoordinatorRefusal.COORDINATOR_REFUSAL_FORBIDDEN:
        return Refusal(GRPC_PERMISSION_DENIED, "forbidden")
    if number == CoordinatorRefusal.COORDINATOR_REFUSAL_INVALID_HEARTBEAT:
        return Refusal(GRPC_INVALID_ARGUMENT, "invalid_heartbeat")
    if number == CoordinatorRefusal.COORDINATOR_REFUSAL_PENDING_FULL:
        return Refusal(GRPC_RESOURCE_EXHAUSTED, "pending_full")
    if number == CoordinatorRefusal.COORDINATOR_REFUSAL_KEY_NOT_P256:
        return Refusal(GRPC_INVALID_ARGUMENT, "key_not_p256")
    if number == CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_CSR:
        return Refusal(GRPC_INVALID_ARGUMENT, "bad_csr")
    if number == CoordinatorRefusal.COORDINATOR_REFUSAL_DENIED:
        return Refusal(GRPC_PERMISSION_DENIED, "denied")
    if number == CoordinatorRefusal.COORDINATOR_REFUSAL_UNKNOWN_REQUEST:
        return Refusal(GRPC_NOT_FOUND, "unknown_request")
    if number == CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_SIGNATURE:
        return Refusal(GRPC_UNAUTHENTICATED, "bad_signature")
    if number == CoordinatorRefusal.COORDINATOR_REFUSAL_RENEWAL_NOT_ALLOWED:
        return Refusal(GRPC_FAILED_PRECONDITION, "renewal_not_allowed")
    return Refusal.unspecified()


def refusal_of(service: Int, number: Int) -> Refusal:
    """What value `number` of the refusal enum of `service` (one of the `SVC_` constants) answers: its code and its token. A number no table holds, and a service no constant names, is INTERNAL `unspecified`."""
    if service == SVC_HOSTS:
        return _hosts(number)
    if service == SVC_RELEASES:
        return _releases(number)
    if service == SVC_SERVICES:
        return _services(number)
    if service == SVC_ENROLLMENT:
        return _enrollment(number)
    if service == SVC_AUDIT:
        return _audit(number)
    if service == SVC_HARDWARE:
        return _hardware(number)
    if service == SVC_ROLLOUTS:
        return _rollouts(number)
    if service == SVC_REPOSITORIES:
        return _repositories(number)
    if service == SVC_HOST_GROUPS:
        return _host_groups(number)
    if service == SVC_USERS:
        return _users(number)
    if service == SVC_API_TOKENS:
        return _api_tokens(number)
    if service == SVC_SSH:
        return _ssh(number)
    if service == SVC_CONSOLE:
        return _console(number)
    if service == SVC_XCODE:
        return _xcode(number)
    if service == SVC_MAINTENANCE:
        return _maintenance(number)
    if service == SVC_ALERTS:
        return _alerts(number)
    if service == SVC_LAYOUT:
        return _layout(number)
    if service == SVC_AGENT:
        return _coordinator(number)
    return Refusal.unspecified()


def refusal_status(service: Int, number: Int) -> GrpcStatus:
    """The status a call answers with when it raises value `number` of the refusal enum of `service`: the code, and the token as the whole message."""
    return refusal_of(service, number).status()
