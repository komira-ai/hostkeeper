# =============================================================================
# gateway_methods.mojo -- which paths are gateway methods: the unary methods of the services of `hostkeeper.operator.v1`.
# =============================================================================
#
# The port of `is_method` of crates/hostkeeper-coordinator/src/grpc/gateway.rs. The Rust finds a path in the descriptor pool embedded in
# `hostkeeper-proto`; `hostkeeper_proto` has the messages only and no pool, so the methods are a static table, one line `Service/Method`
# for each unary `rpc` of the 13 proto files of crates/hostkeeper-proto/proto/hostkeeper/operator/v1 that declare a service, in the order
# of those files (accounts, console, enrollment, hardware, hostgroups, layout, maintenance, mdm, operator, repositories, rollouts, ssh,
# xcode). `Ssh.Tunnel`, the one streaming rpc, is not in it. The retired `Mdm` service is: it is in the package and unary, so the router
# finds it and answers it UNIMPLEMENTED. `tests/test_gateway_methods.mojo` reads the proto files and fails when the table and their `rpc`
# lines differ, and `gateway_request` and `gateway_response` dispatch on the index a method has here, in the order of this table.
#
# A path is a gateway path exactly when it is `/hostkeeper.operator.v1.<Service>/<Method>` and names a line of the table: a path of
# another package, a missing service or method, a segment too many or too few, a missing leading slash and any difference of case are not.
# =============================================================================

comptime PACKAGE_PREFIX: StaticString = "/hostkeeper.operator.v1."
"""The start of the path of every method of the operator API."""

comptime _TABLE: StaticString = """Users/List
Users/Create
Users/Disable
Users/Enable
Users/ResetPassword
Users/Delete
ApiTokens/List
ApiTokens/Create
ApiTokens/Revoke
Console/Open
Console/Power
Console/SetBootDevice
Console/List
Console/Close
Console/Probe
Enrollment/List
Enrollment/Approve
Enrollment/Reject
Enrollment/AddRecord
Enrollment/ListRecords
Enrollment/RemoveRecord
Enrollment/UpdateRecord
Enrollment/OpenRecord
Hardware/Log
HostGroups/List
HostGroups/Get
HostGroups/Put
HostGroups/Remove
HostGroups/Move
Layout/Get
Layout/PutName
Layout/AddRow
Layout/RemoveRow
Layout/PutRack
Layout/RemoveRack
Layout/Place
Layout/Unplace
Layout/PutDevice
Layout/RemoveDevice
Layout/PutSled
Layout/RemoveSled
Maintenance/Schedule
Maintenance/List
Maintenance/Get
Maintenance/Cancel
Maintenance/RetryHost
Maintenance/PutBack
Mdm/ListDevices
Mdm/PutSecret
Mdm/PutSetting
Mdm/ListSecrets
Mdm/ListSettings
Mdm/CreatePushRequest
Mdm/PutPushReply
Mdm/PutPushCertificate
Mdm/Status
Mdm/PutName
Mdm/Verify
Mdm/PutAbmToken
Mdm/GetAbmPublicKey
Mdm/ListEnrollmentRequests
Mdm/ConfirmEnrollment
Hosts/List
Hosts/Get
Hosts/Exclude
Hosts/Include
Hosts/SetLabels
Hosts/Abort
Hosts/Retire
Hosts/ClearRecord
Hosts/Retry
Releases/SetDesired
Releases/Converge
Releases/Force
Releases/UnmarkBad
Releases/ClearHalt
Releases/Status
Releases/MarkBad
Releases/Halt
Releases/WaitConverged
Releases/GetRelease
Services/List
Services/Assign
Services/Unassign
Services/SetMinVersion
Services/SetRepository
Services/Put
Services/Remove
Services/ListTrustedPublishers
Services/PutTrustedPublisher
Services/RemoveTrustedPublisher
Services/Hold
Services/Unhold
Audit/List
Alerts/List
Alerts/Acknowledge
Alerts/Rebaseline
Repositories/List
Repositories/Get
Repositories/Put
Repositories/Remove
Repositories/Discover
Repositories/Add
Rollouts/Advance
Rollouts/Pause
Rollouts/Resume
Ssh/SignUserCert
Ssh/HostKeys
Ssh/PinHostKeys
Ssh/Revoke
Xcode/List
Xcode/Remove"""
"""One `Service/Method` for each method, separated by a line feed; the index of a method is its line."""


struct GatewayMethod(Copyable, Movable):
    """One method of the operator API: its service, its name, the path a client calls it at and its place in the table."""

    var service: String
    var name: String
    var path: String
    var index: Int

    def __init__(out self, service: String, name: String, path: String, index: Int):
        self.service = service.copy()
        self.name = name.copy()
        self.path = path.copy()
        self.index = index


def method_count() -> Int:
    """The number of methods of the table."""
    var count = 0
    var table = String(_TABLE)
    for _ in table.split("\n"):
        count += 1
    return count


def is_method(path: String) -> Optional[Int]:
    """The index of the method `path` names, or none when the path is no unary method of `hostkeeper.operator.v1`."""
    var prefix = String(PACKAGE_PREFIX)
    if not path.startswith(prefix):
        return Optional[Int]()
    var rest = String(path[byte = prefix.byte_length() : path.byte_length()])
    var index = 0
    var table = String(_TABLE)
    for line in table.split("\n"):
        if String(line) == rest:
            return Optional[Int](index)
        index += 1
    return Optional[Int]()


def method_at(index: Int) -> GatewayMethod:
    """The method at `index` of the table; an index outside it is a method with no names and the index -1."""
    var at = 0
    var table = String(_TABLE)
    for line in table.split("\n"):
        if at == index:
            var entry = String(line)
            # Every line of `_TABLE` is `Service/Method`, so the slash is there: the test
            # `test_every_method_of_the_table_knows_its_index_its_path_and_its_names` reads every line.
            var slash = entry.find("/").or_else(0)
            var service = String(entry[byte=0:slash])
            var name = String(entry[byte = slash + 1 : entry.byte_length()])
            return GatewayMethod(service, name, String(PACKAGE_PREFIX, entry), index)
        at += 1
    return GatewayMethod("", "", "", -1)
