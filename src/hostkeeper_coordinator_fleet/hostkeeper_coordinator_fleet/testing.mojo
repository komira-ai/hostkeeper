# =============================================================================
# testing.mojo -- the builders the tests of the fleet's calls share.
# =============================================================================
#
# The port of the helpers of crates/hostkeeper-coordinator/src/marks_support.rs that the tests of the fleet's state use
# (`WEB`, `DB`, `runs`), with `web_beat` and `failed` of fleet_retry_tests.rs, and the convergence wrappers of testutil.rs
# (`converge`, `converge_service`, `role_counts`, each over the hosts of `native`), and the builders of a gRPC heartbeat
# (`heartbeat_request`, `service_beat`), and the fleet rig: a `Core[Fake]` on the manual clock with no seams, a coordinator
# that runs `web` and `db` (marks_support.rs `rig`) or kbf (testutil.rs `Rig`), its heartbeat helpers (`ask`, `heartbeat_native`)
# and the desired state it is set with a release (`set_native`). It is a public module, since a test file
# cannot import a sibling test file. The host, role and version builders are `hostkeeper_decide.testing`'s.
# =============================================================================

from hostkeeper_proto.agent import CommitState as ProtoCommit
from hostkeeper_proto.agent import FullDiskAccess as ProtoFullDiskAccess
from hostkeeper_proto.agent import Health as ProtoHealth
from hostkeeper_proto.agent import HeartbeatRequest
from hostkeeper_proto.agent import Platform as ProtoPlatform
from hostkeeper_proto.agent import ServiceBeat as ProtoServiceBeat
from hostkeeper_proto.agent import TrustedRootReason as ProtoTrustedRoot
from hostkeeper_wire import Answer, Health, Heartbeat, Identity, Outcome, Platform, ServiceBeat, ServiceReply, UpdateResult, Version

from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.desired import Desired as StoreDesired
from hostkeeper_coordinator_store.desired_store import DesiredStore, KeepAll
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.ops_store import OpsStore
from hostkeeper_coordinator_store.registry import Digest
from hostkeeper_coordinator_store.releases import Release as Kept
from hostkeeper_coordinator_store.unix_clock import UnixClock
from hostkeeper_coordinator_store.verdict_store import VerdictFile
from hostkeeper_coordinator_store.write_record import WriteAsk

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import ServiceDef
from hostkeeper_decide.consts import TARGET_FEATURE
from hostkeeper_decide.services import Services
from hostkeeper_decide.testing import KBF_ENTRY, LEGACY, beat, digest, id, kbf_def, native, role, version

from hostkeeper_coordinator_fleet.clock import Time
from hostkeeper_coordinator_fleet.converge import converge_service, role_counts
from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_fleet.heartbeat import Answered, heartbeat_with_orders
from hostkeeper_coordinator_fleet.host_cert import CLOCK_SKEW_AFTER, TrustedRootSaid
from hostkeeper_coordinator_fleet.seams import NoSeams, Seams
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


# ---- the fleet rig ---------------------------------------------------------------------------

comptime UNIX: UInt64 = 1_800_000_000
"""What the wall clock reads when the coordinator's clock reads 0."""


def new_daemon() -> List[String]:
    """The features a daemon of this release announces (`marks_support::NEW_DAEMON`)."""
    var out = List[String]()
    out.append(String("heartbeat-v2"))
    out.append(String("halt-v1"))
    out.append(String("deferred-v1"))
    out.append(String("forced-v1"))
    out.append(String("abort-v1"))
    out.append(String(TARGET_FEATURE))
    return out^


def web_db_services(extra: String = "", db_extra: String = "") raises -> Services:
    """The services `web` and `db`, both on `daemon` and `storage`; `web` with `extra` lines of its definition and `db` with
    `db_extra` (`marks_support::services_with`)."""
    return Services.parse(
        String('[[service]]\nname = "web"\nroles = ["daemon", "storage"]\n')
        + extra
        + String('\n\n[[service]]\nname = "db"\nroles = ["daemon", "storage"]\n')
        + db_extra
    )


def one_stage_kbf() raises -> Services:
    """kbf rolled in one stage (`stages = [100]`): every host of the service is in the stage from the start, so what holds a
    host back is the state's per-role limit alone (`service_tests::one_stage_kbf`)."""
    return Services.parse(String(KBF_ENTRY) + String("\nstages = [100]\n"))


struct Rig(Movable):
    """A coordinator on the manual clock with no seams, over one fake backend, and what a test drives it with."""

    var core: Core[Fake]
    var fake: Fake
    var seams: NoSeams
    var time: Time
    var unix: UnixClock
    var services: Services
    var legacy: Optional[String]
    var skew: Int

    def __init__(out self, var services: Services, var legacy: Optional[String], var fake: Fake) raises:
        """A rig over `fake` whose clock reads 1000 when it starts, as the Rust `Rig`'s does, running `services`."""
        self.fake = fake^
        self.seams = NoSeams()
        self.time = Time.manual(UNIX)
        self.time.advance_secs(1000)
        self.unix = UnixClock.fixed(UNIX + 1000)
        self.services = services.copy()
        self.legacy = legacy.copy()
        self.skew = CLOCK_SKEW_AFTER
        self.core = _started(self.fake, self.time, self.unix, self.services, self.legacy, self.skew)

    def at(self, secs: Int):
        """Moves the clock to `secs` on the coordinator's time; the wall clock moves with it."""
        self.time.advance_secs(secs - self.time.elapsed_secs())
        self.unix.set(UNIX + UInt64(secs))

    def restart(mut self) raises:
        """A coordinator over what the fake holds that starts now: quiet for 30 seconds after."""
        self.core = _started(self.fake, self.time, self.unix, self.services, self.legacy, self.skew)

    def with_skew(mut self, secs: Int) raises:
        """The coordinator counts a heartbeat skewed past `secs` seconds of the wall clock."""
        self.skew = secs
        self.restart()

    def wall(self) -> UInt64:
        """The coordinator's wall clock now."""
        return UNIX + UInt64(self.time.elapsed_secs())


