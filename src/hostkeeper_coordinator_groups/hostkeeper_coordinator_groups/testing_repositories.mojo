# =============================================================================
# testing_repositories.mojo -- what the tests of the repositories' rows share.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/repositories_support.rs and of the origin the Rust tests serve in process
# (repository_origin_support.rs): repositories that pass `check_repository`, with keyrings built by hand (one public key packet of
# a version 4 key each, whose fingerprint the keyring says); a credential file written with mode 0600; a fake that holds `komira`
# at generation 0 (what `Fake::seed_komira` does: the registry an `Add` of it leaves); a rig that runs `web` and `db` over it;
# and `FakeOrigin`, an `Origin` that answers what the test put at each path and keeps what it was asked.
#
# The repositories, `komira`, its descriptor and the entries of a service are the fleet's `testing_releases` (it is a public
# module, since a test file cannot import a sibling test file); this module adds what the Rust's `repositories_support` has
# beyond them.
#
# Differences from the Rust: the origin is the `Origin` seam answering bytes by path, not a TLS server over an in-memory stream
# (the client's own reads are tested in test_origin_https.mojo); a path the test did not put answers 404.
# =============================================================================

from libc.at_calls import at_cwd, fchmodat

from hostkeeper_proto.agent import HeartbeatRequest, RepositoriesReport, RepositorySet, RepositoryRefusal
from hostkeeper_proto.agent import ServiceBeat as ProtoServiceBeat
from hostkeeper_wire import Heartbeat, HostId, Identity, ServiceBeat

from hostkeeper_proto.release import Repository
from hostkeeper_proto.repositories import (
    AddRepositoryRequest,
    DiscoverRepositoryRequest,
    Discovery,
    GetRepositoryRequest,
    HostRepositories,
    ListRepositoriesRequest,
    ListRepositoriesResponse,
    PutRepositoryRequest,
    PutRepositoryResponse,
    RegisteredRepository,
    RemoveRepositoryRequest,
)

from hostkeeper_release.keyring import keyring_keys
from hostkeeper_release.registry_files import repositories_digest
from hostkeeper_release.registry import ACCESS_HOSTS

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.desired import Held
from hostkeeper_coordinator_store.ops_state import Exclusion
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.repositories import Kept, Registry

from hostkeeper_decide.consts import TARGET_FEATURE

from hostkeeper_coordinator_fleet.heartbeat import heartbeat_with_orders
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_fleet.seams import NoSeams, Seams
from hostkeeper_coordinator_fleet.testing import beat_of, heartbeat_request, runs, web_db_services, who
from hostkeeper_coordinator_fleet.testing_releases import komira_added, repository

from hostkeeper_coordinator_groups.operator_repositories import RepositoriesRefused, repositories_get, repositories_list, repositories_put
from hostkeeper_coordinator_groups.origin_url import OriginUrl
from hostkeeper_coordinator_groups.seams import Origin, ReadError
from hostkeeper_coordinator_groups.testing import GroupsRig, caller
from hostkeeper_coordinator_groups.repository_push import hear_repositories, repository_set, show_repositories
from hostkeeper_coordinator_groups.testing_inventory import blank_host
from hostkeeper_coordinator_groups.repository_report import FEATURE
from hostkeeper_coordinator_groups.testing_host_groups import hear_installers
from hostkeeper_coordinator_groups.testing_prerequisites import Scratch

comptime BASE: StaticString = "https://origin.example.com"
"""The base URL of the origin the discovery tests read."""

comptime REASON: StaticString = "the first repository"
"""The reason the tests' calls give."""

comptime SECRET: StaticString = "Bearer s3cret-token-value"
"""The credential line the private tests write to a file."""


def keyring(seed: UInt8) -> List[UInt8]:
    """A keyring of one public key whose body is made from `seed`."""
    var out = List[UInt8]()
    out.append(0xC6)
    out.append(14)
    out.append(4)
    out.append(0)
    out.append(0)
    out.append(0)
    out.append(1)
    out.append(22)
    for _ in range(8):
        out.append(seed)
    return out^


