# =============================================================================
# test_refusals.mojo -- the status of every refusal value of the operator API and of the agent: the code the proto's comment on
# the value names, and a message that is exactly the value's token.
# =============================================================================
#
# The port of the refusal tests of crates/hostkeeper-coordinator/src/grpc/tests, test by test:
#
#   refusal.rs::every_refusal_value_has_the_code_and_token_its_proto_comment_names   (Hosts, Releases, Services, Enrollment, Audit,
#       Hardware, Rollouts, Repositories, HostGroups, Users, ApiTokens)               -> test_every_refusal_value_has_the_code_and_token_its_proto_comment_names
#   refusal.rs::every_ssh_refusal_value_has_the_code_and_token_its_proto_comment_names -> test_every_ssh_refusal_value_has_the_code_and_token_its_proto_comment_names
#   refusal.rs::every_console_refusal_has_the_code_and_token_its_proto_comment_names   -> test_every_console_refusal_has_the_code_and_token_its_proto_comment_names
#   refusal.rs::every_xcode_refusal_has_the_code_and_token_its_proto_comment_names     -> test_every_xcode_refusal_has_the_code_and_token_its_proto_comment_names
#   refusal.rs::every_maintenance_refusal_has_the_code_and_token_its_proto_comment_names -> test_every_maintenance_refusal_has_the_code_and_token_its_proto_comment_names
#   refusal_alerts.rs::every_alerts_refusal_value_has_the_code_and_token_its_proto_comment_names -> test_every_alerts_refusal_value_has_the_code_and_token_its_proto_comment_names
#   refusal.rs::a_token_status_carries_the_code_and_exactly_the_token                  -> test_a_token_status_carries_the_code_and_exactly_the_token
#
# New (no Rust test of their own):
#
#   test_every_layout_refusal_value_has_the_code_and_token_its_proto_comment_names   the Rust `refusal::layout` has no table test; its
#       match arms (refusal.rs) are written out here so a value the enum gains, or a code that moves, fails
#   test_every_coordinator_refusal_value_has_the_code_and_token_its_proto_comment_names   the agent's `CoordinatorRefusal`, whose codes are
#       the proto's comments (agent.proto) and whose tokens are its names less `COORDINATOR_REFUSAL_`
#   test_an_unknown_number_is_internal_unspecified, test_every_operator_enum_names_unauthorized_and_forbidden_at_1_and_2,
#   test_the_service_constants_are_distinct
#
# What differs from the Rust file, and why:
#
# - Rust `assert_table` also asserts `refused.details().is_empty()`. A `GrpcStatus` is a code and a message and has no details field, so
#   "no status carries details" is structural; the equality of the whole `GrpcStatus` with `GrpcStatus(code, token)` is the assertion.
# - Rust walks the enum with `E::try_from(n)` until it fails; the Mojo walk is the numbers 0 to 63 whose `json_name()` starts with the
#   enum's prefix (a number the enum does not have reads as its own number), as the enrollment package's `test_refusals` does.
# - A number the table does not hold cannot occur in Rust (the match is exhaustive); the Mojo answer is INTERNAL `unspecified`
#   (the Rust match is exhaustive), pinned by `test_an_unknown_number_is_internal_unspecified`.
# - `HardwareRefusal` is in the first Rust test as one of its 11 tables; `MdmRefusal` has no mapping (the service is retired).
#
# Every expected pair is written out here, not read from the code under test: the code is the Rust `match` of refusal.rs.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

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
from hostkeeper_coordinator_api.refusals import (
    SVC_AGENT,
    SVC_ALERTS,
    SVC_API_TOKENS,
    SVC_AUDIT,
    SVC_CONSOLE,
    SVC_ENROLLMENT,
    SVC_HARDWARE,
    SVC_HOSTS,
    SVC_HOST_GROUPS,
    SVC_LAYOUT,
    SVC_MAINTENANCE,
    SVC_RELEASES,
    SVC_REPOSITORIES,
    SVC_ROLLOUTS,
    SVC_SERVICES,
    SVC_SSH,
    SVC_USERS,
    SVC_XCODE,
    refusal_of,
    refusal_status,
)

comptime WALK_LIMIT = 64
"""The numbers the walk of an enum looks at: the largest enum has 33 values."""


struct Table(Movable):
    """The table of one enum as the test writes it: the number, the code and the token of each value, in the order of the numbers."""

    var numbers: List[Int]
    var codes: List[UInt8]
    var tokens: List[String]

    def __init__(out self):
        self.numbers = List[Int]()
        self.codes = List[UInt8]()
        self.tokens = List[String]()

    def row(mut self, number: Int, code: UInt8, token: String):
        self.numbers.append(number)
        self.codes.append(code)
        self.tokens.append(token.copy())


struct Walk(Movable):
    """What the generated enum says of itself: the numbers it has and the name of each, found by asking `json_name` of 0 to 63."""

    var numbers: List[Int]
    var names: List[String]

    def __init__(out self):
        self.numbers = List[Int]()
        self.names = List[String]()

    def see(mut self, number: Int, name: String, prefix: String):
        if name.startswith(prefix):
            self.numbers.append(number)
            self.names.append(name.copy())


def _check(service: Int, prefix: String, table: Table, walk: Walk) raises:
    """The table names every value of the enum once, in the order of its numbers; each value answers its code and exactly its token."""
    assert_true(walk.numbers == table.numbers, String(prefix, " table names every value of the enum, in number order"))
    for i in range(len(table.numbers)):
        var number = table.numbers[i]
        var want = Refusal(table.codes[i], table.tokens[i])
        assert_equal(refusal_of(service, number), want, walk.names[i])
        assert_equal(refusal_status(service, number), GrpcStatus(table.codes[i], table.tokens[i]), walk.names[i])
        assert_equal(walk.names[i], String(prefix, table.tokens[i].upper()))


def _walk_hosts() -> Walk:
    var walk = Walk()
    for n in range(0, WALK_LIMIT):
        walk.see(n, HostsRefusal(n).json_name(), "HOSTS_REFUSAL_")
    return walk^


def _table_hosts() -> Table:
    var t = Table()
    t.row(HostsRefusal.HOSTS_REFUSAL_UNSPECIFIED, GRPC_INTERNAL, "unspecified")
    t.row(HostsRefusal.HOSTS_REFUSAL_UNAUTHORIZED, GRPC_UNAUTHENTICATED, "unauthorized")
    t.row(HostsRefusal.HOSTS_REFUSAL_FORBIDDEN, GRPC_PERMISSION_DENIED, "forbidden")
    t.row(HostsRefusal.HOSTS_REFUSAL_INVALID_REQUEST, GRPC_INVALID_ARGUMENT, "invalid_request")
    t.row(HostsRefusal.HOSTS_REFUSAL_UNKNOWN_SERVICE, GRPC_NOT_FOUND, "unknown_service")
    t.row(HostsRefusal.HOSTS_REFUSAL_UNKNOWN_HOST, GRPC_NOT_FOUND, "unknown_host")
    t.row(HostsRefusal.HOSTS_REFUSAL_CAPACITY, GRPC_RESOURCE_EXHAUSTED, "capacity")
    t.row(HostsRefusal.HOSTS_REFUSAL_STORE_FAILED, GRPC_INTERNAL, "store_failed")
    t.row(HostsRefusal.HOSTS_REFUSAL_AUDIT_UNAVAILABLE, GRPC_UNAVAILABLE, "audit_unavailable")
    t.row(HostsRefusal.HOSTS_REFUSAL_DAEMON_TOO_OLD, GRPC_FAILED_PRECONDITION, "daemon_too_old")
    t.row(HostsRefusal.HOSTS_REFUSAL_NOTHING_TO_RETRY, GRPC_FAILED_PRECONDITION, "nothing_to_retry")
    return t^


def _check_hosts() raises:
    _check(SVC_HOSTS, "HOSTS_REFUSAL_", _table_hosts(), _walk_hosts())


