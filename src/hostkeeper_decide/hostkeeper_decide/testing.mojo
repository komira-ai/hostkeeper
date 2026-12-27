# =============================================================================
# testing.mojo -- the builders the tests of the decision share.
# =============================================================================
#
# The port of the helpers of crates/hostkeeper-coordinator/src/testutil.rs that the decision's tests
# use: `LEGACY`, `role`, `KBF_ENTRY`, `TIERSTORE_ENTRY`, `kbf_services`, `with_kbf`, `kbf_def`,
# `version`, `id`, `secs`, `beat`, `unhealthy`, `updating`, `last`, `desired`, `fleet`, and `native`
# (a copy of a fleet picked by native releases), with `native_targets`, `apt_entry` and `digest` of
# marks_support.rs and releases_tests.rs. It is a public module, since a test file cannot import a
# sibling test file. The decision wrappers `decide`, `decide_in`, `decide_why` and `decide_marked` of
# testutil.rs are here too: each takes the fleet of the test, makes it picked by `native` releases for the
# desired states it is given, and hands it to `hostkeeper_decide.decide`. A builder that parses raises, as
# the Rust builder's `expect` would abort. The two rollout files are the text of the recorded fixtures
# (crates/hostkeeper-coordinator/tests/fixtures/recorded), which test_model.mojo holds them to.
# =============================================================================

from hostkeeper_wire import (
    Health,
    HostId,
    Heartbeat,
    Outcome,
    Platform,
    Reply,
    RoleName,
    UpdateResult,
    Version,
)

from hostkeeper_decide.consts import FORCE_ROLLBACK_FEATURE, QUIET_START, TARGET_FEATURE
from hostkeeper_decide.decide import decide_in as _decide_in
from hostkeeper_decide.decide import decide_marked as _decide_marked
from hostkeeper_decide.decide import decide_why as _decide_why
from hostkeeper_decide.decide_types import Decision
from hostkeeper_decide.desired import Desired, RoleLimits
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Node
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.picks_state import Heard, PickEntry, Release
from hostkeeper_decide.services import ServiceDef, Services, ServicesError

comptime LEGACY: StaticString = "kbf"
"""The legacy service of the unit tests: the one kbf's coordinator had built in, now plain data."""

comptime KBF_ENTRY: StaticString = """# kbf's own service as an entry of a rollout file (the coordinator's --rollout-file). It was
# built in to the coordinator that kbf shipped; here it is plain data like any other service.
#
# kbf's four roles. What kbf's definition also said, that a frontend is never the last one up
# and waits for every other role, and that a desired state names its `min_up` keys, is not a
# rollout setting any more: the coordinator decides on no order of roles and no number of hosts
# up.

[[service]]
name = "kbf"
roles = ["frontend", "storage", "daemon", "mac-daemon"]
"""
"""The recorded kbf entry of a rollout file (tests/fixtures/recorded/kbf.services.toml)."""

comptime TIERSTORE_ENTRY: StaticString = """# tierstore as a service of the coordinator. An entry of a rollout file: appended to the file
# named by --rollout-file (after kbf's own entry), it makes tierstore a service the coordinator
# rolls to the hosts of the storage role.
#
# The first host goes alone, and no other starts until it has beaten healthy three times at the
# new version; one host updates at a time. A release that fails after its commit on two hosts is
# rolled back by the coordinator to the last version that converged and baked.

[[service]]
name = "tierstore"
roles = ["storage"]
bake_beats = 3
canary = { count = 1 }
rollback = "automatic"
rollback_after_failed = { percent = 25, min_hosts = 2 }
install_when_absent = false

[service.selector]
roles = ["storage"]
"""
"""The recorded tierstore entry of a rollout file (tests/fixtures/recorded/tierstore.services.toml)."""


def role(name: String) raises -> RoleName:
    """The role `name` (a `RoleName`: roles are open)."""
    return RoleName.parse(name)


