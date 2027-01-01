# =============================================================================
# test_trusted_match.mojo -- the trusted publishers of a package: the entries the allow-list file stands for, the entries the
# operations state holds instead, and which run of CI an entry admits.
# =============================================================================
#
# The behaviour of crates/hostkeeper-coordinator/src/trusted_publishers.rs (the matching and the import of the allow-list); the
# Rust tests of the operator's calls that put and remove an entry (`Services.PutTrustedPublisher`) are not ported here: the calls
# are step H11's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_oidc import AllowList, Refusal, Verified

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.trusted_publishers import TrustedPublisher

from hostkeeper_coordinator_groups.testing_ci import (
    WORKFLOW,
    WORKFLOW_REF,
    allow_list,
    ci_world,
    verified_run,
)
from hostkeeper_coordinator_groups.testing_host_groups import World
from hostkeeper_coordinator_groups.trusted_match import (
    PublisherJudge,
    admits,
    broken,
    import_allow_list,
    judge_run,
    publisher_admits,
    publishers_of,
    rank,
)


def _entry() -> TrustedPublisher:
    """The publisher that admits `verified_run`."""
    var one = TrustedPublisher()
    one.repository = "example-org/example-repo"
    one.git_ref = "refs/heads/main"
    one.environment = "canary"
    one.repository_id = "4242"
    return one^


def _names(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(String(name))
    return out^


def _toml(workflow: String, extra: String) -> String:
    """One entry of an allow-list file: repository 4242, the workflow file `workflow`, the ref main, and `extra`'s lines."""
    return String(
        '\n[[remote_operator]]\nissuer = "https://token.example"\naudience = "hostkeeper-test"\nrepository_id = "4242"\n',
        'repository = "example-org/example-repo"\njob_workflow_ref = ["example-org/example-repo/.github/workflows/',
        workflow,
        '@refs/heads/main"]\nrefs = ["refs/heads/main"]\n',
        extra,
    )


def _one() -> List[TrustedPublisher]:
    var out = List[TrustedPublisher]()
    out.append(_entry())
    return out^


def _rule(publisher: TrustedPublisher, who: Verified) -> Int:
    var rule = broken(publisher, who)
    if not rule:
        return -1
    return rule.value()


# Proves: an entry admits the run whose claims equal every claim it names, and names the first rule the run breaks, in the order
# repository, workflow, ref, environment; a claim an entry leaves empty is not matched.
# Catches: an entry that admits a run of another repository or ref, or a refusal that names a later rule than the first broken.
def test_an_entry_admits_the_run_it_names_and_names_the_first_rule_a_run_breaks() raises:
    var who = verified_run()
    assert_true(admits(_entry(), who))
    assert_equal(_rule(_entry(), who), -1)
    var other = _entry()
    other.repository = "example-org/other"
    assert_equal(_rule(other, who), Refusal.REPOSITORY)
    other = _entry()
    other.repository_id = "1"
    assert_equal(_rule(other, who), Refusal.REPOSITORY)
    other = _entry()
    other.workflow = ".github/workflows/deploy.yml"
    assert_equal(_rule(other, who), -1)
    other.workflow = ".github/workflows/other.yml"
    assert_equal(_rule(other, who), Refusal.WORKFLOW)
    var cut = who.copy()
    cut.workflow_ref = Optional[String]()
    assert_equal(_rule(other, cut), Refusal.WORKFLOW)
    cut.workflow_ref = Optional[String]("no-at-sign")
    assert_equal(_rule(other, cut), Refusal.WORKFLOW)
    other = _entry()
    other.called_workflows = _names("elsewhere")
    assert_equal(_rule(other, who), Refusal.WORKFLOW)
    other.called_workflows.append(String(WORKFLOW))
    assert_equal(_rule(other, who), -1)
    other = _entry()
    other.git_ref = "refs/heads/dev"
    assert_equal(_rule(other, who), Refusal.REF)
    other.git_ref = ""
    assert_equal(_rule(other, who), -1)
    other = _entry()
    other.environment = "prod"
    assert_equal(_rule(other, who), Refusal.ENVIRONMENT)
    var bare = who.copy()
    bare.environment = Optional[String]()
    assert_equal(_rule(_entry(), bare), Refusal.ENVIRONMENT)
    assert_true(rank(Refusal.REPOSITORY) < rank(Refusal.WORKFLOW))
    assert_true(rank(Refusal.WORKFLOW) < rank(Refusal.REF))
    assert_true(rank(Refusal.REF) < rank(Refusal.ENVIRONMENT))


# Proves: the allow-list file stands for one entry per package, ref and environment it names, keeping its repository, id and host
# groups; entries of one package that differ in nothing but their `job_workflow_ref`s are one entry that lists both; an entry that
# names no package is the legacy service's, and none when there is no legacy service.
# Catches: an entry imported for the wrong package, or two pins that should be one entry kept as two.
def test_the_allow_list_file_is_imported_per_package_ref_and_environment() raises:
    var two = _toml("ci.yml", 'environments = ["canary"]\nservices = ["web", "db"]\n') + _toml(
        "release.yml", 'environments = ["canary"]\nservices = ["web"]\n'
    )
    var held = import_allow_list(AllowList.parse(two), Optional[String]())
    var web = held.get("web").value().copy()
    assert_equal(len(web), 1)
    assert_equal(len(web[0].called_workflows), 2)
    assert_equal(web[0].git_ref, "refs/heads/main")
    assert_equal(web[0].environment, "canary")
    assert_equal(web[0].repository, "example-org/example-repo")
    assert_equal(len(held.get("db").value()), 1)
    assert_equal(len(held.get("db").value()[0].called_workflows), 1)
    assert_false(Bool(held.get("queue")))
    var refs = _toml("ci.yml", 'services = ["web"]\nhost_groups = ["alpha"]\n').replace(
        'refs = ["refs/heads/main"]', 'refs = ["refs/heads/main", "refs/heads/dev"]'
    )
    var split = import_allow_list(AllowList.parse(refs), Optional[String]()).get("web").value().copy()
    assert_equal(len(split), 2)
    assert_equal(split[1].git_ref, "refs/heads/dev")
    assert_equal(split[1].environment, "")
    assert_equal(split[0].host_groups.value()[0], "alpha")
    var bare = _toml("ci.yml", "")
    var legacy = import_allow_list(AllowList.parse(bare), Optional[String]("kbf"))
    assert_equal(len(legacy.get("kbf").value()), 1)
    assert_true(import_allow_list(AllowList.parse(bare), Optional[String]()).is_empty())


def _hold(mut world: World, package: String, var entries: Optional[List[TrustedPublisher]]) raises:
    var open = world.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
    var marks = open.state.services.get(package).or_else(ServiceOps())
    marks.trusted_publishers = entries^
    _ = open.state.services.insert(package, marks^)
    _ = world.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))


