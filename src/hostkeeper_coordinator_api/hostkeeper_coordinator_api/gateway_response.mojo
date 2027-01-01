# =============================================================================
# gateway_response.mojo -- the response half of the gateway: a response message as the proto3 JSON a client reads.
# =============================================================================
#
# The port of `to_json` of crates/hostkeeper-coordinator/src/grpc/gateway.rs. `response_json(index, proto)` decodes the protobuf bytes of the
# response of method `index` and writes them as canonical proto3 JSON: lower camel case names, 64-bit integers as strings, enums by name,
# a default value left out and an `optional` kept, a message the handler left unset omitted, a field the schema does not have (a newer
# peer's) dropped. Bytes that do not decode are INTERNAL with no message: the failure of the decoder is never shown to a client.
#
# The Rust takes one gRPC frame and answers none for bytes that are no frame; here the frame is grpc_reply's and the argument is the message.
# The decoding is one typed `decode_proto[Response]` for each method, in the order of the table of gateway_methods, with no descriptor pool.
# =============================================================================

from proto_codec import decode_proto, encode_json

from hostkeeper_proto.accounts import (
    CreateApiTokenResponse, CreateUserResponse, DeleteUserResponse, DisableUserResponse, EnableUserResponse,
    ListApiTokensResponse, ListUsersResponse, ResetPasswordResponse, RevokeApiTokenResponse,
)
from hostkeeper_proto.alert_notes import AcknowledgeAlertResponse, RebaselineHostResponse
from hostkeeper_proto.console import (
    CloseConsoleResponse, ConsolePowerResponse, ListConsoleSessionsResponse, OpenConsoleResponse,
    ProbeConsoleResponse, SetBootDeviceResponse,
)
from hostkeeper_proto.enrollment import (
    AddRecordResponse, ApproveResponse, ListPendingResponse, ListRecordsResponse, OpenRecordResponse, RejectResponse,
    RemoveRecordResponse, UpdateRecordResponse,
)
from hostkeeper_proto.hardware import HardwareLogResponse
from hostkeeper_proto.hostgroups import (
    GetHostGroupResponse, ListHostGroupsResponse, MoveHostResponse, PutHostGroupResponse, RemoveHostGroupResponse,
)
from hostkeeper_proto.hosts_orders import ClearRecordResponse, RetryResponse
from hostkeeper_proto.layout import (
    AddLayoutRowResponse, GetLayoutResponse, PlaceLayoutResponse, PutLayoutDeviceResponse, PutLayoutNameResponse,
    PutLayoutRackResponse, PutLayoutSledResponse, RemoveLayoutDeviceResponse, RemoveLayoutRackResponse,
    RemoveLayoutRowResponse, RemoveLayoutSledResponse, UnplaceLayoutResponse,
)
from hostkeeper_proto.mdm import (
    ConfirmEnrollmentResponse, CreatePushRequestResponse, GetAbmPublicKeyResponse, ListDevicesResponse,
    ListEnrollmentRequestsResponse, ListSecretsResponse, ListSettingsResponse, MdmStatusResponse, PutAbmTokenResponse,
    PutNameResponse, PutPushCertificateResponse, PutPushReplyResponse, PutSecretResponse, PutSettingResponse,
    VerifyResponse,
)
from hostkeeper_proto.operator import (
    AbortResponse, AssignResponse, ClearHaltResponse, ConvergeResponse, ExcludeResponse, ForceResponse,
    GetHostResponse, GetReleaseResponse, HaltResponse, HoldResponse, IncludeResponse, ListAlertsResponse,
    ListAuditResponse, ListHostsResponse, ListServicesResponse, MarkBadResponse, RetireResponse, SetDesiredResponse,
    SetLabelsResponse, SetMinVersionResponse, StatusResponse, UnassignResponse, UnholdResponse, UnmarkBadResponse,
    WaitConvergedResponse,
)
from hostkeeper_proto.operator_maintenance import (
    CancelMaintenanceRunResponse, GetMaintenanceRunResponse, ListMaintenanceRunsResponse,
    PutBackMaintenanceHostResponse, RetryMaintenanceHostResponse, ScheduleMaintenanceResponse,
)
from hostkeeper_proto.repositories import (
    AddRepositoryResponse, DiscoverRepositoryResponse, GetRepositoryResponse, ListRepositoriesResponse,
    PutRepositoryResponse, RemoveRepositoryResponse,
)
from hostkeeper_proto.rollouts import AdvanceResponse, PauseResponse, ResumeResponse
from hostkeeper_proto.services_repository import (
    ListTrustedPublishersResponse, PutServiceResponse, PutTrustedPublisherResponse, RemoveServiceResponse,
    RemoveTrustedPublisherResponse, SetRepositoryResponse,
)
from hostkeeper_proto.ssh import HostKeysResponse, RevokeResponse, SignUserCertResponse
from hostkeeper_proto.xcode import ListXcodeResponse, RemoveXcodeResponse