def keyring_of_size(seed: UInt8, size: Int) -> List[UInt8]:
    """A keyring of one public key, `size` bytes long (at least 12), the new packet format's five-byte length, its body made
    from `seed`."""
    var length = size - 6
    var out = List[UInt8]()
    out.append(0xC6)
    out.append(255)
    out.append(UInt8((length >> 24) & 0xFF))
    out.append(UInt8((length >> 16) & 0xFF))
    out.append(UInt8((length >> 8) & 0xFF))
    out.append(UInt8(length & 0xFF))
    out.append(4)
    out.append(0)
    out.append(0)
    out.append(0)
    out.append(1)
    out.append(22)
    for _ in range(length - 6):
        out.append(seed)
    return out^


def keyring_with_subkey(seed: UInt8, subkey: UInt8) -> List[UInt8]:
    """A keyring of the key of `seed` and one subkey made from `subkey` (a public subkey packet, tag 14)."""
    var out = keyring(seed)
    var packet = keyring(subkey)
    packet[0] = 0xCE
    out.extend(packet^)
    return out^


def fingerprint(ring: List[UInt8]) raises -> String:
    """The fingerprint of the one key of `ring`."""
    return keyring_keys(ring)[0].fingerprint.copy()


def private(name: String, uri: String, suites: List[String], seed: UInt8, credential_file: String) raises -> Repository:
    """A private repository `name` at `uri` with `suites` (the groups it serves), the key of `seed`, and the credential file at
    `credential_file`."""
    var out = repository(name, uri, suites, seed)
    out.access = String(ACCESS_HOSTS)
    out.credential_file = credential_file.copy()
    return out^


def credential_in(mut scratch: Scratch, name: String, text: String) raises -> String:
    """Writes `text` to the file `name` of `scratch` with mode 0600 and answers its path."""
    var path = scratch.write(name, text)
    fchmodat(at_cwd(), path, 0o600)
    return path^


def names_of(*of: String) -> List[String]:
    """The names as a list."""
    var out = List[String]()
    for name in of:
        out.append(String(name))
    return out^


def seeded_fake() raises -> Fake:
    """A fake whose registry holds `komira` (the key of seed 1, with its descriptor) at generation 0, as an `Add` of it leaves."""
    var held = Held()
    var entries = OrderedMap[Kept]()
    _ = entries.insert(String("komira"), Kept(komira_added(1), 0))
    held.repositories = Registry.new(0, entries^)
    return Fake.holding_desired(held^)


def rig_on(fake: Fake, extra: String = "") raises -> GroupsRig:
    """A rig over `fake` running `web` (with `extra` lines of its definition) and `db`, its clock at 2000, past the quiet
    start."""
    var rig = GroupsRig(fake.copy())
    rig.c.core.services = web_db_services(extra)
    rig.at(2000)
    return rig^


struct Reply(Copyable, Movable):
    """What the origin answers for a path."""

    comptime BODY: UInt8 = 0
    """200 with this body."""
    comptime STATUS: UInt8 = 1
    """This status and no body."""
    comptime FAILS: UInt8 = 2
    """The read fails this way."""

    var path: String
    var kind: UInt8
    var body: List[UInt8]
    var status: Int
    var failure: ReadError

    def __init__(out self, path: String, var body: List[UInt8]):
        self.path = path.copy()
        self.kind = Self.BODY
        self.body = body^
        self.status = 200
        self.failure = ReadError(ReadError.HTTP)

    def __init__(out self, path: String, status: Int):
        self.path = path.copy()
        self.kind = Self.STATUS
        self.body = List[UInt8]()
        self.status = status
        self.failure = ReadError(ReadError.HTTP)

    def __init__(out self, path: String, failure: ReadError):
        self.path = path.copy()
        self.kind = Self.FAILS
        self.body = List[UInt8]()
        self.status = 0
        self.failure = failure.copy()