def _walk_releases() -> Walk:
    var walk = Walk()
    for n in range(0, WALK_LIMIT):
        walk.see(n, ReleasesRefusal(n).json_name(), "RELEASES_REFUSAL_")
    return walk^


def _table_releases() -> Table:
    var t = Table()
    t.row(ReleasesRefusal.RELEASES_REFUSAL_UNSPECIFIED, GRPC_INTERNAL, "unspecified")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_UNAUTHORIZED, GRPC_UNAUTHENTICATED, "unauthorized")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_FORBIDDEN, GRPC_PERMISSION_DENIED, "forbidden")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_KEYS_UNAVAILABLE, GRPC_UNAVAILABLE, "keys_unavailable")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_INVALID_REQUEST, GRPC_INVALID_ARGUMENT, "invalid_request")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_UNKNOWN_SERVICE, GRPC_NOT_FOUND, "unknown_service")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_GENERATION_CONFLICT, GRPC_ABORTED, "generation_conflict")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_HELD_BAD, GRPC_FAILED_PRECONDITION, "held_bad")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_BELOW_MIN_VERSION, GRPC_FAILED_PRECONDITION, "below_min_version")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_NOT_HALTED, GRPC_FAILED_PRECONDITION, "not_halted")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_NOT_MARKED_BAD, GRPC_FAILED_PRECONDITION, "not_marked_bad")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_STORE_FAILED, GRPC_INTERNAL, "store_failed")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_NO_DIGEST, GRPC_FAILED_PRECONDITION, "no_digest")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_SELF_SERVICE, GRPC_FAILED_PRECONDITION, "self_service")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_CONFIRM_MISMATCH, GRPC_INVALID_ARGUMENT, "confirm_mismatch")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_ALREADY_BAD, GRPC_FAILED_PRECONDITION, "already_bad")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_ALREADY_HALTED, GRPC_FAILED_PRECONDITION, "already_halted")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_UNKNOWN_TARGET, GRPC_INVALID_ARGUMENT, "unknown_target")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_AUDIT_UNAVAILABLE, GRPC_UNAVAILABLE, "audit_unavailable")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_NOT_IN_CHANNEL, GRPC_FAILED_PRECONDITION, "not_in_channel")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_CHANNEL_DIGEST_MISMATCH, GRPC_FAILED_PRECONDITION, "channel_digest_mismatch")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_INDEX_DIGEST_MISMATCH, GRPC_INVALID_ARGUMENT, "index_digest_mismatch")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_INDEX_INVALID, GRPC_INVALID_ARGUMENT, "index_invalid")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_INVALID_WAIT, GRPC_INVALID_ARGUMENT, "invalid_wait")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_TOO_MANY_WAITS, GRPC_FAILED_PRECONDITION, "too_many_waits")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_TARGET_INVALID, GRPC_INVALID_ARGUMENT, "target_invalid")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_RELEASE_EXISTS, GRPC_FAILED_PRECONDITION, "release_exists")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_RELEASE_UNKNOWN, GRPC_NOT_FOUND, "release_unknown")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_REPOSITORY_UNKNOWN, GRPC_FAILED_PRECONDITION, "repository_unknown")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_NOT_IN_HOST_GROUP, GRPC_FAILED_PRECONDITION, "not_in_host_group")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_AMBIGUOUS_HOST_GROUP, GRPC_FAILED_PRECONDITION, "ambiguous_host_group")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_LIMITS_IN_HOST_GROUP, GRPC_INVALID_ARGUMENT, "limits_in_host_group")
    t.row(ReleasesRefusal.RELEASES_REFUSAL_STATE_CHANGED, GRPC_ABORTED, "state_changed")
    return t^


def _check_releases() raises:
    _check(SVC_RELEASES, "RELEASES_REFUSAL_", _table_releases(), _walk_releases())


def _walk_services() -> Walk:
    var walk = Walk()
    for n in range(0, WALK_LIMIT):
        walk.see(n, ServicesRefusal(n).json_name(), "SERVICES_REFUSAL_")
    return walk^


def _table_services() -> Table:
    var t = Table()
    t.row(ServicesRefusal.SERVICES_REFUSAL_UNSPECIFIED, GRPC_INTERNAL, "unspecified")
    t.row(ServicesRefusal.SERVICES_REFUSAL_UNAUTHORIZED, GRPC_UNAUTHENTICATED, "unauthorized")
    t.row(ServicesRefusal.SERVICES_REFUSAL_FORBIDDEN, GRPC_PERMISSION_DENIED, "forbidden")
    t.row(ServicesRefusal.SERVICES_REFUSAL_INVALID_REQUEST, GRPC_INVALID_ARGUMENT, "invalid_request")
    t.row(ServicesRefusal.SERVICES_REFUSAL_UNKNOWN_SERVICE, GRPC_NOT_FOUND, "unknown_service")
    t.row(ServicesRefusal.SERVICES_REFUSAL_UNKNOWN_HOST, GRPC_NOT_FOUND, "unknown_host")
    t.row(ServicesRefusal.SERVICES_REFUSAL_NOT_ASSIGNED, GRPC_FAILED_PRECONDITION, "not_assigned")
    t.row(ServicesRefusal.SERVICES_REFUSAL_NOT_HELD, GRPC_FAILED_PRECONDITION, "not_held")
    t.row(ServicesRefusal.SERVICES_REFUSAL_STORE_FAILED, GRPC_INTERNAL, "store_failed")
    t.row(ServicesRefusal.SERVICES_REFUSAL_UNKNOWN_ROLE, GRPC_NOT_FOUND, "unknown_role")
    t.row(ServicesRefusal.SERVICES_REFUSAL_BELOW_MIN_VERSION, GRPC_FAILED_PRECONDITION, "below_min_version")
    t.row(ServicesRefusal.SERVICES_REFUSAL_AUDIT_UNAVAILABLE, GRPC_UNAVAILABLE, "audit_unavailable")
    t.row(ServicesRefusal.SERVICES_REFUSAL_PLACED_BY_HOST_GROUP, GRPC_FAILED_PRECONDITION, "placed_by_host_group")
    t.row(ServicesRefusal.SERVICES_REFUSAL_UNKNOWN_HOST_GROUP, GRPC_NOT_FOUND, "unknown_host_group")
    t.row(ServicesRefusal.SERVICES_REFUSAL_NOT_IN_HOST_GROUP, GRPC_FAILED_PRECONDITION, "not_in_host_group")
    t.row(ServicesRefusal.SERVICES_REFUSAL_REPOSITORY_UNKNOWN, GRPC_NOT_FOUND, "repository_unknown")
    t.row(ServicesRefusal.SERVICES_REFUSAL_IN_USE, GRPC_FAILED_PRECONDITION, "in_use")
    t.row(ServicesRefusal.SERVICES_REFUSAL_PUBLISHER_UNKNOWN, GRPC_NOT_FOUND, "publisher_unknown")
    return t^


def _check_services() raises:
    _check(SVC_SERVICES, "SERVICES_REFUSAL_", _table_services(), _walk_services())


def _walk_enrollment() -> Walk:
    var walk = Walk()
    for n in range(0, WALK_LIMIT):
        walk.see(n, EnrollmentRefusal(n).json_name(), "ENROLLMENT_REFUSAL_")
    return walk^