from hostkeeper_coordinator_api.gateway_methods import method_count
from hostkeeper_coordinator_api.grpc_status import GRPC_INTERNAL, GrpcStatus


def _json(index: Int, var proto: List[UInt8]) raises -> String:
    """The JSON of the response of method `index` read from `proto`; raises `Error` for bytes the response does not decode from."""
    if index == 0:  # Users/List
        return encode_json(decode_proto[ListUsersResponse](proto^))
    if index == 1:  # Users/Create
        return encode_json(decode_proto[CreateUserResponse](proto^))
    if index == 2:  # Users/Disable
        return encode_json(decode_proto[DisableUserResponse](proto^))
    if index == 3:  # Users/Enable
        return encode_json(decode_proto[EnableUserResponse](proto^))
    if index == 4:  # Users/ResetPassword
        return encode_json(decode_proto[ResetPasswordResponse](proto^))
    if index == 5:  # Users/Delete
        return encode_json(decode_proto[DeleteUserResponse](proto^))
    if index == 6:  # ApiTokens/List
        return encode_json(decode_proto[ListApiTokensResponse](proto^))
    if index == 7:  # ApiTokens/Create
        return encode_json(decode_proto[CreateApiTokenResponse](proto^))
    if index == 8:  # ApiTokens/Revoke
        return encode_json(decode_proto[RevokeApiTokenResponse](proto^))
    if index == 9:  # Console/Open
        return encode_json(decode_proto[OpenConsoleResponse](proto^))
    if index == 10:  # Console/Power
        return encode_json(decode_proto[ConsolePowerResponse](proto^))
    if index == 11:  # Console/SetBootDevice
        return encode_json(decode_proto[SetBootDeviceResponse](proto^))
    if index == 12:  # Console/List
        return encode_json(decode_proto[ListConsoleSessionsResponse](proto^))
    if index == 13:  # Console/Close
        return encode_json(decode_proto[CloseConsoleResponse](proto^))
    if index == 14:  # Console/Probe
        return encode_json(decode_proto[ProbeConsoleResponse](proto^))
    if index == 15:  # Enrollment/List
        return encode_json(decode_proto[ListPendingResponse](proto^))
    if index == 16:  # Enrollment/Approve
        return encode_json(decode_proto[ApproveResponse](proto^))
    if index == 17:  # Enrollment/Reject
        return encode_json(decode_proto[RejectResponse](proto^))
    if index == 18:  # Enrollment/AddRecord
        return encode_json(decode_proto[AddRecordResponse](proto^))
    if index == 19:  # Enrollment/ListRecords
        return encode_json(decode_proto[ListRecordsResponse](proto^))
    if index == 20:  # Enrollment/RemoveRecord
        return encode_json(decode_proto[RemoveRecordResponse](proto^))
    if index == 21:  # Enrollment/UpdateRecord
        return encode_json(decode_proto[UpdateRecordResponse](proto^))
    if index == 22:  # Enrollment/OpenRecord
        return encode_json(decode_proto[OpenRecordResponse](proto^))
    if index == 23:  # Hardware/Log
        return encode_json(decode_proto[HardwareLogResponse](proto^))
    if index == 24:  # HostGroups/List
        return encode_json(decode_proto[ListHostGroupsResponse](proto^))
    if index == 25:  # HostGroups/Get
        return encode_json(decode_proto[GetHostGroupResponse](proto^))
    if index == 26:  # HostGroups/Put
        return encode_json(decode_proto[PutHostGroupResponse](proto^))
    if index == 27:  # HostGroups/Remove
        return encode_json(decode_proto[RemoveHostGroupResponse](proto^))
    if index == 28:  # HostGroups/Move
        return encode_json(decode_proto[MoveHostResponse](proto^))
    if index == 29:  # Layout/Get
        return encode_json(decode_proto[GetLayoutResponse](proto^))
    if index == 30:  # Layout/PutName
        return encode_json(decode_proto[PutLayoutNameResponse](proto^))
    if index == 31:  # Layout/AddRow
        return encode_json(decode_proto[AddLayoutRowResponse](proto^))
    if index == 32:  # Layout/RemoveRow
        return encode_json(decode_proto[RemoveLayoutRowResponse](proto^))
    if index == 33:  # Layout/PutRack
        return encode_json(decode_proto[PutLayoutRackResponse](proto^))
    if index == 34:  # Layout/RemoveRack
        return encode_json(decode_proto[RemoveLayoutRackResponse](proto^))
    if index == 35:  # Layout/Place
        return encode_json(decode_proto[PlaceLayoutResponse](proto^))
    if index == 36:  # Layout/Unplace
        return encode_json(decode_proto[UnplaceLayoutResponse](proto^))
    if index == 37:  # Layout/PutDevice
        return encode_json(decode_proto[PutLayoutDeviceResponse](proto^))
    if index == 38:  # Layout/RemoveDevice
        return encode_json(decode_proto[RemoveLayoutDeviceResponse](proto^))
    if index == 39:  # Layout/PutSled
        return encode_json(decode_proto[PutLayoutSledResponse](proto^))
    if index == 40:  # Layout/RemoveSled
        return encode_json(decode_proto[RemoveLayoutSledResponse](proto^))
    if index == 41:  # Maintenance/Schedule
        return encode_json(decode_proto[ScheduleMaintenanceResponse](proto^))
    if index == 42:  # Maintenance/List
        return encode_json(decode_proto[ListMaintenanceRunsResponse](proto^))
    if index == 43:  # Maintenance/Get
        return encode_json(decode_proto[GetMaintenanceRunResponse](proto^))
    if index == 44:  # Maintenance/Cancel
        return encode_json(decode_proto[CancelMaintenanceRunResponse](proto^))
    if index == 45:  # Maintenance/RetryHost
        return encode_json(decode_proto[RetryMaintenanceHostResponse](proto^))
    if index == 46:  # Maintenance/PutBack
        return encode_json(decode_proto[PutBackMaintenanceHostResponse](proto^))
    if index == 47:  # Mdm/ListDevices
        return encode_json(decode_proto[ListDevicesResponse](proto^))
    if index == 48:  # Mdm/PutSecret
        return encode_json(decode_proto[PutSecretResponse](proto^))
    if index == 49:  # Mdm/PutSetting
        return encode_json(decode_proto[PutSettingResponse](proto^))
    if index == 50:  # Mdm/ListSecrets
        return encode_json(decode_proto[ListSecretsResponse](proto^))
    if index == 51:  # Mdm/ListSettings
        return encode_json(decode_proto[ListSettingsResponse](proto^))
    if index == 52:  # Mdm/CreatePushRequest
        return encode_json(decode_proto[CreatePushRequestResponse](proto^))
    if index == 53:  # Mdm/PutPushReply
        return encode_json(decode_proto[PutPushReplyResponse](proto^))
    if index == 54:  # Mdm/PutPushCertificate
        return encode_json(decode_proto[PutPushCertificateResponse](proto^))
    if index == 55:  # Mdm/Status
        return encode_json(decode_proto[MdmStatusResponse](proto^))
    if index == 56:  # Mdm/PutName
        return encode_json(decode_proto[PutNameResponse](proto^))
    if index == 57:  # Mdm/Verify
        return encode_json(decode_proto[VerifyResponse](proto^))
    if index == 58:  # Mdm/PutAbmToken
        return encode_json(decode_proto[PutAbmTokenResponse](proto^))
    if index == 59:  # Mdm/GetAbmPublicKey
        return encode_json(decode_proto[GetAbmPublicKeyResponse](proto^))
    if index == 60:  # Mdm/ListEnrollmentRequests
        return encode_json(decode_proto[ListEnrollmentRequestsResponse](proto^))
    if index == 61:  # Mdm/ConfirmEnrollment
        return encode_json(decode_proto[ConfirmEnrollmentResponse](proto^))
    if index == 62:  # Hosts/List
        return encode_json(decode_proto[ListHostsResponse](proto^))
    if index == 63:  # Hosts/Get
        return encode_json(decode_proto[GetHostResponse](proto^))
    if index == 64:  # Hosts/Exclude
        return encode_json(decode_proto[ExcludeResponse](proto^))
    if index == 65:  # Hosts/Include
        return encode_json(decode_proto[IncludeResponse](proto^))
    if index == 66:  # Hosts/SetLabels
        return encode_json(decode_proto[SetLabelsResponse](proto^))
    if index == 67:  # Hosts/Abort
        return encode_json(decode_proto[AbortResponse](proto^))
    if index == 68:  # Hosts/Retire
        return encode_json(decode_proto[RetireResponse](proto^))
    if index == 69:  # Hosts/ClearRecord
        return encode_json(decode_proto[ClearRecordResponse](proto^))
    if index == 70:  # Hosts/Retry
        return encode_json(decode_proto[RetryResponse](proto^))
    if index == 71:  # Releases/SetDesired
        return encode_json(decode_proto[SetDesiredResponse](proto^))
    if index == 72:  # Releases/Converge
        return encode_json(decode_proto[ConvergeResponse](proto^))
    if index == 73:  # Releases/Force
        return encode_json(decode_proto[ForceResponse](proto^))
    if index == 74:  # Releases/UnmarkBad
        return encode_json(decode_proto[UnmarkBadResponse](proto^))
    if index == 75:  # Releases/ClearHalt
        return encode_json(decode_proto[ClearHaltResponse](proto^))
    if index == 76:  # Releases/Status
        return encode_json(decode_proto[StatusResponse](proto^))
    if index == 77:  # Releases/MarkBad
        return encode_json(decode_proto[MarkBadResponse](proto^))
    if index == 78:  # Releases/Halt
        return encode_json(decode_proto[HaltResponse](proto^))
    if index == 79:  # Releases/WaitConverged
        return encode_json(decode_proto[WaitConvergedResponse](proto^))
    if index == 80:  # Releases/GetRelease
        return encode_json(decode_proto[GetReleaseResponse](proto^))
    if index == 81:  # Services/List
        return encode_json(decode_proto[ListServicesResponse](proto^))
    if index == 82:  # Services/Assign
        return encode_json(decode_proto[AssignResponse](proto^))
    if index == 83:  # Services/Unassign
        return encode_json(decode_proto[UnassignResponse](proto^))
    if index == 84:  # Services/SetMinVersion
        return encode_json(decode_proto[SetMinVersionResponse](proto^))
    if index == 85:  # Services/SetRepository
        return encode_json(decode_proto[SetRepositoryResponse](proto^))
    if index == 86:  # Services/Put
        return encode_json(decode_proto[PutServiceResponse](proto^))
    if index == 87:  # Services/Remove
        return encode_json(decode_proto[RemoveServiceResponse](proto^))
    if index == 88:  # Services/ListTrustedPublishers
        return encode_json(decode_proto[ListTrustedPublishersResponse](proto^))
    if index == 89:  # Services/PutTrustedPublisher
        return encode_json(decode_proto[PutTrustedPublisherResponse](proto^))
    if index == 90:  # Services/RemoveTrustedPublisher
        return encode_json(decode_proto[RemoveTrustedPublisherResponse](proto^))
    if index == 91:  # Services/Hold
        return encode_json(decode_proto[HoldResponse](proto^))
    if index == 92:  # Services/Unhold
        return encode_json(decode_proto[UnholdResponse](proto^))
    if index == 93:  # Audit/List
        return encode_json(decode_proto[ListAuditResponse](proto^))
    if index == 94:  # Alerts/List
        return encode_json(decode_proto[ListAlertsResponse](proto^))
    if index == 95:  # Alerts/Acknowledge
        return encode_json(decode_proto[AcknowledgeAlertResponse](proto^))
    if index == 96:  # Alerts/Rebaseline
        return encode_json(decode_proto[RebaselineHostResponse](proto^))
    if index == 97:  # Repositories/List
        return encode_json(decode_proto[ListRepositoriesResponse](proto^))
    if index == 98:  # Repositories/Get
        return encode_json(decode_proto[GetRepositoryResponse](proto^))
    if index == 99:  # Repositories/Put
        return encode_json(decode_proto[PutRepositoryResponse](proto^))
    if index == 100:  # Repositories/Remove
        return encode_json(decode_proto[RemoveRepositoryResponse](proto^))
    if index == 101:  # Repositories/Discover
        return encode_json(decode_proto[DiscoverRepositoryResponse](proto^))
    if index == 102:  # Repositories/Add
        return encode_json(decode_proto[AddRepositoryResponse](proto^))
    if index == 103:  # Rollouts/Advance
        return encode_json(decode_proto[AdvanceResponse](proto^))
    if index == 104:  # Rollouts/Pause
        return encode_json(decode_proto[PauseResponse](proto^))
    if index == 105:  # Rollouts/Resume
        return encode_json(decode_proto[ResumeResponse](proto^))
    if index == 106:  # Ssh/SignUserCert
        return encode_json(decode_proto[SignUserCertResponse](proto^))
    if index == 107:  # Ssh/HostKeys
        return encode_json(decode_proto[HostKeysResponse](proto^))
    if index == 108:  # Ssh/PinHostKeys
        return encode_json(decode_proto[HostKeysResponse](proto^))
    if index == 109:  # Ssh/Revoke
        return encode_json(decode_proto[RevokeResponse](proto^))
    if index == 110:  # Xcode/List
        return encode_json(decode_proto[ListXcodeResponse](proto^))
    if index == 111:  # Xcode/Remove
        return encode_json(decode_proto[RemoveXcodeResponse](proto^))
    raise Error("no method at the index")


def response_json(index: Int, proto: Span[UInt8, _]) raises GrpcStatus -> String:
    """The proto3 JSON of the response message `proto` of method `index`; INTERNAL with no message when `proto` is not that message."""
    if index < 0 or index >= method_count():
        raise GrpcStatus(GRPC_INTERNAL, "")
    try:
        return _json(index, List[UInt8](proto))
    except:
        raise GrpcStatus(GRPC_INTERNAL, "")