def _started(
    fake: Fake, time: Time, unix: UnixClock, services: Services, legacy: Optional[String], skew: Int
) raises -> Core[Fake]:
    var ops = OpsStore[Fake].over(fake.copy(), fake.ops()).with_unix(unix.copy())
    var desired = DesiredStore[Fake].over(fake.copy(), fake.desired())
    var verdicts = VerdictFile[Fake].over(fake.copy(), fake.verdicts())
    return Core[Fake](ops^, desired^, verdicts^, time.copy()).with_services(services.copy()).with_legacy_service(
        legacy.copy()
    ).with_skew_after(skew)


def rig_of(var services: Services, var legacy: Optional[String], var fake: Fake = Fake()) raises -> Rig:
    """A rig running `services` over `fake`, its clock at 2000, past the quiet start."""
    var out = Rig(services^, legacy^, fake^)
    out.at(2000)
    return out^


def web_rig(extra: String = "", db_extra: String = "") raises -> Rig:
    """A rig that runs `web` and `db` with no legacy service, its clock at 2000 (`marks_support::rig`)."""
    return rig_of(web_db_services(extra, db_extra), Optional[String]())


def kbf_rig() raises -> Rig:
    """A rig that runs kbf in one stage as the legacy service, its clock at 2000."""
    return rig_of(one_stage_kbf(), Optional[String](String(LEGACY)))


def who(host: String, role_name: String) raises -> Identity:
    """The host `host` of the role `role_name`, as its certificate says."""
    return Identity(id(host), role(role_name))


def hear_apt(mut rig: Rig, identity: Identity, packages: List[String] = List[String]()) raises:
    """Notes that the daemon of `identity` announces `target-v1`, lists `apt` and runs each service the coordinator manages
    and each package of `packages` (those a host group lists) with it, as its heartbeat over gRPC says it
    (`Coordinator::hear_apt`)."""
    var services = List[ProtoServiceBeat]()
    var names = rig.core.services.names()
    for i in range(len(packages)):
        names.append(packages[i].copy())
    for i in range(len(names)):
        services.append(service_beat(names[i], Optional[String](String("apt"))))
    var features = List[String]()
    features.append(String(TARGET_FEATURE))
    var installers = List[String]()
    installers.append(String("apt"))
    _ = rig.core.hear_installers(
        identity.host_id.copy(), heartbeat_request(features^, installers^, services^, Optional[UInt64]())
    )


def heartbeat_native(mut rig: Rig, identity: Identity, var beat: Heartbeat) raises -> Answer:
    """The answer to a heartbeat of a daemon that announces `target-v1` and lists `apt`, over a transport that carries typed
    orders (`Coordinator::heartbeat_native`)."""
    var made = heartbeat_native_typed(rig, identity, beat^)
    return made.answer.copy()


def heartbeat_native_typed(mut rig: Rig, identity: Identity, var beat: Heartbeat) raises -> Answered:
    """`heartbeat_native` with the typed order."""
    var seams = rig.seams.copy()
    return heartbeat_over(rig, seams, identity, beat^)


def heartbeat_over[
    S: Seams
](mut rig: Rig, mut seams: S, identity: Identity, var beat: Heartbeat, packages: List[String] = List[String]()) raises -> Answered:
    """`heartbeat_native_typed` over the seams `seams`, for a daemon that also lists the packages `packages`."""
    var present = False
    for i in range(len(beat.agent_features)):
        if beat.agent_features[i] == String(TARGET_FEATURE):
            present = True
    if not present:
        beat.agent_features.append(String(TARGET_FEATURE))
    hear_apt(rig, identity, packages)
    return heartbeat_with_orders(rig.core, seams, identity.copy(), beat^, TrustedRootSaid())


def beat_of(features: List[String], var services: List[ServiceBeat]) raises -> Heartbeat:
    """A heartbeat of a daemon announcing `features` and listing `services` (`marks_support::beat_of`)."""
    var out = beat("1.0")
    out.agent_features = features.copy()
    out.services = Optional[List[ServiceBeat]](services^)
    return out^


def ask(mut rig: Rig, host: String, role_name: String, var b: Heartbeat) raises -> ServiceReply:
    """The reply to a heartbeat of `host` (role `role_name`) over a transport that carries typed orders
    (`marks_support::ask`)."""
    var made = heartbeat_native_typed(rig, who(host, role_name), b^)
    return made.answer.reply.copy()


def native_stored(body: String) raises -> StoreDesired:
    """The desired state the JSON `body` says."""
    return StoreDesired.parse(body)


def set_native(rig: Rig, service: String, body: String, n: Int = 1, index: Optional[Digest] = Optional[Digest]()) raises:
    """Sets the desired state of `service` from `body` as CI would, with the release whose one platform lists the entry `apt`
    pinned by `digest(n)` (`testutil::set_native`)."""
    var wanted = StoreDesired.parse(body)
    var targets = String('{"linux-x86_64":{"entries":[{"installer":"apt","digest":"', digest(n), '"}]}}')
    var release = Kept.new(parse_document(targets), index.copy())
    _ = rig.core.desired.record_as(service, wanted^, KeepAll(), WriteAsk(), Optional[Kept](release^))
    rig.core.waits.changed()