def _table_enrollment() -> Table:
    var t = Table()
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_UNSPECIFIED, GRPC_INTERNAL, "unspecified")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_UNAUTHORIZED, GRPC_UNAUTHENTICATED, "unauthorized")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_FORBIDDEN, GRPC_PERMISSION_DENIED, "forbidden")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_UNKNOWN_REQUEST, GRPC_NOT_FOUND, "unknown_request")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_KEY_MISMATCH, GRPC_FAILED_PRECONDITION, "key_mismatch")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_HOST_ID_TAKEN, GRPC_ALREADY_EXISTS, "host_id_taken")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_PENDING_FULL, GRPC_RESOURCE_EXHAUSTED, "pending_full")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_DUPLICATE_CLAIM, GRPC_FAILED_PRECONDITION, "duplicate_claim")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_HOST_ID, GRPC_INVALID_ARGUMENT, "invalid_host_id")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_ROLE, GRPC_INVALID_ARGUMENT, "invalid_role")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_SERVICE, GRPC_INVALID_ARGUMENT, "invalid_service")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_REQUEST, GRPC_INVALID_ARGUMENT, "invalid_request")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_NOT_PENDING, GRPC_FAILED_PRECONDITION, "not_pending")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_DENIED, GRPC_FAILED_PRECONDITION, "denied")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_STORE_FAILED, GRPC_INTERNAL, "store_failed")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_RECORD_EXISTS, GRPC_ALREADY_EXISTS, "record_exists")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_RECORD_CONFLICT, GRPC_ALREADY_EXISTS, "record_conflict")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_NO_RECORD, GRPC_NOT_FOUND, "no_record")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_CAPACITY, GRPC_RESOURCE_EXHAUSTED, "capacity")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_AUDIT_UNAVAILABLE, GRPC_UNAVAILABLE, "audit_unavailable")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_RECORD_MISMATCH, GRPC_FAILED_PRECONDITION, "record_mismatch")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_RECORD_CONTESTED, GRPC_FAILED_PRECONDITION, "record_contested")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_WINDOW, GRPC_INVALID_ARGUMENT, "invalid_window")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_RECORD_USED, GRPC_FAILED_PRECONDITION, "record_used")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_SERVICES_RETIRED, GRPC_INVALID_ARGUMENT, "services_retired")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_HOST_GROUP_DIFFERS, GRPC_FAILED_PRECONDITION, "host_group_differs")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_UNKNOWN_HOST_GROUP, GRPC_NOT_FOUND, "unknown_host_group")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_PLACEMENT_INVALID, GRPC_INVALID_ARGUMENT, "placement_invalid")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_UNKNOWN_RACK, GRPC_NOT_FOUND, "unknown_rack")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_PLACEMENT_OVERLAP, GRPC_FAILED_PRECONDITION, "placement_overlap")
    t.row(EnrollmentRefusal.ENROLLMENT_REFUSAL_PLACEMENT_OUT_OF_RACK, GRPC_FAILED_PRECONDITION, "placement_out_of_rack")
    return t^


def _check_enrollment() raises:
    _check(SVC_ENROLLMENT, "ENROLLMENT_REFUSAL_", _table_enrollment(), _walk_enrollment())


def _walk_audit() -> Walk:
    var walk = Walk()
    for n in range(0, WALK_LIMIT):
        walk.see(n, AuditRefusal(n).json_name(), "AUDIT_REFUSAL_")
    return walk^


def _table_audit() -> Table:
    var t = Table()
    t.row(AuditRefusal.AUDIT_REFUSAL_UNSPECIFIED, GRPC_INTERNAL, "unspecified")
    t.row(AuditRefusal.AUDIT_REFUSAL_UNAUTHORIZED, GRPC_UNAUTHENTICATED, "unauthorized")
    t.row(AuditRefusal.AUDIT_REFUSAL_FORBIDDEN, GRPC_PERMISSION_DENIED, "forbidden")
    t.row(AuditRefusal.AUDIT_REFUSAL_INVALID_REQUEST, GRPC_INVALID_ARGUMENT, "invalid_request")
    t.row(AuditRefusal.AUDIT_REFUSAL_STORE_FAILED, GRPC_INTERNAL, "store_failed")
    return t^


def _check_audit() raises:
    _check(SVC_AUDIT, "AUDIT_REFUSAL_", _table_audit(), _walk_audit())


def _walk_hardware() -> Walk:
    var walk = Walk()
    for n in range(0, WALK_LIMIT):
        walk.see(n, HardwareRefusal(n).json_name(), "HARDWARE_REFUSAL_")
    return walk^


def _table_hardware() -> Table:
    var t = Table()
    t.row(HardwareRefusal.HARDWARE_REFUSAL_UNSPECIFIED, GRPC_INTERNAL, "unspecified")
    t.row(HardwareRefusal.HARDWARE_REFUSAL_UNAUTHORIZED, GRPC_UNAUTHENTICATED, "unauthorized")
    t.row(HardwareRefusal.HARDWARE_REFUSAL_FORBIDDEN, GRPC_PERMISSION_DENIED, "forbidden")
    t.row(HardwareRefusal.HARDWARE_REFUSAL_INVALID_REQUEST, GRPC_INVALID_ARGUMENT, "invalid_request")
    t.row(HardwareRefusal.HARDWARE_REFUSAL_STORE_FAILED, GRPC_INTERNAL, "store_failed")
    return t^


def _check_hardware() raises:
    _check(SVC_HARDWARE, "HARDWARE_REFUSAL_", _table_hardware(), _walk_hardware())


def _walk_rollouts() -> Walk:
    var walk = Walk()
    for n in range(0, WALK_LIMIT):
        walk.see(n, RolloutsRefusal(n).json_name(), "ROLLOUTS_REFUSAL_")
    return walk^


def _table_rollouts() -> Table:
    var t = Table()
    t.row(RolloutsRefusal.ROLLOUTS_REFUSAL_UNSPECIFIED, GRPC_INTERNAL, "unspecified")
    t.row(RolloutsRefusal.ROLLOUTS_REFUSAL_UNAUTHORIZED, GRPC_UNAUTHENTICATED, "unauthorized")
    t.row(RolloutsRefusal.ROLLOUTS_REFUSAL_FORBIDDEN, GRPC_PERMISSION_DENIED, "forbidden")
    t.row(RolloutsRefusal.ROLLOUTS_REFUSAL_INVALID_REQUEST, GRPC_INVALID_ARGUMENT, "invalid_request")
    t.row(RolloutsRefusal.ROLLOUTS_REFUSAL_UNKNOWN_SERVICE, GRPC_NOT_FOUND, "unknown_service")
    t.row(RolloutsRefusal.ROLLOUTS_REFUSAL_NO_DESIRED, GRPC_FAILED_PRECONDITION, "no_desired")
    t.row(RolloutsRefusal.ROLLOUTS_REFUSAL_NOT_WAITING, GRPC_FAILED_PRECONDITION, "not_waiting")
    t.row(RolloutsRefusal.ROLLOUTS_REFUSAL_ALREADY_PAUSED, GRPC_FAILED_PRECONDITION, "already_paused")
    t.row(RolloutsRefusal.ROLLOUTS_REFUSAL_NOT_PAUSED, GRPC_FAILED_PRECONDITION, "not_paused")
    t.row(RolloutsRefusal.ROLLOUTS_REFUSAL_STORE_FAILED, GRPC_INTERNAL, "store_failed")
    t.row(RolloutsRefusal.ROLLOUTS_REFUSAL_AUDIT_UNAVAILABLE, GRPC_UNAVAILABLE, "audit_unavailable")
    t.row(RolloutsRefusal.ROLLOUTS_REFUSAL_AMBIGUOUS_HOST_GROUP, GRPC_FAILED_PRECONDITION, "ambiguous_host_group")
    t.row(RolloutsRefusal.ROLLOUTS_REFUSAL_NOT_IN_HOST_GROUP, GRPC_FAILED_PRECONDITION, "not_in_host_group")
    return t^


def _check_rollouts() raises:
    _check(SVC_ROLLOUTS, "ROLLOUTS_REFUSAL_", _table_rollouts(), _walk_rollouts())


def _walk_repositories() -> Walk:
    var walk = Walk()
    for n in range(0, WALK_LIMIT):
        walk.see(n, RepositoriesRefusal(n).json_name(), "REPOSITORIES_REFUSAL_")
    return walk^