struct FakeOrigin(Origin, Movable):
    """An origin that answers what was put at each target path (`/x`: the path under the base, after the host) and keeps every
    request it heard: `<authority><target>`, with the credential line it was sent and the bounds of the read."""

    var replies: List[Reply]
    var heard: List[String]
    var credentials: List[Optional[String]]
    var maxes: List[Int]
    var withins: List[Int]

    def __init__(out self):
        self.replies = List[Reply]()
        self.heard = List[String]()
        self.credentials = List[Optional[String]]()
        self.maxes = List[Int]()
        self.withins = List[Int]()

    def serve(mut self, target: String, var body: List[UInt8]):
        """From now on answers 200 with `body` for `target`."""
        self._put(Reply(target, body^))

    def serve_text(mut self, target: String, text: String):
        """From now on answers 200 with `text` for `target`."""
        var body = List[UInt8]()
        for b in text.as_bytes():
            body.append(b)
        self._put(Reply(target, body^))

    def answer_status(mut self, target: String, status: Int):
        """From now on answers `status` with no body for `target`."""
        self._put(Reply(target, status))

    def fail_with(mut self, target: String, why: ReadError):
        """From now on the read of `target` fails with `why`."""
        self._put(Reply(target, why))

    def _put(mut self, var reply: Reply):
        for i in range(len(self.replies)):
            if self.replies[i].path == reply.path:
                self.replies[i] = reply^
                return
        self.replies.append(reply^)

    def get(
        mut self,
        origin: OriginUrl,
        path: String,
        authorization: Optional[String],
        max_bytes: Int,
        within_secs: Int,
    ) raises ReadError -> List[UInt8]:
        var target = origin.target(path)
        self.heard.append(origin.authority() + target)
        self.credentials.append(authorization.copy())
        self.maxes.append(max_bytes)
        self.withins.append(within_secs)
        for i in range(len(self.replies)):
            if self.replies[i].path == target:
                if self.replies[i].kind == Reply.FAILS:
                    raise self.replies[i].failure.copy()
                if self.replies[i].kind == Reply.STATUS:
                    raise ReadError.status(self.replies[i].status)
                if len(self.replies[i].body) > max_bytes:
                    raise ReadError.too_large(max_bytes)
                return self.replies[i].body.copy()
        raise ReadError.status(404)

    def sent_any_credential(self) -> Bool:
        """Whether any request carried a credential line."""
        for i in range(len(self.credentials)):
            if self.credentials[i]:
                return True
        return False


# ---- the calls ------------------------------------------------------------------------------------


def put_of(repository: Repository) -> PutRepositoryRequest:
    """A `Put` of `repository` with the reason `REASON`."""
    return PutRepositoryRequest(Optional[Repository](repository.copy()), String(REASON))


def get_of(name: String) -> GetRepositoryRequest:
    """A `Get` of `name`."""
    return GetRepositoryRequest(name.copy())


def remove_of(name: String) -> RemoveRepositoryRequest:
    """A `Remove` of `name` for the reason `retired`."""
    return RemoveRepositoryRequest(name.copy(), String("retired"))


def put(rig: GroupsRig, repository: Repository) raises RepositoriesRefused -> PutRepositoryResponse:
    """A `Put` of `repository` by the operator."""
    return repositories_put(rig.c, caller(), put_of(repository))


def list_all(rig: GroupsRig) raises RepositoriesRefused -> ListRepositoriesResponse:
    """A `List` by the operator."""
    return repositories_list(rig.c, caller(), ListRepositoriesRequest())


def registered(rig: GroupsRig, name: String) raises RepositoriesRefused -> RegisteredRepository:
    """The repository `name` as `Get` answers it."""
    return repositories_get(rig.c, caller(), get_of(name)).repository.value().copy()


struct Standing(Copyable, Movable):
    """What a refused call must leave as it was: the registry the store holds and how many audit lines it holds."""

    var registry: Registry
    var lines: Int

    def __init__(out self, var registry: Registry, lines: Int):
        self.registry = registry^
        self.lines = lines

    def same_as(self, other: Self) -> Bool:
        return self.registry == other.registry and self.lines == other.lines


