# =============================================================================
# testing_ci.mojo -- what the tests of CI's set of the desired state share.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/index_set_support.rs and of the parts of marks_support.rs and testutil.rs a set
# stands on: a world over a registry that holds `komira`, running `web` and `db`, whose allow-list (the testkit's, written out
# here so that this library does not depend on the testkit) admits CI's run for `web` and `db`; a verified token of that run; the
# text of a release index, a set that carries it with its SHA-256, and CI's set of a body. It is a public module, since a test file
# cannot import a sibling test file.
#
# Differences from the Rust: CI's set takes the verified token (`set_desired_verified`), which the tests of the check of the token
# itself (test_ci_token.mojo) mint and verify; the state a refused set must leave is the world's `state()`, where the Rust compares
# the bytes of the state file and the ops file.
# =============================================================================

from hostkeeper_oidc import AllowList, Verified

from hostkeeper_coordinator_store.write_record import WriteAsk

from hostkeeper_decide.testing import digest as package_digest

from hostkeeper_coordinator_fleet.releases import sha256_hex

from hostkeeper_proto.release import TargetList
from hostkeeper_wire import Version

from hostkeeper_coordinator_groups.service_ci import set_desired_in, set_desired_verified
from hostkeeper_coordinator_groups.group_seams import GroupSeams
from hostkeeper_coordinator_groups.testing import FakeEnrolled, operator
from hostkeeper_coordinator_groups.service_errors import SetError
from hostkeeper_coordinator_groups.service_set import SetOutcome, Setter
from hostkeeper_coordinator_groups.testing_host_groups import World
from hostkeeper_coordinator_groups.testing_services import farm, restart
from hostkeeper_coordinator_groups.trusted_match import import_allow_list

comptime ISSUER: StaticString = "https://token.example"
comptime AUDIENCE: StaticString = "hostkeeper-test"
comptime WORKFLOW: StaticString = "example-org/example-repo/.github/workflows/ci-check.yml@refs/heads/main"
"""The `job_workflow_ref` of the run CI's token names."""
comptime WORKFLOW_REF: StaticString = "example-org/example-repo/.github/workflows/deploy.yml@refs/heads/main"
"""The `workflow_ref` of the run: the workflow that started it."""
comptime WEB: StaticString = "web"


def all_platforms() -> List[Tuple[String, Int]]:
    """The three platforms of an index, each with the number `package_digest` makes its package digest of."""
    var out = List[Tuple[String, Int]]()
    out.append((String("linux-x86_64"), 1))
    out.append((String("linux-arm64"), 2))
    out.append((String("macos-arm64"), 3))
    return out^


def allow_list_text(extra: String = "") -> String:
    """The allow-list of the testkit's issuer and its first run: repository 4242, the workflow `WORKFLOW`, the ref
    `refs/heads/main`, the environment `canary`; it names the packages `web` and `db` and `extra`'s lines."""
    var text = String('\n[remote_operator]\nissuer = "', ISSUER, '"\n')
    text += String('audience = "', AUDIENCE, '"\nrepository_id = "4242"\nrepository = "example-org/example-repo"\n')
    text += String('job_workflow_ref = ["', WORKFLOW, '"]\nrefs = ["refs/heads/main"]\nenvironments = ["canary"]\n')
    return text + 'services = ["web", "db"]\n' + extra


def allow_list(extra: String = "") raises -> AllowList:
    return AllowList.parse(allow_list_text(extra))


def trust(mut world: World, extra: String = "") raises:
    """Gives the coordinator the trusted publishers the allow-list of `allow_list_text` stands for, and no legacy service."""
    world.rig.c.listed_publishers = import_allow_list(allow_list(extra), Optional[String]())
    world.rig.c.core.legacy = Optional[String]()


def ci_world() raises -> World:
    """A world at 2000 s over a registry that holds `komira`, running `web` and `db`, whose CI is trusted as `trust` says."""
    var world = farm()
    trust(world)
    return world^


def verified_run() -> Verified:
    """What the verifier answers for the token CI sends: the run the allow-list admits."""
    return Verified(
        String("jti-0"),
        String(WORKFLOW),
        Optional[String]("refs/heads/main"),
        Optional[String]("0123456789abcdef0123456789abcdef01234567"),
        Optional[String]("example-org/example-repo"),
        String("4242"),
        Optional[String](String(WORKFLOW_REF)),
        Optional[String]("canary"),
        0,
        Optional[List[String]](),
        Optional[List[String]](),
    )


