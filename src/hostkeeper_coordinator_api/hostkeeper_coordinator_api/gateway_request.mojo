# =============================================================================
# gateway_request.mojo -- the request half of the gateway: the limit on a body, the null step of `Releases.SetDesired`, and the JSON
# a method's request is read from.
# =============================================================================
#
# The port of `operator_limit` (http.rs), `without_null_targets` and `to_message` (gateway.rs) of crates/hostkeeper-coordinator.
#
#   operator_limit(index)         the bytes the body of a method may have: 4096, 262144 for `Releases.SetDesired` and `Repositories.Put`,
#                                 65536 for `HostGroups.Put` (`Ssh.Tunnel`'s 16448 is a stream, not in the table). The pipeline reads a
#                                 body of exactly the limit and refuses one byte more.
#   without_null_targets(json)    the body of `SetDesired` less the platforms of `targets` whose value is `null` (`"linux-arm64": null`
#                                 means the same as leaving the key out). A body that is no JSON, no object, has no `targets`, has one that
#                                 is no object, or has none that is `null`, comes back as it was given. A `targets` that is empty, or
#                                 empty once its nulls are dropped, is INVALID_ARGUMENT `target_invalid`. A repeated member is read as
#                                 serde_json reads it, the last one wins; a rewritten body has no repeated member at its top level or in
#                                 `targets` (a repeated member deeper down stays as it was given).
#   request_message(index, json)  the protobuf bytes of the request of method `index`, read from its proto3 JSON by komira's strict decoder:
#                                 a field by its JSON name or its proto name, an enum by its name or its number, `null` for a field leaves it
#                                 unset. Text that is not UTF-8, is not one JSON document, names a field or an enum value the message
#                                 lacks (nested ones too), sets two arms of a oneof, or has a value of the wrong type is INVALID_ARGUMENT
#                                 `invalid_request`, and nothing is said of why.
#
# What differs from the Rust (gateway.md 3.1): komira refuses a document that states one field in both spellings (`nodeId` and `node_id`)
# where prost-reflect takes the last, and a document nested deeper than 128 levels is refused by the parser before the message is read; both
# answer `invalid_request` for any client that writes canonical JSON. There is no descriptor pool: the decoding is one typed
# `decode_json[Request]` for each method, in the order of the table of gateway_methods.
# =============================================================================

from json import JSON_NULL, JsonValue, parse_json_value
from proto_codec import decode_json, encode_proto