def _table_repositories() -> Table:
    var t = Table()
    t.row(RepositoriesRefusal.REPOSITORIES_REFUSAL_UNSPECIFIED, GRPC_INTERNAL, "unspecified")
    t.row(RepositoriesRefusal.REPOSITORIES_REFUSAL_UNAUTHORIZED, GRPC_UNAUTHENTICATED, "unauthorized")
    t.row(RepositoriesRefusal.REPOSITORIES_REFUSAL_FORBIDDEN, GRPC_PERMISSION_DENIED, "forbidden")
    t.row(RepositoriesRefusal.REPOSITORIES_REFUSAL_INVALID_REQUEST, GRPC_INVALID_ARGUMENT, "invalid_request")
    t.row(RepositoriesRefusal.REPOSITORIES_REFUSAL_KEYRING_INVALID, GRPC_INVALID_ARGUMENT, "keyring_invalid")
    t.row(RepositoriesRefusal.REPOSITORIES_REFUSAL_UNKNOWN_REPOSITORY, GRPC_NOT_FOUND, "unknown_repository")
    t.row(RepositoriesRefusal.REPOSITORIES_REFUSAL_IN_USE, GRPC_FAILED_PRECONDITION, "in_use")
    t.row(RepositoriesRefusal.REPOSITORIES_REFUSAL_CONFLICT, GRPC_FAILED_PRECONDITION, "conflict")
    t.row(RepositoriesRefusal.REPOSITORIES_REFUSAL_CAPACITY, GRPC_RESOURCE_EXHAUSTED, "capacity")
    t.row(RepositoriesRefusal.REPOSITORIES_REFUSAL_STORE_FAILED, GRPC_INTERNAL, "store_failed")
    t.row(RepositoriesRefusal.REPOSITORIES_REFUSAL_AUDIT_UNAVAILABLE, GRPC_UNAVAILABLE, "audit_unavailable")
    t.row(RepositoriesRefusal.REPOSITORIES_REFUSAL_CREDENTIAL_UNUSABLE, GRPC_FAILED_PRECONDITION, "credential_unusable")
    t.row(RepositoriesRefusal.REPOSITORIES_REFUSAL_DISCOVERY_FAILED, GRPC_UNAVAILABLE, "discovery_failed")
    t.row(RepositoriesRefusal.REPOSITORIES_REFUSAL_DESCRIPTOR_INVALID, GRPC_INVALID_ARGUMENT, "descriptor_invalid")
    t.row(RepositoriesRefusal.REPOSITORIES_REFUSAL_DESCRIPTOR_CHANGED, GRPC_FAILED_PRECONDITION, "descriptor_changed")
    t.row(RepositoriesRefusal.REPOSITORIES_REFUSAL_BUILTIN, GRPC_FAILED_PRECONDITION, "builtin")
    return t^


def _check_repositories() raises:
    _check(SVC_REPOSITORIES, "REPOSITORIES_REFUSAL_", _table_repositories(), _walk_repositories())


def _walk_host_groups() -> Walk:
    var walk = Walk()
    for n in range(0, WALK_LIMIT):
        walk.see(n, HostGroupsRefusal(n).json_name(), "HOST_GROUPS_REFUSAL_")
    return walk^


def _table_host_groups() -> Table:
    var t = Table()
    t.row(HostGroupsRefusal.HOST_GROUPS_REFUSAL_UNSPECIFIED, GRPC_INTERNAL, "unspecified")
    t.row(HostGroupsRefusal.HOST_GROUPS_REFUSAL_UNAUTHORIZED, GRPC_UNAUTHENTICATED, "unauthorized")
    t.row(HostGroupsRefusal.HOST_GROUPS_REFUSAL_FORBIDDEN, GRPC_PERMISSION_DENIED, "forbidden")
    t.row(HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_REQUEST, GRPC_INVALID_ARGUMENT, "invalid_request")
    t.row(HostGroupsRefusal.HOST_GROUPS_REFUSAL_STORE_FAILED, GRPC_INTERNAL, "store_failed")
    t.row(HostGroupsRefusal.HOST_GROUPS_REFUSAL_AUDIT_UNAVAILABLE, GRPC_UNAVAILABLE, "audit_unavailable")
    t.row(HostGroupsRefusal.HOST_GROUPS_REFUSAL_UNKNOWN_HOST_GROUP, GRPC_NOT_FOUND, "unknown_host_group")
    t.row(HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_HOST_GROUP, GRPC_INVALID_ARGUMENT, "invalid_host_group")
    t.row(HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_PACKAGE, GRPC_INVALID_ARGUMENT, "invalid_package")
    t.row(HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_POLICY, GRPC_INVALID_ARGUMENT, "invalid_policy")
    t.row(HostGroupsRefusal.HOST_GROUPS_REFUSAL_HOSTKEEPER_NOT_LISTED, GRPC_FAILED_PRECONDITION, "hostkeeper_not_listed")
    t.row(HostGroupsRefusal.HOST_GROUPS_REFUSAL_TOO_MANY_PACKAGES, GRPC_INVALID_ARGUMENT, "too_many_packages")
    t.row(HostGroupsRefusal.HOST_GROUPS_REFUSAL_GENERATION_MISMATCH, GRPC_FAILED_PRECONDITION, "generation_mismatch")
    t.row(HostGroupsRefusal.HOST_GROUPS_REFUSAL_NOT_EMPTY, GRPC_FAILED_PRECONDITION, "not_empty")
    t.row(HostGroupsRefusal.HOST_GROUPS_REFUSAL_UNKNOWN_HOST, GRPC_NOT_FOUND, "unknown_host")
    t.row(HostGroupsRefusal.HOST_GROUPS_REFUSAL_SAME_HOST_GROUP, GRPC_FAILED_PRECONDITION, "same_host_group")
    t.row(HostGroupsRefusal.HOST_GROUPS_REFUSAL_RESERVED_HOST_GROUP, GRPC_FAILED_PRECONDITION, "reserved_host_group")
    t.row(HostGroupsRefusal.HOST_GROUPS_REFUSAL_HOST_IN_MAINTENANCE, GRPC_FAILED_PRECONDITION, "host_in_maintenance")
    return t^


def _check_host_groups() raises:
    _check(SVC_HOST_GROUPS, "HOST_GROUPS_REFUSAL_", _table_host_groups(), _walk_host_groups())


def _walk_users() -> Walk:
    var walk = Walk()
    for n in range(0, WALK_LIMIT):
        walk.see(n, UsersRefusal(n).json_name(), "USERS_REFUSAL_")
    return walk^


def _table_users() -> Table:
    var t = Table()
    t.row(UsersRefusal.USERS_REFUSAL_UNSPECIFIED, GRPC_INTERNAL, "unspecified")
    t.row(UsersRefusal.USERS_REFUSAL_UNAUTHORIZED, GRPC_UNAUTHENTICATED, "unauthorized")
    t.row(UsersRefusal.USERS_REFUSAL_FORBIDDEN, GRPC_PERMISSION_DENIED, "forbidden")
    t.row(UsersRefusal.USERS_REFUSAL_INVALID_REQUEST, GRPC_INVALID_ARGUMENT, "invalid_request")
    t.row(UsersRefusal.USERS_REFUSAL_NAME_TAKEN, GRPC_ALREADY_EXISTS, "name_taken")
    t.row(UsersRefusal.USERS_REFUSAL_UNKNOWN_USER, GRPC_NOT_FOUND, "unknown_user")
    t.row(UsersRefusal.USERS_REFUSAL_LAST_ENABLED, GRPC_FAILED_PRECONDITION, "last_enabled")
    t.row(UsersRefusal.USERS_REFUSAL_OWN_PASSWORD, GRPC_FAILED_PRECONDITION, "own_password")
    t.row(UsersRefusal.USERS_REFUSAL_STORE_FAILED, GRPC_INTERNAL, "store_failed")
    t.row(UsersRefusal.USERS_REFUSAL_AUDIT_UNAVAILABLE, GRPC_UNAVAILABLE, "audit_unavailable")
    return t^