def version(text: String) raises -> Version:
    """The version `text`."""
    return Version.parse(text)


def id(text: String) raises -> HostId:
    """The host id `text`."""
    return HostId.parse(text)


def secs(n: Int) -> Int:
    """`n` seconds."""
    return n


def kbf_services() raises -> Services:
    """The services of the recorded kbf definition alone."""
    return Services.parse(String(KBF_ENTRY))


def with_kbf(text: String) raises -> Services:
    """The services of the recorded kbf entry followed by the entries of `text`."""
    return Services.parse(String(KBF_ENTRY) + "\n" + text)


def kbf_def() raises -> ServiceDef:
    """The recorded kbf definition."""
    return kbf_services().get(String(LEGACY)).value().copy()


def beat(running: String) raises -> Heartbeat:
    """A healthy heartbeat of a host running `running`, not updating, with no update behind it."""
    return Heartbeat(Platform.LINUX_X86_64, version(running), Health.HEALTHY)


def unhealthy(var b: Heartbeat) -> Heartbeat:
    """`b`, unhealthy."""
    b.health = Health.UNHEALTHY
    return b^


def updating(var b: Heartbeat, target: String) raises -> Heartbeat:
    """`b`, updating to `target`."""
    b.updating = Optional[Version](version(target))
    return b^


def last(var b: Heartbeat, target: String, outcome: Outcome) raises -> Heartbeat:
    """`b`, with an update to `target` that ended in `outcome` behind it."""
    b.last_update = Optional[UpdateResult](UpdateResult(version(target), outcome))
    return b^


def desired(target: String, storage: Int, frontend: Int) raises -> Desired:
    """A desired state: version `target`, the default limits, `storage` and `frontend` hosts that must stay up."""
    var roles = List[String]()
    roles.append("storage")
    roles.append("frontend")
    var counts = List[Int]()
    counts.append(storage)
    counts.append(frontend)
    return Desired(version(target), RoleLimits.max_updating_default(), RoleLimits.from_pairs(roles, counts))


struct HostSpec(Copyable, Movable):
    """A host a test puts in a fleet: its name, its role and its heartbeat."""

    var name: String
    var role: String
    var beat: Heartbeat

    def __init__(out self, name: String, role: String, var beat: Heartbeat):
        self.name = name.copy()
        self.role = role.copy()
        self.beat = beat^


def fleet(seen: Int, hosts: List[HostSpec]) raises -> Fleet:
    """A fleet started at time zero whose hosts all heartbeated at `seen`, for the legacy service."""
    var out = Fleet(0, QUIET_START)
    for i in range(len(hosts)):
        out.record_named_in(String(LEGACY), id(hosts[i].name), hosts[i].role, hosts[i].beat.copy(), seen)
    return out^


def _hex(digit: Int) -> String:
    if digit < 10:
        return chr(48 + digit)
    return chr(87 + digit)