def state_of(fake: Fake) -> Standing:
    """The registry the store holds and the number of its audit lines."""
    return Standing(fake.desired().repositories.copy(), len(fake.audit()))


# ---- the origin of a repository ----------------------------------------------------------------


def descriptor_text(print: String, channels: String = '"testing","stable"') -> String:
    """The descriptor of a repository holding the key `print`: apt under `apt` with the keyring at `apt/key.gpg`, the macOS
    installers of `hello` from the directory `tools`, and the channels `channels` (a list of JSON strings)."""
    return (
        String('{"version":1,"name":"origin","description":"an origin","channels":[')
        + channels
        + '],"key":{"keyring":"apt/key.gpg","fingerprints":["'
        + print
        + '"]},"formats":{"apt":{"path":"apt","components":["main"],"architectures":["amd64"]},'
        + '"macos-pkg":{"path":"pkg","platforms":["macos-arm64"],"packages":{"hello":{"dir":"tools"}}}}}'
    )


def serve_repository(mut origin: FakeOrigin, seed: UInt8) raises:
    """Makes `origin` serve the repository of the key of `seed`: its descriptor and its keyring."""
    origin.serve_text(String("/hostkeeper-repository.json"), descriptor_text(fingerprint(keyring(seed))))
    origin.serve(String("/apt/key.gpg"), keyring(seed))


def discover_of(base: String, access: String = "", credential_file: String = "") -> DiscoverRepositoryRequest:
    """A `Discover` of the repository at `base`."""
    return DiscoverRepositoryRequest(base.copy(), access.copy(), credential_file.copy())


def add_of(name: String, found: Discovery, access: String = "", credential_file: String = "") -> AddRepositoryRequest:
    """The `Add` that confirms what `found` showed, under `name`."""
    return AddRepositoryRequest(
        name.copy(),
        String(BASE),
        access.copy(),
        credential_file.copy(),
        found.descriptor_sha256.copy(),
        found.fingerprints.copy(),
        String("add it"),
    )


# ---- the hosts ---------------------------------------------------------------------------------


def report(generation: UInt64, digest: String) -> RepositoriesReport:
    """A report of the set of `generation` and `digest`, refusing none."""
    return RepositoriesReport(generation, digest.copy(), Optional[RepositoryRefusal]())


def refusal(digest: String, reason: String) -> RepositoryRefusal:
    """A refusal of the set of `digest` at generation 1, for `reason`."""
    return RepositoryRefusal(1, digest.copy(), reason.copy())


def refusing(refused: RepositoryRefusal) -> RepositoriesReport:
    """A report of no set in force that refused `refused`."""
    return RepositoriesReport(0, String(), Optional[RepositoryRefusal](refused.copy()))


def hex(c: String) -> String:
    """`c` 64 times."""
    return c * 64


def said(repositories: Optional[RepositoriesReport]) -> HeartbeatRequest:
    """A heartbeat over gRPC of a daemon that announces `repositories-v1` and says `repositories`."""
    var out = heartbeat_request(
        names_of(String(FEATURE)), List[String](), List[ProtoServiceBeat](), Optional[UInt64]()
    )
    out.repositories = repositories.copy()
    return out^


def ask_over[
    S: Seams
](
    rig: GroupsRig,
    mut seams: S,
    host: String,
    role_name: String,
    var beat: Heartbeat,
    packages: List[String] = List[String](),
) raises:
    """The heartbeat `beat` of the host `host` (role `role_name`), from a daemon that announces `target-v1` and lists `apt` for
    each service of the rollout file and each of `packages`, over `seams`."""
    var identity = who(host, role_name)
    var present = False
    for i in range(len(beat.agent_features)):
        if beat.agent_features[i] == String(TARGET_FEATURE):
            present = True
    if not present:
        beat.agent_features.append(String(TARGET_FEATURE))
    var listed = rig.c.core.services.names()
    for i in range(len(packages)):
        listed.append(packages[i].copy())
    hear_installers(rig.c.core, identity, listed, names_of(String(TARGET_FEATURE)))
    _ = heartbeat_with_orders(rig.c.core, seams, identity^, beat^, TrustedRootSaid())