def _check_users() raises:
    _check(SVC_USERS, "USERS_REFUSAL_", _table_users(), _walk_users())


def _walk_api_tokens() -> Walk:
    var walk = Walk()
    for n in range(0, WALK_LIMIT):
        walk.see(n, ApiTokensRefusal(n).json_name(), "API_TOKENS_REFUSAL_")
    return walk^


def _table_api_tokens() -> Table:
    var t = Table()
    t.row(ApiTokensRefusal.API_TOKENS_REFUSAL_UNSPECIFIED, GRPC_INTERNAL, "unspecified")
    t.row(ApiTokensRefusal.API_TOKENS_REFUSAL_UNAUTHORIZED, GRPC_UNAUTHENTICATED, "unauthorized")
    t.row(ApiTokensRefusal.API_TOKENS_REFUSAL_FORBIDDEN, GRPC_PERMISSION_DENIED, "forbidden")
    t.row(ApiTokensRefusal.API_TOKENS_REFUSAL_INVALID_REQUEST, GRPC_INVALID_ARGUMENT, "invalid_request")
    t.row(ApiTokensRefusal.API_TOKENS_REFUSAL_NAME_TAKEN, GRPC_ALREADY_EXISTS, "name_taken")
    t.row(ApiTokensRefusal.API_TOKENS_REFUSAL_UNKNOWN_TOKEN, GRPC_NOT_FOUND, "unknown_token")
    t.row(ApiTokensRefusal.API_TOKENS_REFUSAL_STORE_FAILED, GRPC_INTERNAL, "store_failed")
    t.row(ApiTokensRefusal.API_TOKENS_REFUSAL_AUDIT_UNAVAILABLE, GRPC_UNAVAILABLE, "audit_unavailable")
    t.row(ApiTokensRefusal.API_TOKENS_REFUSAL_UNKNOWN_OWNER, GRPC_FAILED_PRECONDITION, "unknown_owner")
    return t^


def _check_api_tokens() raises:
    _check(SVC_API_TOKENS, "API_TOKENS_REFUSAL_", _table_api_tokens(), _walk_api_tokens())


def _walk_ssh() -> Walk:
    var walk = Walk()
    for n in range(0, WALK_LIMIT):
        walk.see(n, SshRefusal(n).json_name(), "SSH_REFUSAL_")
    return walk^


def _table_ssh() -> Table:
    var t = Table()
    t.row(SshRefusal.SSH_REFUSAL_UNSPECIFIED, GRPC_INTERNAL, "unspecified")
    t.row(SshRefusal.SSH_REFUSAL_UNAUTHORIZED, GRPC_UNAUTHENTICATED, "unauthorized")
    t.row(SshRefusal.SSH_REFUSAL_FORBIDDEN, GRPC_PERMISSION_DENIED, "forbidden")
    t.row(SshRefusal.SSH_REFUSAL_NOT_PERMITTED, GRPC_PERMISSION_DENIED, "not_permitted")
    t.row(SshRefusal.SSH_REFUSAL_INVALID_REQUEST, GRPC_INVALID_ARGUMENT, "invalid_request")
    t.row(SshRefusal.SSH_REFUSAL_BAD_REASON, GRPC_INVALID_ARGUMENT, "bad_reason")
    t.row(SshRefusal.SSH_REFUSAL_BAD_KEY, GRPC_INVALID_ARGUMENT, "bad_key")
    t.row(SshRefusal.SSH_REFUSAL_UNKNOWN_HOST, GRPC_NOT_FOUND, "unknown_host")
    t.row(SshRefusal.SSH_REFUSAL_NOT_CONFIGURED, GRPC_FAILED_PRECONDITION, "not_configured")
    t.row(SshRefusal.SSH_REFUSAL_HOST_NOT_LIVE, GRPC_FAILED_PRECONDITION, "host_not_live")
    t.row(SshRefusal.SSH_REFUSAL_NO_ADDRESS, GRPC_FAILED_PRECONDITION, "no_address")
    t.row(SshRefusal.SSH_REFUSAL_BAD_SERIAL, GRPC_FAILED_PRECONDITION, "bad_serial")
    t.row(SshRefusal.SSH_REFUSAL_UNKNOWN_CERT, GRPC_NOT_FOUND, "unknown_cert")
    t.row(SshRefusal.SSH_REFUSAL_TOO_MANY_TUNNELS, GRPC_RESOURCE_EXHAUSTED, "too_many_tunnels")
    t.row(SshRefusal.SSH_REFUSAL_DRAINING, GRPC_UNAVAILABLE, "draining")
    t.row(SshRefusal.SSH_REFUSAL_DIAL_FAILED, GRPC_UNAVAILABLE, "dial_failed")
    t.row(SshRefusal.SSH_REFUSAL_STORE_FAILED, GRPC_INTERNAL, "store_failed")
    t.row(SshRefusal.SSH_REFUSAL_AUDIT_UNAVAILABLE, GRPC_UNAVAILABLE, "audit_unavailable")
    t.row(SshRefusal.SSH_REFUSAL_NOT_REPORTED, GRPC_FAILED_PRECONDITION, "not_reported")
    return t^


def _check_ssh() raises:
    _check(SVC_SSH, "SSH_REFUSAL_", _table_ssh(), _walk_ssh())


def _walk_console() -> Walk:
    var walk = Walk()
    for n in range(0, WALK_LIMIT):
        walk.see(n, ConsoleRefusal(n).json_name(), "CONSOLE_REFUSAL_")
    return walk^


def _table_console() -> Table:
    var t = Table()
    t.row(ConsoleRefusal.CONSOLE_REFUSAL_UNSPECIFIED, GRPC_INTERNAL, "unspecified")
    t.row(ConsoleRefusal.CONSOLE_REFUSAL_UNAUTHORIZED, GRPC_UNAUTHENTICATED, "unauthorized")
    t.row(ConsoleRefusal.CONSOLE_REFUSAL_FORBIDDEN, GRPC_PERMISSION_DENIED, "forbidden")
    t.row(ConsoleRefusal.CONSOLE_REFUSAL_INVALID_REQUEST, GRPC_INVALID_ARGUMENT, "invalid_request")
    t.row(ConsoleRefusal.CONSOLE_REFUSAL_REASON_REQUIRED, GRPC_INVALID_ARGUMENT, "reason_required")
    t.row(ConsoleRefusal.CONSOLE_REFUSAL_REASON_TOO_LONG, GRPC_INVALID_ARGUMENT, "reason_too_long")
    t.row(ConsoleRefusal.CONSOLE_REFUSAL_NO_CONSOLE_ACCESS, GRPC_PERMISSION_DENIED, "no_console_access")
    t.row(ConsoleRefusal.CONSOLE_REFUSAL_POWER_NOT_PERMITTED, GRPC_PERMISSION_DENIED, "power_not_permitted")
    t.row(ConsoleRefusal.CONSOLE_REFUSAL_HOST_NOT_FOUND, GRPC_NOT_FOUND, "host_not_found")
    t.row(ConsoleRefusal.CONSOLE_REFUSAL_NO_ADDRESS, GRPC_FAILED_PRECONDITION, "no_address")
    t.row(ConsoleRefusal.CONSOLE_REFUSAL_NO_BMC_MAC, GRPC_FAILED_PRECONDITION, "no_bmc_mac")
    t.row(ConsoleRefusal.CONSOLE_REFUSAL_AMBIGUOUS_RECORD, GRPC_FAILED_PRECONDITION, "ambiguous_record")
    t.row(ConsoleRefusal.CONSOLE_REFUSAL_ADDRESS_MISMATCH, GRPC_FAILED_PRECONDITION, "address_mismatch")
    t.row(ConsoleRefusal.CONSOLE_REFUSAL_CONSOLE_BUSY, GRPC_ALREADY_EXISTS, "console_busy")
    t.row(ConsoleRefusal.CONSOLE_REFUSAL_TOO_MANY_SESSIONS, GRPC_RESOURCE_EXHAUSTED, "too_many_sessions")
    t.row(ConsoleRefusal.CONSOLE_REFUSAL_DEVICE_UNREACHABLE, GRPC_UNAVAILABLE, "device_unreachable")
    t.row(ConsoleRefusal.CONSOLE_REFUSAL_BMC_BUSY, GRPC_UNAVAILABLE, "bmc_busy")
    t.row(ConsoleRefusal.CONSOLE_REFUSAL_BMC_AUTH_FAILED, GRPC_FAILED_PRECONDITION, "bmc_auth_failed")
    t.row(ConsoleRefusal.CONSOLE_REFUSAL_NO_SESSION, GRPC_NOT_FOUND, "no_session")
    t.row(ConsoleRefusal.CONSOLE_REFUSAL_AUDIT_UNAVAILABLE, GRPC_UNAVAILABLE, "audit_unavailable")
    t.row(ConsoleRefusal.CONSOLE_REFUSAL_BMC_FAILED, GRPC_UNAVAILABLE, "bmc_failed")
    t.row(ConsoleRefusal.CONSOLE_REFUSAL_STORE_FAILED, GRPC_INTERNAL, "store_failed")
    t.row(ConsoleRefusal.CONSOLE_REFUSAL_BMC_SOL_BUSY, GRPC_UNAVAILABLE, "bmc_sol_busy")
    return t^


