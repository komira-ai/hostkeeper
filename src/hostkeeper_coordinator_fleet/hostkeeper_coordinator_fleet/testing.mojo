# =============================================================================
# testing.mojo -- the builders the tests of the fleet's calls share.
# =============================================================================
#
# The port of the helpers of crates/hostkeeper-coordinator/src/marks_support.rs that the tests of the fleet's state use
# (`WEB`, `DB`, `runs`), with `web_beat` and `failed` of fleet_retry_tests.rs, and the convergence wrappers of testutil.rs
# (`converge`, `converge_service`, `role_counts`, each over the hosts of `native`), and the builders of a gRPC heartbeat
# (`heartbeat_request`, `service_beat`). It is a public module, since a test file
# cannot import a sibling test file. The host, role and version builders are `hostkeeper_decide.testing`'s.
# =============================================================================

from hostkeeper_proto.agent import CommitState as ProtoCommit
from hostkeeper_proto.agent import FullDiskAccess as ProtoFullDiskAccess
from hostkeeper_proto.agent import Health as ProtoHealth
from hostkeeper_proto.agent import HeartbeatRequest
from hostkeeper_proto.agent import Platform as ProtoPlatform
from hostkeeper_proto.agent import ServiceBeat as ProtoServiceBeat
from hostkeeper_proto.agent import TrustedRootReason as ProtoTrustedRoot
from hostkeeper_wire import Health, Heartbeat, Outcome, Platform, ServiceBeat, UpdateResult, Version

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import ServiceDef
from hostkeeper_decide.testing import kbf_def, native, version

from hostkeeper_coordinator_fleet.converge import converge_service, role_counts
from hostkeeper_coordinator_fleet.converge_types import Convergence, RoleCounts

comptime WEB: StaticString = "web"
"""The service most tests hold, mark and force (`marks_support::WEB`)."""
comptime DB: StaticString = "db"
"""The second service, which holds a slot elsewhere (`marks_support::DB`)."""


def runs(service: String, running: String) raises -> ServiceBeat:
    """What a host reports of `service`: it runs `running`, healthy (`marks_support::runs`)."""
    return ServiceBeat(service.copy(), version(running), Health.HEALTHY)


def failed(order_try: UInt64) raises -> UpdateResult:
    """A failed update of `web` to 2.0 at the try `order_try` (fleet_retry_tests.rs `failed`)."""
    var report = UpdateResult(version("2.0"), Outcome.FAILED)
    report.order_try = Optional[UInt64](order_try)
    return report^


def web_beat(last: Optional[UpdateResult], updating: Bool) raises -> Heartbeat:
    """`web` at 1.0, with `last` as its verdict, updating to 2.0 when `updating` (fleet_retry_tests.rs `web`)."""
    var one = runs(String(WEB), "1.0")
    one.last_update = last.copy()
    if updating:
        one.updating = Optional[Version](version("2.0"))
    return one.as_heartbeat(Platform.LINUX_X86_64)


comptime COMMIT: StaticString = "unknown"
"""The commit the convergences of the tests name."""


def _wants(def_: ServiceDef, desired: Optional[Desired]) -> SMap[Desired]:
    var wants = SMap[Desired]()
    if desired:
        wants.put(def_.name, desired.value().copy())
    return wants^


def converge_native(def_: ServiceDef, desired: Optional[Desired], fleet: Fleet, now: Int) raises -> Convergence:
    """`converge_service` over the hosts of `native` for `desired` (`testutil::converge_service`)."""
    return converge_service(def_, desired, native(fleet, _wants(def_, desired)), now, String(COMMIT))


def converge(desired: Optional[Desired], fleet: Fleet, now: Int) raises -> Convergence:
    """Where the hosts of the recorded kbf definition stand at `now` against `desired`; the hosts are daemons of `native`
    (`testutil::converge`)."""
    return converge_native(kbf_def(), desired, fleet, now)


def role_counts_native(
    def_: ServiceDef, desired: Optional[Desired], fleet: Fleet, now: Int
) raises -> List[RoleCounts]:
    """`role_counts` over the hosts of `native` for `desired` (`testutil::role_counts`)."""
    return role_counts(def_, desired, native(fleet, _wants(def_, desired)), now)


def service_beat(name: String, installer: Optional[String]) -> ProtoServiceBeat:
    """A service a gRPC heartbeat lists: `name` at 1.0, healthy, running with `installer` if it names one."""
    return ProtoServiceBeat(
        name.copy(),
        String("1.0"),
        ProtoHealth(ProtoHealth.HEALTH_HEALTHY),
        None,  # last_update
        None,  # updating
        None,  # step
        ProtoCommit(ProtoCommit.COMMIT_STATE_UNCOMMITTED),
        Dict[String, UInt64](),  # step_secs
        False,  # promotion_pending
        None,  # deferred
        None,  # pinned
        None,  # record_try
        installer.copy(),
        None,  # drift
        None,  # local_halt
        None,  # health_reason
        None,  # health_body
        None,  # restarts
    )


def heartbeat_request(
    var features: List[String],
    var installers: List[String],
    var services: List[ProtoServiceBeat],
    facts_generation: Optional[UInt64],
) -> HeartbeatRequest:
    """A heartbeat over gRPC from a Linux daemon that announces `features`, lists `installers` and `services`, and reports
    `facts_generation`."""
    return HeartbeatRequest(
        ProtoPlatform(ProtoPlatform.PLATFORM_LINUX_X86_64),
        None,  # agent
        features^,
        services^,
        None,  # sent_unix
        None,  # cert_not_after_unix
        None,  # last_renew_error
        None,  # trusted_root_age_secs
        ProtoTrustedRoot(ProtoTrustedRoot.TRUSTED_ROOT_REASON_NONE),
        installers^,
        None,  # repositories
        facts_generation,
        None,  # remote_login_probe
        None,  # operator_keys
        None,  # prerequisites
        None,  # ssh
        None,  # bmc
        None,  # maintenance
        ProtoFullDiskAccess(ProtoFullDiskAccess.FULL_DISK_ACCESS_NOT_APPLICABLE),
        None,  # serial_console
        None,  # health
    )