def ask(rig: GroupsRig, host: String, role_name: String, var beat: Heartbeat) raises:
    """`ask_over` with no seams."""
    var seams = NoSeams()
    ask_over(rig, seams, host, role_name, beat^)


def beat_running(*services: String) raises -> Heartbeat:
    """A heartbeat of a daemon that announces `heartbeat-v2` and `repositories-v1` and runs each of `services` at 1.0."""
    var running = List[ServiceBeat]()
    for name in services:
        running.append(runs(String(name), "1.0"))
    return beat_of(names_of("heartbeat-v2", String(FEATURE)), running^)


def beats_as(
    rig: GroupsRig, host: String, role_name: String, features: List[String], services: List[String]
) raises:
    """The host `host` of the role `role_name` heartbeats with `features`, runs `services`, and says it holds no set."""
    var request = heartbeat_request(features.copy(), List[String](), List[ProtoServiceBeat](), Optional[UInt64]())
    hear_repositories(rig.c, who(host, role_name), request)
    var running = List[ServiceBeat]()
    for i in range(len(services)):
        running.append(runs(services[i], "1.0"))
    var all = names_of("heartbeat-v2")
    all.extend(features.copy())
    ask(rig, host, role_name, beat_of(all^, running^))


def beats(rig: GroupsRig) raises:
    """The host `d1` of the role `daemon` heartbeats: it announces `repositories-v1` among the features of its heartbeat and runs
    `web` and `db`; nothing is said over gRPC."""
    ask(rig, "d1", "daemon", beat_running("web", "db"))


def beats_saying(rig: GroupsRig, says: Optional[RepositoriesReport]) raises:
    """`beats`, after the daemon said `says` over gRPC (none: it announced the feature and reported nothing)."""
    hear_repositories(rig.c, who("d1", "daemon"), said(says.copy()))
    beats(rig)


def digest_of(*of: Repository) -> String:
    """The digest of the set of `of`."""
    var all = List[Repository]()
    for entry in of:
        all.append(entry.copy())
    return repositories_digest(all)


def exclude(rig: GroupsRig, service: String, node_id: String) raises:
    """An operator's exclusion of the host `node_id` from `service`."""
    var open = rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
    open.state.excluded.append(Exclusion(service.copy(), node_id.copy(), String("gone")))
    var entry = AuditEntry.new("operator", "exclude")
    entry.service = Optional[String](service.copy())
    entry.node_id = Optional[String](node_id.copy())
    _ = rig.c.core.ops.land(open^, entry^)


def put_private(rig: GroupsRig, mut scratch: Scratch, var repository: Repository) raises:
    """Puts `repository` as the operator; a private one gets a credential file made for it."""
    if repository.access == String(ACCESS_HOSTS):
        repository.credential_file = credential_in(scratch, repository.name + "-credential", "Bearer x")
    _ = put(rig, repository^)


def shown_over[S: Seams](rig: GroupsRig, seams: S, node: String) raises -> Optional[HostRepositories]:
    """What `Hosts.Get` shows of the repositories of the host `node`, over `seams`."""
    var host = blank_host(node)
    var state = rig.c.core.fleet_state()
    show_repositories(rig.c, seams, state.fleet, HostId.parse(node), host)
    return host.repositories.copy()


def shown_of(rig: GroupsRig, node: String) raises -> Optional[HostRepositories]:
    """`shown_over` with no seams."""
    return shown_over(rig, NoSeams(), node)


def set_for(rig: GroupsRig, host: String) raises -> Optional[RepositorySet]:
    """The set the answer to a heartbeat of `host` carries, if it carries one."""
    var seams = NoSeams()
    return repository_set(rig.c, seams, HostId.parse(host))