def _check_console() raises:
    _check(SVC_CONSOLE, "CONSOLE_REFUSAL_", _table_console(), _walk_console())


def _walk_xcode() -> Walk:
    var walk = Walk()
    for n in range(0, WALK_LIMIT):
        walk.see(n, XcodeRefusal(n).json_name(), "XCODE_REFUSAL_")
    return walk^


def _table_xcode() -> Table:
    var t = Table()
    t.row(XcodeRefusal.XCODE_REFUSAL_UNSPECIFIED, GRPC_INTERNAL, "unspecified")
    t.row(XcodeRefusal.XCODE_REFUSAL_UNAUTHORIZED, GRPC_UNAUTHENTICATED, "unauthorized")
    t.row(XcodeRefusal.XCODE_REFUSAL_FORBIDDEN, GRPC_PERMISSION_DENIED, "forbidden")
    t.row(XcodeRefusal.XCODE_REFUSAL_INVALID_REQUEST, GRPC_INVALID_ARGUMENT, "invalid_request")
    t.row(XcodeRefusal.XCODE_REFUSAL_NO_STORE, GRPC_FAILED_PRECONDITION, "no_store")
    t.row(XcodeRefusal.XCODE_REFUSAL_UNKNOWN_ARCHIVE, GRPC_NOT_FOUND, "unknown_archive")
    t.row(XcodeRefusal.XCODE_REFUSAL_STORE_FAILED, GRPC_INTERNAL, "store_failed")
    t.row(XcodeRefusal.XCODE_REFUSAL_AUDIT_UNAVAILABLE, GRPC_UNAVAILABLE, "audit_unavailable")
    t.row(XcodeRefusal.XCODE_REFUSAL_PARTIAL_LOCKED, GRPC_FAILED_PRECONDITION, "partial_locked")
    return t^


def _check_xcode() raises:
    _check(SVC_XCODE, "XCODE_REFUSAL_", _table_xcode(), _walk_xcode())


def _walk_maintenance() -> Walk:
    var walk = Walk()
    for n in range(0, WALK_LIMIT):
        walk.see(n, MaintenanceRefusal(n).json_name(), "MAINTENANCE_REFUSAL_")
    return walk^


def _table_maintenance() -> Table:
    var t = Table()
    t.row(MaintenanceRefusal.MAINTENANCE_REFUSAL_UNSPECIFIED, GRPC_INTERNAL, "unspecified")
    t.row(MaintenanceRefusal.MAINTENANCE_REFUSAL_UNAUTHORIZED, GRPC_UNAUTHENTICATED, "unauthorized")
    t.row(MaintenanceRefusal.MAINTENANCE_REFUSAL_FORBIDDEN, GRPC_PERMISSION_DENIED, "forbidden")
    t.row(MaintenanceRefusal.MAINTENANCE_REFUSAL_INVALID_REQUEST, GRPC_INVALID_ARGUMENT, "invalid_request")
    t.row(MaintenanceRefusal.MAINTENANCE_REFUSAL_UNKNOWN_GROUP, GRPC_NOT_FOUND, "unknown_group")
    t.row(MaintenanceRefusal.MAINTENANCE_REFUSAL_UNKNOWN_HOST, GRPC_NOT_FOUND, "unknown_host")
    t.row(MaintenanceRefusal.MAINTENANCE_REFUSAL_UNKNOWN_RUN, GRPC_NOT_FOUND, "unknown_run")
    t.row(MaintenanceRefusal.MAINTENANCE_REFUSAL_NOTHING_DUE, GRPC_FAILED_PRECONDITION, "nothing_due")
    t.row(MaintenanceRefusal.MAINTENANCE_REFUSAL_WINDOW_ENDED, GRPC_FAILED_PRECONDITION, "window_ended")
    t.row(MaintenanceRefusal.MAINTENANCE_REFUSAL_LAST_HOST, GRPC_FAILED_PRECONDITION, "last_host")
    t.row(MaintenanceRefusal.MAINTENANCE_REFUSAL_HOST_IN_MAINTENANCE, GRPC_FAILED_PRECONDITION, "host_in_maintenance")
    t.row(MaintenanceRefusal.MAINTENANCE_REFUSAL_RUN_ENDED, GRPC_FAILED_PRECONDITION, "run_ended")
    t.row(MaintenanceRefusal.MAINTENANCE_REFUSAL_NOT_IN_RUN, GRPC_NOT_FOUND, "not_in_run")
    t.row(MaintenanceRefusal.MAINTENANCE_REFUSAL_NOT_HALTED, GRPC_FAILED_PRECONDITION, "not_halted")
    t.row(MaintenanceRefusal.MAINTENANCE_REFUSAL_STORE_FAILED, GRPC_INTERNAL, "store_failed")
    t.row(MaintenanceRefusal.MAINTENANCE_REFUSAL_AUDIT_UNAVAILABLE, GRPC_UNAVAILABLE, "audit_unavailable")
    t.row(MaintenanceRefusal.MAINTENANCE_REFUSAL_NOTES_REQUIRED, GRPC_INVALID_ARGUMENT, "notes_required")
    t.row(MaintenanceRefusal.MAINTENANCE_REFUSAL_REPAIR_RUN, GRPC_FAILED_PRECONDITION, "repair_run")
    return t^


def _check_maintenance() raises:
    _check(SVC_MAINTENANCE, "MAINTENANCE_REFUSAL_", _table_maintenance(), _walk_maintenance())


def _walk_alerts() -> Walk:
    var walk = Walk()
    for n in range(0, WALK_LIMIT):
        walk.see(n, AlertsRefusal(n).json_name(), "ALERTS_REFUSAL_")
    return walk^