from hostkeeper_proto.accounts import (
    CreateApiTokenRequest, CreateUserRequest, DeleteUserRequest, DisableUserRequest, EnableUserRequest,
    ListApiTokensRequest, ListUsersRequest, ResetPasswordRequest, RevokeApiTokenRequest,
)
from hostkeeper_proto.alert_notes import AcknowledgeAlertRequest, RebaselineHostRequest
from hostkeeper_proto.console import (
    CloseConsoleRequest, ConsolePowerRequest, ListConsoleSessionsRequest, OpenConsoleRequest, ProbeConsoleRequest,
    SetBootDeviceRequest,
)
from hostkeeper_proto.enrollment import (
    AddRecordRequest, ApproveRequest, ListPendingRequest, ListRecordsRequest, OpenRecordRequest, RejectRequest,
    RemoveRecordRequest, UpdateRecordRequest,
)
from hostkeeper_proto.hardware import HardwareLogRequest
from hostkeeper_proto.hostgroups import (
    GetHostGroupRequest, ListHostGroupsRequest, MoveHostRequest, PutHostGroupRequest, RemoveHostGroupRequest,
)
from hostkeeper_proto.hosts_orders import ClearRecordRequest, RetryRequest
from hostkeeper_proto.layout import (
    AddLayoutRowRequest, GetLayoutRequest, PlaceLayoutRequest, PutLayoutDeviceRequest, PutLayoutNameRequest,
    PutLayoutRackRequest, PutLayoutSledRequest, RemoveLayoutDeviceRequest, RemoveLayoutRackRequest,
    RemoveLayoutRowRequest, RemoveLayoutSledRequest, UnplaceLayoutRequest,
)
from hostkeeper_proto.mdm import (
    ConfirmEnrollmentRequest, CreatePushRequestRequest, GetAbmPublicKeyRequest, ListDevicesRequest,
    ListEnrollmentRequestsRequest, ListSecretsRequest, ListSettingsRequest, MdmStatusRequest, PutAbmTokenRequest,
    PutNameRequest, PutPushCertificateRequest, PutPushReplyRequest, PutSecretRequest, PutSettingRequest,
    VerifyRequest,
)
from hostkeeper_proto.operator import (
    AbortRequest, AssignRequest, ClearHaltRequest, ConvergeRequest, ExcludeRequest, ForceRequest, GetHostRequest,
    GetReleaseRequest, HaltRequest, HoldRequest, IncludeRequest, ListAlertsRequest, ListAuditRequest,
    ListHostsRequest, ListServicesRequest, MarkBadRequest, RetireRequest, SetDesiredRequest, SetLabelsRequest,
    SetMinVersionRequest, StatusRequest, UnassignRequest, UnholdRequest, UnmarkBadRequest, WaitConvergedRequest,
)
from hostkeeper_proto.operator_maintenance import (
    CancelMaintenanceRunRequest, GetMaintenanceRunRequest, ListMaintenanceRunsRequest, PutBackMaintenanceHostRequest,
    RetryMaintenanceHostRequest, ScheduleMaintenanceRequest,
)
from hostkeeper_proto.repositories import (
    AddRepositoryRequest, DiscoverRepositoryRequest, GetRepositoryRequest, ListRepositoriesRequest,
    PutRepositoryRequest, RemoveRepositoryRequest,
)
from hostkeeper_proto.rollouts import AdvanceRequest, PauseRequest, ResumeRequest
from hostkeeper_proto.services_repository import (
    ListTrustedPublishersRequest, PutServiceRequest, PutTrustedPublisherRequest, RemoveServiceRequest,
    RemoveTrustedPublisherRequest, SetRepositoryRequest,
)
from hostkeeper_proto.ssh import HostKeysRequest, PinHostKeysRequest, RevokeRequest, SignUserCertRequest
from hostkeeper_proto.xcode import ListXcodeRequest, RemoveXcodeRequest

from hostkeeper_proto.operator import ReleasesRefusal

from hostkeeper_coordinator_api.gateway_methods import method_at, method_count
from hostkeeper_coordinator_api.grpc_status import GRPC_INTERNAL, GRPC_INVALID_ARGUMENT, GrpcStatus
from hostkeeper_coordinator_api.limits import MAX_HOST_GROUPS_PUT_BYTES, MAX_OPERATOR_BYTES, MAX_SET_DESIRED_BYTES
from hostkeeper_coordinator_api.refusals import SVC_RELEASES, refusal_status

comptime INVALID_REQUEST: String = "invalid_request"
"""The message of the refusal of a request the gateway cannot read."""
comptime _TARGETS: String = "targets"
"""The member of the body of `SetDesired` that the null step reads."""


def operator_limit(index: Int) -> Int:
    """The most bytes the body of the method at `index` may have."""
    var method = method_at(index)
    if method.service == "Releases" and method.name == "SetDesired":
        return MAX_SET_DESIRED_BYTES
    if method.service == "Repositories" and method.name == "Put":
        return MAX_SET_DESIRED_BYTES
    if method.service == "HostGroups" and method.name == "Put":
        return MAX_HOST_GROUPS_PUT_BYTES
    return MAX_OPERATOR_BYTES


def _last_wins(members: JsonValue) raises -> JsonValue:
    """`members` with each repeated key kept once, at the place of its last member and with that member's value."""
    var last = Dict[String, Int]()
    for i in range(members.num_members()):
        last[members.key_at(i)] = i
    var out = JsonValue.empty_object()
    for i in range(members.num_members()):
        var key = members.key_at(i)
        if last[key] == i:
            out.set_member(key^, members.value_at(i))
    return out^


def _kept(targets: JsonValue) raises -> JsonValue:
    """The members of `targets` whose value is not `null`."""
    var out = JsonValue.empty_object()
    for i in range(targets.num_members()):
        if targets.value_kind(i) != JSON_NULL:
            out.set_member(targets.key_at(i), targets.value_at(i))
    return out^