def index_text(service: String, version: String, packages: List[Tuple[String, Int]]) -> String:
    """The text of an index of `service` at `version` that lists, for each of `packages`, the package whose digest is
    `package_digest` of its number. The coordinator does not read it, so it is any text that differs with its arguments."""
    var listed = String()
    for i in range(len(packages)):
        if i > 0:
            listed += ","
        listed += String(
            '{"bytes":4096,"platform":"', packages[i][0], '","sha256":"', package_digest(packages[i][1]), '"}'
        )
    return String('{"packages":[', listed, '],"service":"', service, '","version":"', version, '"}')


def sha(text: String) -> String:
    """The SHA-256 of `text`, in lower-case hex."""
    return sha256_hex(List[UInt8](text.as_bytes()))


def quoted(text: String) -> String:
    """`text` as a JSON string (the texts of these tests need no more than their quotes and backslashes escaped)."""
    return String('"', text.replace("\\", "\\\\").replace('"', '\\"'), '"')


def index_body(service: String, version: String, text: String, digest_of_text: String) -> String:
    """The body of a set of `service` at `version` that names the index `text` and its digest `digest_of_text`."""
    return String(
        '{"service":"',
        service,
        '","version":"',
        version,
        '","min_up":{"storage":0,"frontend":0},"release_index":',
        quoted(text),
        ',"release_index_digest":"',
        digest_of_text,
        '"}',
    )


def digest_body(service: String, version: String, n: Int) -> String:
    """The body of a set of `service` at `version` over the package digest `package_digest` `n`."""
    return String('{"service":"', service, '","version":"', version, '","release_digest":"', package_digest(n), '"}')


def try_set(world: World, body: String) raises SetError -> SetOutcome:
    """CI's set of `body`, as the run `verified_run` makes it."""
    var seams = world.seams.copy()
    return set_desired_verified(world.rig.c, seams, verified_run(), body)


def set_digest(world: World, service: String, version: String, n: Int) raises SetError:
    """Sets `service` at `version` over the package digest `package_digest` `n`."""
    _ = try_set(world, digest_body(service, version, n))


def set_index(world: World, service: String, version: String, packages: List[Tuple[String, Int]]) raises SetError -> String:
    """CI sets `service` at `version` over the index that lists `packages`; the SHA-256 of the index."""
    var text = index_text(service, version, packages)
    var digest = sha(text)
    _ = try_set(world, index_body(service, version, text, digest))
    return digest^


def restart_ci(mut world: World) raises:
    """A coordinator over what the store committed that runs `web` and `db` and trusts CI as `trust` says: a start again."""
    restart(world)
    trust(world)


def operator_sets(
    mut world: World, body: String, ask: WriteAsk = WriteAsk(), named: String = String()
) raises SetError -> SetOutcome:
    """The operator's set of `body` in the group `named` (none: empty), with no release targets."""
    var seams: GroupSeams[FakeEnrolled]
    try:
        seams = world.group_seams()
    except:
        raise SetError(SetError.STORE)
    return set_desired_in(
        world.rig.c,
        seams,
        Setter.of_operator(operator()),
        body,
        ask,
        Optional[Dict[String, TargetList]](),
        named,
    )


def wanted(world: World, group: String, package: String) -> Optional[Version]:
    """The version `package` is set to in `group`, if it is."""
    var held = world.rig.c.core.desired.held_copy().host_groups.groups.get(group)
    if not held:
        return Optional[Version]()
    var entry = held.value().desired.get(package)
    if not entry:
        return Optional[Version]()
    return Optional[Version](entry.value().version.copy())


def sets_with(
    mut world: World, setter: Setter, body: String, targets: Optional[Dict[String, TargetList]], ask: WriteAsk = WriteAsk()
) raises SetError -> SetOutcome:
    """`setter`'s set of `body` with the release `targets` (none: no release), in no group."""
    var seams: GroupSeams[FakeEnrolled]
    try:
        seams = world.group_seams()
    except:
        raise SetError(SetError.STORE)
    return set_desired_in(world.rig.c, seams, setter, body, ask, targets, String())