def _table_alerts() -> Table:
    var t = Table()
    t.row(AlertsRefusal.ALERTS_REFUSAL_UNSPECIFIED, GRPC_INTERNAL, "unspecified")
    t.row(AlertsRefusal.ALERTS_REFUSAL_UNAUTHORIZED, GRPC_UNAUTHENTICATED, "unauthorized")
    t.row(AlertsRefusal.ALERTS_REFUSAL_FORBIDDEN, GRPC_PERMISSION_DENIED, "forbidden")
    t.row(AlertsRefusal.ALERTS_REFUSAL_STORE_FAILED, GRPC_INTERNAL, "store_failed")
    t.row(AlertsRefusal.ALERTS_REFUSAL_NOTES_REQUIRED, GRPC_INVALID_ARGUMENT, "notes_required")
    t.row(AlertsRefusal.ALERTS_REFUSAL_INVALID_REQUEST, GRPC_INVALID_ARGUMENT, "invalid_request")
    t.row(AlertsRefusal.ALERTS_REFUSAL_UNKNOWN_ALERT, GRPC_NOT_FOUND, "unknown_alert")
    t.row(AlertsRefusal.ALERTS_REFUSAL_UNKNOWN_HOST, GRPC_NOT_FOUND, "unknown_host")
    t.row(AlertsRefusal.ALERTS_REFUSAL_AUDIT_UNAVAILABLE, GRPC_UNAVAILABLE, "audit_unavailable")
    return t^


def _check_alerts() raises:
    _check(SVC_ALERTS, "ALERTS_REFUSAL_", _table_alerts(), _walk_alerts())


def _walk_layout() -> Walk:
    var walk = Walk()
    for n in range(0, WALK_LIMIT):
        walk.see(n, LayoutRefusal(n).json_name(), "LAYOUT_REFUSAL_")
    return walk^


def _table_layout() -> Table:
    var t = Table()
    t.row(LayoutRefusal.LAYOUT_REFUSAL_UNSPECIFIED, GRPC_INTERNAL, "unspecified")
    t.row(LayoutRefusal.LAYOUT_REFUSAL_UNAUTHORIZED, GRPC_UNAUTHENTICATED, "unauthorized")
    t.row(LayoutRefusal.LAYOUT_REFUSAL_FORBIDDEN, GRPC_PERMISSION_DENIED, "forbidden")
    t.row(LayoutRefusal.LAYOUT_REFUSAL_INVALID_REQUEST, GRPC_INVALID_ARGUMENT, "invalid_request")
    t.row(LayoutRefusal.LAYOUT_REFUSAL_STORE_FAILED, GRPC_INTERNAL, "store_failed")
    t.row(LayoutRefusal.LAYOUT_REFUSAL_AUDIT_UNAVAILABLE, GRPC_UNAVAILABLE, "audit_unavailable")
    t.row(LayoutRefusal.LAYOUT_REFUSAL_UNKNOWN_ROW, GRPC_NOT_FOUND, "unknown_row")
    t.row(LayoutRefusal.LAYOUT_REFUSAL_UNKNOWN_RACK, GRPC_NOT_FOUND, "unknown_rack")
    t.row(LayoutRefusal.LAYOUT_REFUSAL_UNKNOWN_PLACEMENT, GRPC_NOT_FOUND, "unknown_placement")
    t.row(LayoutRefusal.LAYOUT_REFUSAL_NAME_TAKEN, GRPC_ALREADY_EXISTS, "name_taken")
    t.row(LayoutRefusal.LAYOUT_REFUSAL_IN_USE, GRPC_FAILED_PRECONDITION, "in_use")
    t.row(LayoutRefusal.LAYOUT_REFUSAL_OVERLAP, GRPC_FAILED_PRECONDITION, "overlap")
    t.row(LayoutRefusal.LAYOUT_REFUSAL_OUT_OF_RACK, GRPC_FAILED_PRECONDITION, "out_of_rack")
    t.row(LayoutRefusal.LAYOUT_REFUSAL_CAPACITY, GRPC_FAILED_PRECONDITION, "capacity")
    t.row(LayoutRefusal.LAYOUT_REFUSAL_UNKNOWN_DEVICE, GRPC_NOT_FOUND, "unknown_device")
    t.row(LayoutRefusal.LAYOUT_REFUSAL_UNKNOWN_SLED, GRPC_NOT_FOUND, "unknown_sled")
    return t^


def _check_layout() raises:
    _check(SVC_LAYOUT, "LAYOUT_REFUSAL_", _table_layout(), _walk_layout())


def _walk_coordinator() -> Walk:
    var walk = Walk()
    for n in range(0, WALK_LIMIT):
        walk.see(n, CoordinatorRefusal(n).json_name(), "COORDINATOR_REFUSAL_")
    return walk^


def _table_coordinator() -> Table:
    var t = Table()
    t.row(CoordinatorRefusal.COORDINATOR_REFUSAL_UNSPECIFIED, GRPC_INTERNAL, "unspecified")
    t.row(CoordinatorRefusal.COORDINATOR_REFUSAL_FORBIDDEN, GRPC_PERMISSION_DENIED, "forbidden")
    t.row(CoordinatorRefusal.COORDINATOR_REFUSAL_INVALID_HEARTBEAT, GRPC_INVALID_ARGUMENT, "invalid_heartbeat")
    t.row(CoordinatorRefusal.COORDINATOR_REFUSAL_PENDING_FULL, GRPC_RESOURCE_EXHAUSTED, "pending_full")
    t.row(CoordinatorRefusal.COORDINATOR_REFUSAL_KEY_NOT_P256, GRPC_INVALID_ARGUMENT, "key_not_p256")
    t.row(CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_CSR, GRPC_INVALID_ARGUMENT, "bad_csr")
    t.row(CoordinatorRefusal.COORDINATOR_REFUSAL_DENIED, GRPC_PERMISSION_DENIED, "denied")
    t.row(CoordinatorRefusal.COORDINATOR_REFUSAL_UNKNOWN_REQUEST, GRPC_NOT_FOUND, "unknown_request")
    t.row(CoordinatorRefusal.COORDINATOR_REFUSAL_BAD_SIGNATURE, GRPC_UNAUTHENTICATED, "bad_signature")
    t.row(CoordinatorRefusal.COORDINATOR_REFUSAL_RENEWAL_NOT_ALLOWED, GRPC_FAILED_PRECONDITION, "renewal_not_allowed")
    return t^


def _check_coordinator() raises:
    _check(SVC_AGENT, "COORDINATOR_REFUSAL_", _table_coordinator(), _walk_coordinator())

# Catches: a code that drifts from the proto comment (a store failure told as a client error), a token with a prefix or a detail left on it, or a new enum value nobody mapped.
def test_every_refusal_value_has_the_code_and_token_its_proto_comment_names() raises:
    """Proves: each value of HostsRefusal, ReleasesRefusal, ServicesRefusal, EnrollmentRefusal, AuditRefusal, HardwareRefusal, RolloutsRefusal, RepositoriesRefusal, HostGroupsRefusal, UsersRefusal and ApiTokensRefusal answers the code its proto comment names and its name less the prefix, in lower case, as the whole message; UNSPECIFIED is INTERNAL; a value the enum gains that the table lacks fails."""
    _check_hosts()
    _check_releases()
    _check_services()
    _check_enrollment()
    _check_audit()
    _check_hardware()
    _check_rollouts()
    _check_repositories()
    _check_host_groups()
    _check_users()
    _check_api_tokens()


# Catches: a SshRefusal value mapped to another code than its proto comment names, a token that differs from the value name, or a value the enum has and the table lacks.
def test_every_ssh_refusal_value_has_the_code_and_token_its_proto_comment_names() raises:
    """Proves: each value of SshRefusal answers the code its proto comment names and its name less its prefix, in lower case, as the whole message, and the table names every value once, in number order."""
    _check_ssh()


# Catches: a ConsoleRefusal value mapped to another code than its proto comment names, a token that differs from the value name, or a value the enum has and the table lacks.
def test_every_console_refusal_has_the_code_and_token_its_proto_comment_names() raises:
    """Proves: each value of ConsoleRefusal answers the code its proto comment names and its name less its prefix, in lower case, as the whole message, and the table names every value once, in number order."""
    _check_console()