def _replaced(top: JsonValue, targets: JsonValue) raises -> JsonValue:
    """`top` with the value of its `targets` member replaced by `targets`."""
    var out = JsonValue.empty_object()
    for i in range(top.num_members()):
        var key = top.key_at(i)
        if key == _TARGETS:
            out.set_member(key^, targets.copy())
        else:
            out.set_member(key^, top.value_at(i))
    return out^


def without_null_targets(json: String) raises GrpcStatus -> String:
    """The body `json` of `SetDesired` less the platforms of `targets` whose value is `null`; the text as given when there is nothing to drop;
    INVALID_ARGUMENT `target_invalid` when `targets` names no platform."""
    var refused = False
    var rewritten = Optional[String]()
    try:
        var top = _last_wins(parse_json_value(json))
        if top.has(_TARGETS) and top.get(_TARGETS).is_object():
            var targets = _last_wins(top.get(_TARGETS))
            var kept = _kept(targets)
            if kept.num_members() == 0:
                refused = True
            elif kept.num_members() != targets.num_members():
                rewritten = Optional[String](_replaced(top, kept).serialize())
    except:
        return json.copy()
    if refused:
        raise refusal_status(SVC_RELEASES, ReleasesRefusal.RELEASES_REFUSAL_TARGET_INVALID)
    if rewritten:
        return rewritten.value().copy()
    return json.copy()


def _names(first: String, second: String, third: String) -> List[String]:
    """The member names `first`, `second` and, when not empty, `third`."""
    var out = List[String]()
    out.append(first)
    out.append(second)
    if third != "":
        out.append(third)
    return out^


def _arms_set(object: JsonValue, arms: List[String]) raises -> Int:
    """How many of the members named in `arms` the JSON object `object` sets to something other than `null`."""
    var count = 0
    for i in range(object.num_members()):
        if object.value_kind(i) == JSON_NULL:
            continue
        for arm in arms:
            if object.key_at(i) == arm:
                count += 1
    return count


def _arms_of(object: JsonValue, member: String, arms: List[String]) raises -> Int:
    """The arms set in the object that is the value of `member` of `object`; none when it has no such object."""
    for i in range(object.num_members()):
        if object.key_at(i) == member and object.value_kind(i) != JSON_NULL:
            var inner = object.value_at(i)
            if inner.is_object():
                return _arms_set(inner, arms)
    return 0


def _sets_two_arms(index: Int, text: String) raises -> Bool:
    """Whether the JSON `text` of the method at `index` sets two arms of one `oneof`: `ForceRequest.targets`, the `scope` of `Hold` and
    `Unhold`, the `scope` of `SetMinVersion`'s `minVersion`. Text that is not one JSON object is left to the decoder."""
    var method = method_at(index)
    var top = parse_json_value(text)
    if not top.is_object():
        return False
    if method.service == "Releases" and method.name == "Force":
        return _arms_set(top, _names("fleet", "role", "hosts")) > 1
    if method.service == "Services" and (method.name == "Hold" or method.name == "Unhold"):
        return _arms_of(top, "scope", _names("host", "role", "fleet")) > 1
    if method.service == "Services" and method.name == "SetMinVersion":
        var arms = _names("role", "host", "")
        return _arms_of(top, "minVersion", arms) > 1 or _arms_of(top, "min_version", arms) > 1
    return False