# Proves: the entries a package has are the state's own when it holds any (even none), else those the allow-list file stands for;
# a run is the package's when one of its entries admits it, and the answer is that entry's host groups.
# Catches: the file's entries still admitting a run after an operator replaced them, and a package that admits every run.
def test_the_state_entries_replace_the_file_entries_of_a_package() raises:
    var world = ci_world()
    var who = verified_run()
    var found = publisher_admits(world.rig.c, who, "web")
    assert_true(Bool(found))
    assert_false(Bool(found.value()))
    assert_equal(len(publishers_of(world.rig.c, world.ops(), "web")), 1)
    var limited = _entry()
    limited.host_groups = Optional[List[String]](_names("alpha"))
    _hold(world, "web", Optional[List[TrustedPublisher]]())
    assert_true(Bool(publisher_admits(world.rig.c, who, "web")))
    var own = List[TrustedPublisher]()
    own.append(limited^)
    _hold(world, "web", Optional[List[TrustedPublisher]](own^))
    var groups = publisher_admits(world.rig.c, who, "web")
    assert_equal(groups.value().value()[0], "alpha")
    _hold(world, "web", Optional[List[TrustedPublisher]](List[TrustedPublisher]()))
    assert_equal(len(publishers_of(world.rig.c, world.ops(), "web")), 0)
    assert_false(Bool(publisher_admits(world.rig.c, who, "web")))
    assert_true(Bool(publisher_admits(world.rig.c, who, "db")))
    assert_false(Bool(publisher_admits(world.rig.c, who, "queue")))


# Proves: a run is judged by every package's entries: it is admitted when any admits it, and otherwise refused for the rule broken
# by the entry that got furthest, a repository no entry names being refused for its repository; the judge of a token answers the
# same over the state and the entries it was made with.
# Catches: a token refused for the first rule of the first entry instead of the entry nearest to admitting it.
def test_a_run_no_entry_admits_is_refused_for_the_rule_of_the_nearest_entry() raises:
    var world = ci_world()
    var who = verified_run()
    var state = world.ops()
    var listed = world.rig.c.listed_publishers.copy()
    judge_run(state, listed, who)
    var judge = PublisherJudge(world.ops(), listed.copy())
    judge.admits(who)
    var wrong_env = who.copy()
    wrong_env.environment = Optional[String]("prod")
    var kind = -1
    try:
        judge_run(state, listed, wrong_env)
    except refused:
        kind = refused.kind
    assert_equal(kind, Refusal.ENVIRONMENT)
    var wrong_ref = wrong_env.copy()
    wrong_ref.git_ref = Optional[String]("refs/heads/dev")
    try:
        judge_run(state, listed, wrong_ref)
    except refused:
        kind = refused.kind
    assert_equal(kind, Refusal.REF)
    var stranger = who.copy()
    stranger.repository_id = "9"
    stranger.repository = Optional[String]("other/other")
    try:
        judge_run(state, listed, stranger)
    except refused:
        kind = refused.kind
    assert_equal(kind, Refusal.REPOSITORY)
    var empty = OrderedMap[List[TrustedPublisher]]()
    try:
        judge_run(OpsState(), empty, who)
    except refused:
        kind = refused.kind
    assert_equal(kind, Refusal.REPOSITORY)
    _hold(world, "web", Optional[List[TrustedPublisher]](List[TrustedPublisher]()))
    _hold(world, "db", Optional[List[TrustedPublisher]](_one()))
    judge_run(world.ops(), world.rig.c.listed_publishers.copy(), who)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