def digest(n: Int) -> String:
    """A package digest: 64 lower-case hex characters, the two of `n` repeated."""
    var pair = _hex((n // 16) % 16) + _hex(n % 16)
    var out = String()
    for _ in range(32):
        out += pair
    return out^


def apt_entry(n: Int) -> PickEntry:
    """The native `apt` entry pinned by the digest `digest(n)`: a repository entry of `komira-testing`."""
    var entry = PickEntry(String("apt"), digest(n))
    entry.repository = Optional[String]("komira-testing")
    return entry^


def native_release(n: Int) -> Release:
    """The release whose every platform lists one `apt` entry, pinned by the digest `digest(n)`."""
    var release = Release()
    var platforms = List[String]()
    platforms.append("linux-x86_64")
    platforms.append("linux-arm64")
    platforms.append("macos-arm64")
    for i in range(len(platforms)):
        var entries = List[PickEntry]()
        entries.append(apt_entry(n))
        release.targets.put(platforms[i], entries^)
    return release^


struct _Heard(Copyable, Movable):
    """What `native` learns of a host from its records: the first record's role, platform and time, and the services
    it has a record of."""

    var role: String
    var platform: Platform
    var seen: Int
    var names: List[String]

    def __init__(out self, role: String, platform: Platform, seen: Int):
        self.role = role.copy()
        self.platform = platform
        self.seen = seen
        self.names = List[String]()


def native(fleet: Fleet, wants: SMap[Desired]) raises -> Fleet:
    """A copy of `fleet` that is picked by native releases: each host it holds a word of, for the services of `wants`
    and the legacy service, is a node whose daemon announces `target-v1` and `force-rollback-v1`, lists `apt` and runs
    each of those services with it, and each desired version of `wants` has a release that lists one `apt` entry per
    platform."""
    var out = fleet.copy()
    var services = wants.keys()
    var has_legacy = False
    for i in range(len(services)):
        if services[i] == String(LEGACY):
            has_legacy = True
    if not has_legacy:
        services.append(String(LEGACY))
    var heard = SMap[_Heard]()
    for i in range(len(services)):
        var records = fleet.hosts_of(services[i])
        for j in range(len(records)):
            var key = records[j].id.as_str()
            var seen = heard.get(key)
            if not seen:
                seen = Optional[_Heard](_Heard(records[j].host.role, records[j].host.beat.platform, records[j].host.seen))
            var kept = seen.take()
            kept.names.append(services[i])
            heard.put(key, kept^)
    for i in range(len(wants)):
        out.picks.keep_one(wants.key_at(i), wants.value_at(i).version, native_release(1))
    for i in range(len(heard)):
        var host = HostId.parse(heard.key_at(i))
        var info = heard.value_at(i)
        var node = Node(info.role, info.platform, info.seen)
        for j in range(len(info.names)):
            node.announced.put(info.names[j], Health.HEALTHY)
        var known = fleet.node(host)
        if known:
            node = known.take()
        var features = List[String]()
        for j in range(len(node.features)):
            if node.features[j] != String(TARGET_FEATURE) and node.features[j] != String(FORCE_ROLLBACK_FEATURE):
                features.append(node.features[j])
        features.append(String(TARGET_FEATURE))
        features.append(String(FORCE_ROLLBACK_FEATURE))
        node.features = features^
        var running = SMap[String]()
        for j in range(len(info.names)):
            running.put(info.names[j], String("apt"))
        var listed = List[String]()
        listed.append("apt")
        var said = Heard.of(listed^, running^)
        out.picks.hear(host.as_str(), said.take())
        out.note_node(host, node^)
    return out^


def decide(want: Desired, fleet: Fleet, id: HostId, now: Int) raises -> Reply:
    """What to tell the legacy-service host `id` at `now`, when the recorded kbf definition is the only service. The
    hosts are daemons of `native`."""
    var all = SMap[Desired]()
    all.put(String(LEGACY), want.copy())
    return decide_in(kbf_services(), all, String(LEGACY), fleet, id, now)


def decide_in(
    services: Services, wants: SMap[Desired], service: String, fleet: Fleet, id: HostId, now: Int
) raises -> Reply:
    """`hostkeeper_decide.decide.decide_in` over the hosts of `native` for `wants`."""
    return _decide_in(services, wants, service, native(fleet, wants), id, now)


def decide_why(
    services: Services, wants: SMap[Desired], service: String, fleet: Fleet, id: HostId, now: Int
) raises -> Decision:
    """`hostkeeper_decide.decide.decide_why` over the hosts of `native` for `wants`."""
    return _decide_why(services, wants, service, native(fleet, wants), id, now)


def decide_marked(
    services: Services,
    wants: SMap[Desired],
    bad: List[Version],
    service: String,
    fleet: Fleet,
    id: HostId,
    now: Int,
) raises -> Decision:
    """`hostkeeper_decide.decide.decide_marked` over the hosts of `native` for `wants`."""
    return _decide_marked(services, wants, bad, service, native(fleet, wants), id, now)