# Catches: a XcodeRefusal value mapped to another code than its proto comment names, a token that differs from the value name, or a value the enum has and the table lacks.
def test_every_xcode_refusal_has_the_code_and_token_its_proto_comment_names() raises:
    """Proves: each value of XcodeRefusal answers the code its proto comment names and its name less its prefix, in lower case, as the whole message, and the table names every value once, in number order."""
    _check_xcode()


# Catches: a MaintenanceRefusal value mapped to another code than its proto comment names, a token that differs from the value name, or a value the enum has and the table lacks.
def test_every_maintenance_refusal_has_the_code_and_token_its_proto_comment_names() raises:
    """Proves: each value of MaintenanceRefusal answers the code its proto comment names and its name less its prefix, in lower case, as the whole message, and the table names every value once, in number order."""
    _check_maintenance()


# Catches: a AlertsRefusal value mapped to another code than its proto comment names, a token that differs from the value name, or a value the enum has and the table lacks.
def test_every_alerts_refusal_value_has_the_code_and_token_its_proto_comment_names() raises:
    """Proves: each value of AlertsRefusal answers the code its proto comment names and its name less its prefix, in lower case, as the whole message, and the table names every value once, in number order."""
    _check_alerts()


# Catches: a LayoutRefusal value mapped to another code than its proto comment names, a token that differs from the value name, or a value the enum has and the table lacks.
def test_every_layout_refusal_value_has_the_code_and_token_its_proto_comment_names() raises:
    """Proves: each value of LayoutRefusal answers the code its proto comment names and its name less its prefix, in lower case, as the whole message, and the table names every value once, in number order."""
    _check_layout()


# Catches: a CoordinatorRefusal value mapped to another code than its proto comment names, a token that differs from the value name, or a value the enum has and the table lacks.
def test_every_coordinator_refusal_value_has_the_code_and_token_its_proto_comment_names() raises:
    """Proves: each value of CoordinatorRefusal answers the code its proto comment names and its name less its prefix, in lower case, as the whole message, and the table names every value once, in number order."""
    _check_coordinator()


# Catches: a status built from a token that adds to it (a prefix, a detail) or changes its code.
def test_a_token_status_carries_the_code_and_exactly_the_token() raises:
    """Proves: the status of a refusal made from a code and a token alone (what the router writes for `keys_unavailable`) has that code and that token as its whole message."""
    var refused = Refusal(GRPC_UNAVAILABLE, "keys_unavailable").status()
    assert_equal(refused.code, GRPC_UNAVAILABLE)
    assert_equal(refused.message, "keys_unavailable")
    assert_equal(refused, GrpcStatus(GRPC_UNAVAILABLE, "keys_unavailable"))
    assert_equal(refusal_status(SVC_RELEASES, ReleasesRefusal.RELEASES_REFUSAL_KEYS_UNAVAILABLE), refused)
    assert_equal(String(refused), "grpc-status 14: keys_unavailable")



# Catches: an unknown number that answers a refusal of another enum, or an empty status that a caller reads as success.
def test_an_unknown_number_is_internal_unspecified() raises:
    """Proves: a number no table of the service holds (past the last value, or negative) is INTERNAL `unspecified` for every service, as is the zero value itself."""
    var services = List[Int]()
    services.append(SVC_HOSTS)
    services.append(SVC_RELEASES)
    services.append(SVC_SERVICES)
    services.append(SVC_ENROLLMENT)
    services.append(SVC_AUDIT)
    services.append(SVC_HARDWARE)
    services.append(SVC_ROLLOUTS)
    services.append(SVC_REPOSITORIES)
    services.append(SVC_HOST_GROUPS)
    services.append(SVC_USERS)
    services.append(SVC_API_TOKENS)
    services.append(SVC_SSH)
    services.append(SVC_CONSOLE)
    services.append(SVC_XCODE)
    services.append(SVC_MAINTENANCE)
    services.append(SVC_ALERTS)
    services.append(SVC_LAYOUT)
    services.append(SVC_AGENT)
    for i in range(len(services)):
        var service = services[i]
        var unknown = Refusal.unspecified()
        assert_equal(refusal_of(service, 999), unknown)
        assert_equal(refusal_of(service, -1), unknown)
        assert_equal(refusal_of(service, WALK_LIMIT), unknown)
        assert_equal(refusal_of(service, 0), unknown)
        assert_equal(refusal_status(service, 999), GrpcStatus(GRPC_INTERNAL, "unspecified"))
        assert_equal(refusal_status(service, -1), GrpcStatus(GRPC_INTERNAL, "unspecified"))
    assert_equal(refusal_of(SVC_AUDIT, 5), Refusal.unspecified())
    assert_equal(refusal_of(SVC_HARDWARE, 5), Refusal.unspecified())
    assert_equal(refusal_of(SVC_AGENT, 10), Refusal.unspecified())


# Catches: an enum whose value 1 or 2 is mapped to another code, so a refused credential is told as another failure.
def test_every_operator_enum_names_unauthorized_and_forbidden_at_1_and_2() raises:
    """Proves: value 1 of every operator enum is UNAUTHENTICATED `unauthorized` and value 2 is PERMISSION_DENIED `forbidden`, the numbering the credential check relies on to turn a denial into any service's refusal."""
    var services = List[Int]()
    services.append(SVC_HOSTS)
    services.append(SVC_RELEASES)
    services.append(SVC_SERVICES)
    services.append(SVC_ENROLLMENT)
    services.append(SVC_AUDIT)
    services.append(SVC_HARDWARE)
    services.append(SVC_ROLLOUTS)
    services.append(SVC_REPOSITORIES)
    services.append(SVC_HOST_GROUPS)
    services.append(SVC_USERS)
    services.append(SVC_API_TOKENS)
    services.append(SVC_SSH)
    services.append(SVC_CONSOLE)
    services.append(SVC_XCODE)
    services.append(SVC_MAINTENANCE)
    services.append(SVC_ALERTS)
    services.append(SVC_LAYOUT)
    for i in range(len(services)):
        assert_equal(refusal_of(services[i], 1), Refusal(GRPC_UNAUTHENTICATED, "unauthorized"))
        assert_equal(refusal_of(services[i], 2), Refusal(GRPC_PERMISSION_DENIED, "forbidden"))
    assert_equal(refusal_of(SVC_AGENT, 1), Refusal(GRPC_PERMISSION_DENIED, "forbidden"))


# Catches: two services sharing one constant, so one enum's table answers for another's.
def test_the_service_constants_are_distinct() raises:
    """Proves: the 17 operator services and the agent have 18 distinct service constants, and the same number answers differently in the tables that differ (value 4 is `unknown_service` for Hosts, `store_failed` for Audit)."""
    var services = List[Int]()
    services.append(SVC_HOSTS)
    services.append(SVC_RELEASES)
    services.append(SVC_SERVICES)
    services.append(SVC_ENROLLMENT)
    services.append(SVC_AUDIT)
    services.append(SVC_HARDWARE)
    services.append(SVC_ROLLOUTS)
    services.append(SVC_REPOSITORIES)
    services.append(SVC_HOST_GROUPS)
    services.append(SVC_USERS)
    services.append(SVC_API_TOKENS)
    services.append(SVC_SSH)
    services.append(SVC_CONSOLE)
    services.append(SVC_XCODE)
    services.append(SVC_MAINTENANCE)
    services.append(SVC_ALERTS)
    services.append(SVC_LAYOUT)
    services.append(SVC_AGENT)
    assert_equal(len(services), 18)
    for i in range(len(services)):
        for j in range(i + 1, len(services)):
            assert_true(services[i] != services[j], String("service constants ", i, " and ", j, " are equal"))
    assert_equal(refusal_of(SVC_HOSTS, 4), Refusal(GRPC_NOT_FOUND, "unknown_service"))
    assert_equal(refusal_of(SVC_AUDIT, 4), Refusal(GRPC_INTERNAL, "store_failed"))
    assert_equal(refusal_of(SVC_RELEASES, 6), Refusal(GRPC_ABORTED, "generation_conflict"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