def _message(index: Int, text: String) raises -> List[UInt8]:
    """The encoded request of method `index` read from the JSON `text`; raises `Error` for text the method's message does not read."""
    if index == 0:  # Users/List
        return encode_proto(decode_json[ListUsersRequest](text))
    if index == 1:  # Users/Create
        return encode_proto(decode_json[CreateUserRequest](text))
    if index == 2:  # Users/Disable
        return encode_proto(decode_json[DisableUserRequest](text))
    if index == 3:  # Users/Enable
        return encode_proto(decode_json[EnableUserRequest](text))
    if index == 4:  # Users/ResetPassword
        return encode_proto(decode_json[ResetPasswordRequest](text))
    if index == 5:  # Users/Delete
        return encode_proto(decode_json[DeleteUserRequest](text))
    if index == 6:  # ApiTokens/List
        return encode_proto(decode_json[ListApiTokensRequest](text))
    if index == 7:  # ApiTokens/Create
        return encode_proto(decode_json[CreateApiTokenRequest](text))
    if index == 8:  # ApiTokens/Revoke
        return encode_proto(decode_json[RevokeApiTokenRequest](text))
    if index == 9:  # Console/Open
        return encode_proto(decode_json[OpenConsoleRequest](text))
    if index == 10:  # Console/Power
        return encode_proto(decode_json[ConsolePowerRequest](text))
    if index == 11:  # Console/SetBootDevice
        return encode_proto(decode_json[SetBootDeviceRequest](text))
    if index == 12:  # Console/List
        return encode_proto(decode_json[ListConsoleSessionsRequest](text))
    if index == 13:  # Console/Close
        return encode_proto(decode_json[CloseConsoleRequest](text))
    if index == 14:  # Console/Probe
        return encode_proto(decode_json[ProbeConsoleRequest](text))
    if index == 15:  # Enrollment/List
        return encode_proto(decode_json[ListPendingRequest](text))
    if index == 16:  # Enrollment/Approve
        return encode_proto(decode_json[ApproveRequest](text))
    if index == 17:  # Enrollment/Reject
        return encode_proto(decode_json[RejectRequest](text))
    if index == 18:  # Enrollment/AddRecord
        return encode_proto(decode_json[AddRecordRequest](text))
    if index == 19:  # Enrollment/ListRecords
        return encode_proto(decode_json[ListRecordsRequest](text))
    if index == 20:  # Enrollment/RemoveRecord
        return encode_proto(decode_json[RemoveRecordRequest](text))
    if index == 21:  # Enrollment/UpdateRecord
        return encode_proto(decode_json[UpdateRecordRequest](text))
    if index == 22:  # Enrollment/OpenRecord
        return encode_proto(decode_json[OpenRecordRequest](text))
    if index == 23:  # Hardware/Log
        return encode_proto(decode_json[HardwareLogRequest](text))
    if index == 24:  # HostGroups/List
        return encode_proto(decode_json[ListHostGroupsRequest](text))
    if index == 25:  # HostGroups/Get
        return encode_proto(decode_json[GetHostGroupRequest](text))
    if index == 26:  # HostGroups/Put
        return encode_proto(decode_json[PutHostGroupRequest](text))
    if index == 27:  # HostGroups/Remove
        return encode_proto(decode_json[RemoveHostGroupRequest](text))
    if index == 28:  # HostGroups/Move
        return encode_proto(decode_json[MoveHostRequest](text))
    if index == 29:  # Layout/Get
        return encode_proto(decode_json[GetLayoutRequest](text))
    if index == 30:  # Layout/PutName
        return encode_proto(decode_json[PutLayoutNameRequest](text))
    if index == 31:  # Layout/AddRow
        return encode_proto(decode_json[AddLayoutRowRequest](text))
    if index == 32:  # Layout/RemoveRow
        return encode_proto(decode_json[RemoveLayoutRowRequest](text))
    if index == 33:  # Layout/PutRack
        return encode_proto(decode_json[PutLayoutRackRequest](text))
    if index == 34:  # Layout/RemoveRack
        return encode_proto(decode_json[RemoveLayoutRackRequest](text))
    if index == 35:  # Layout/Place
        return encode_proto(decode_json[PlaceLayoutRequest](text))
    if index == 36:  # Layout/Unplace
        return encode_proto(decode_json[UnplaceLayoutRequest](text))
    if index == 37:  # Layout/PutDevice
        return encode_proto(decode_json[PutLayoutDeviceRequest](text))
    if index == 38:  # Layout/RemoveDevice
        return encode_proto(decode_json[RemoveLayoutDeviceRequest](text))
    if index == 39:  # Layout/PutSled
        return encode_proto(decode_json[PutLayoutSledRequest](text))
    if index == 40:  # Layout/RemoveSled
        return encode_proto(decode_json[RemoveLayoutSledRequest](text))
    if index == 41:  # Maintenance/Schedule
        return encode_proto(decode_json[ScheduleMaintenanceRequest](text))
    if index == 42:  # Maintenance/List
        return encode_proto(decode_json[ListMaintenanceRunsRequest](text))
    if index == 43:  # Maintenance/Get
        return encode_proto(decode_json[GetMaintenanceRunRequest](text))
    if index == 44:  # Maintenance/Cancel
        return encode_proto(decode_json[CancelMaintenanceRunRequest](text))
    if index == 45:  # Maintenance/RetryHost
        return encode_proto(decode_json[RetryMaintenanceHostRequest](text))
    if index == 46:  # Maintenance/PutBack
        return encode_proto(decode_json[PutBackMaintenanceHostRequest](text))
    if index == 47:  # Mdm/ListDevices
        return encode_proto(decode_json[ListDevicesRequest](text))
    if index == 48:  # Mdm/PutSecret
        return encode_proto(decode_json[PutSecretRequest](text))
    if index == 49:  # Mdm/PutSetting
        return encode_proto(decode_json[PutSettingRequest](text))
    if index == 50:  # Mdm/ListSecrets
        return encode_proto(decode_json[ListSecretsRequest](text))
    if index == 51:  # Mdm/ListSettings
        return encode_proto(decode_json[ListSettingsRequest](text))
    if index == 52:  # Mdm/CreatePushRequest
        return encode_proto(decode_json[CreatePushRequestRequest](text))
    if index == 53:  # Mdm/PutPushReply
        return encode_proto(decode_json[PutPushReplyRequest](text))
    if index == 54:  # Mdm/PutPushCertificate
        return encode_proto(decode_json[PutPushCertificateRequest](text))
    if index == 55:  # Mdm/Status
        return encode_proto(decode_json[MdmStatusRequest](text))
    if index == 56:  # Mdm/PutName
        return encode_proto(decode_json[PutNameRequest](text))
    if index == 57:  # Mdm/Verify
        return encode_proto(decode_json[VerifyRequest](text))
    if index == 58:  # Mdm/PutAbmToken
        return encode_proto(decode_json[PutAbmTokenRequest](text))
    if index == 59:  # Mdm/GetAbmPublicKey
        return encode_proto(decode_json[GetAbmPublicKeyRequest](text))
    if index == 60:  # Mdm/ListEnrollmentRequests
        return encode_proto(decode_json[ListEnrollmentRequestsRequest](text))
    if index == 61:  # Mdm/ConfirmEnrollment
        return encode_proto(decode_json[ConfirmEnrollmentRequest](text))
    if index == 62:  # Hosts/List
        return encode_proto(decode_json[ListHostsRequest](text))
    if index == 63:  # Hosts/Get
        return encode_proto(decode_json[GetHostRequest](text))
    if index == 64:  # Hosts/Exclude
        return encode_proto(decode_json[ExcludeRequest](text))
    if index == 65:  # Hosts/Include
        return encode_proto(decode_json[IncludeRequest](text))
    if index == 66:  # Hosts/SetLabels
        return encode_proto(decode_json[SetLabelsRequest](text))
    if index == 67:  # Hosts/Abort
        return encode_proto(decode_json[AbortRequest](text))
    if index == 68:  # Hosts/Retire
        return encode_proto(decode_json[RetireRequest](text))
    if index == 69:  # Hosts/ClearRecord
        return encode_proto(decode_json[ClearRecordRequest](text))
    if index == 70:  # Hosts/Retry
        return encode_proto(decode_json[RetryRequest](text))
    if index == 71:  # Releases/SetDesired
        return encode_proto(decode_json[SetDesiredRequest](text))
    if index == 72:  # Releases/Converge
        return encode_proto(decode_json[ConvergeRequest](text))
    if index == 73:  # Releases/Force
        return encode_proto(decode_json[ForceRequest](text))
    if index == 74:  # Releases/UnmarkBad
        return encode_proto(decode_json[UnmarkBadRequest](text))
    if index == 75:  # Releases/ClearHalt
        return encode_proto(decode_json[ClearHaltRequest](text))
    if index == 76:  # Releases/Status
        return encode_proto(decode_json[StatusRequest](text))
    if index == 77:  # Releases/MarkBad
        return encode_proto(decode_json[MarkBadRequest](text))
    if index == 78:  # Releases/Halt
        return encode_proto(decode_json[HaltRequest](text))
    if index == 79:  # Releases/WaitConverged
        return encode_proto(decode_json[WaitConvergedRequest](text))
    if index == 80:  # Releases/GetRelease
        return encode_proto(decode_json[GetReleaseRequest](text))
    if index == 81:  # Services/List
        return encode_proto(decode_json[ListServicesRequest](text))
    if index == 82:  # Services/Assign
        return encode_proto(decode_json[AssignRequest](text))
    if index == 83:  # Services/Unassign
        return encode_proto(decode_json[UnassignRequest](text))
    if index == 84:  # Services/SetMinVersion
        return encode_proto(decode_json[SetMinVersionRequest](text))
    if index == 85:  # Services/SetRepository
        return encode_proto(decode_json[SetRepositoryRequest](text))
    if index == 86:  # Services/Put
        return encode_proto(decode_json[PutServiceRequest](text))
    if index == 87:  # Services/Remove
        return encode_proto(decode_json[RemoveServiceRequest](text))
    if index == 88:  # Services/ListTrustedPublishers
        return encode_proto(decode_json[ListTrustedPublishersRequest](text))
    if index == 89:  # Services/PutTrustedPublisher
        return encode_proto(decode_json[PutTrustedPublisherRequest](text))
    if index == 90:  # Services/RemoveTrustedPublisher
        return encode_proto(decode_json[RemoveTrustedPublisherRequest](text))
    if index == 91:  # Services/Hold
        return encode_proto(decode_json[HoldRequest](text))
    if index == 92:  # Services/Unhold
        return encode_proto(decode_json[UnholdRequest](text))
    if index == 93:  # Audit/List
        return encode_proto(decode_json[ListAuditRequest](text))
    if index == 94:  # Alerts/List
        return encode_proto(decode_json[ListAlertsRequest](text))
    if index == 95:  # Alerts/Acknowledge
        return encode_proto(decode_json[AcknowledgeAlertRequest](text))
    if index == 96:  # Alerts/Rebaseline
        return encode_proto(decode_json[RebaselineHostRequest](text))
    if index == 97:  # Repositories/List
        return encode_proto(decode_json[ListRepositoriesRequest](text))
    if index == 98:  # Repositories/Get
        return encode_proto(decode_json[GetRepositoryRequest](text))
    if index == 99:  # Repositories/Put
        return encode_proto(decode_json[PutRepositoryRequest](text))
    if index == 100:  # Repositories/Remove
        return encode_proto(decode_json[RemoveRepositoryRequest](text))
    if index == 101:  # Repositories/Discover
        return encode_proto(decode_json[DiscoverRepositoryRequest](text))
    if index == 102:  # Repositories/Add
        return encode_proto(decode_json[AddRepositoryRequest](text))
    if index == 103:  # Rollouts/Advance
        return encode_proto(decode_json[AdvanceRequest](text))
    if index == 104:  # Rollouts/Pause
        return encode_proto(decode_json[PauseRequest](text))
    if index == 105:  # Rollouts/Resume
        return encode_proto(decode_json[ResumeRequest](text))
    if index == 106:  # Ssh/SignUserCert
        return encode_proto(decode_json[SignUserCertRequest](text))
    if index == 107:  # Ssh/HostKeys
        return encode_proto(decode_json[HostKeysRequest](text))
    if index == 108:  # Ssh/PinHostKeys
        return encode_proto(decode_json[PinHostKeysRequest](text))
    if index == 109:  # Ssh/Revoke
        return encode_proto(decode_json[RevokeRequest](text))
    if index == 110:  # Xcode/List
        return encode_proto(decode_json[ListXcodeRequest](text))
    if index == 111:  # Xcode/Remove
        return encode_proto(decode_json[RemoveXcodeRequest](text))
    raise Error("no method at the index")


def request_message(index: Int, json: Span[UInt8, _]) raises GrpcStatus -> List[UInt8]:
    """The protobuf bytes of the request of method `index`, read from its JSON; INVALID_ARGUMENT `invalid_request` when the JSON is not that request."""
    if index < 0 or index >= method_count():
        raise GrpcStatus(GRPC_INTERNAL, "")
    try:
        var text = String(from_utf8=json)
        var two_arms = False
        try:
            two_arms = _sets_two_arms(index, text)
        except:
            two_arms = False
        if two_arms:
            raise Error("two arms of one oneof")
        return _message(index, text)
    except:
        raise GrpcStatus(GRPC_INVALID_ARGUMENT, INVALID_REQUEST)
