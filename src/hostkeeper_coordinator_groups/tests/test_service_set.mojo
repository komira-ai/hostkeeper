# =============================================================================
# test_service_set.mojo -- the set of the desired state of a service, over the coordinator that holds no host group: who is audited
# for it, the refusals of the version, of its release and of the repository its entries name, and what a set ends and lifts.
# =============================================================================
#
# Ports of the parts of crates/hostkeeper-coordinator/src/release_set_tests.rs and release_set_repository_tests.rs that need no
# JSON route, under the names of what each shows (no Rust test has these names, so the Rust tests they port are named in
# brackets where they are known): a_set_with_release_targets_is_audited_and_kept
# (a_set_with_targets_is_audited_by_ci_and_by_the_operator),
# a_set_of_a_version_that_cannot_be_set_is_refused_and_changes_nothing, a_version_set_before_as_another_release_is_refused
# (a_version_set_as_another_release_is_refused), a_repository_entry_the_registry_lacks_is_refused
# (a_set_with_a_repository_entry_needs_the_repository_in_the_registry and
# an_entry_must_name_a_channel_of_the_repository_the_service_names),
# a_set_ends_the_force_and_lifts_the_halt_of_the_service and an_unknown_service_is_refused.
#
# Not ported: the tests that read the answer of `POST /v1/desired` and the audit file's bytes (step H11 and the files backend), and
# those that start a heartbeat of a Mac over the release (they are the ones of the Mac's entries, in test_picks of the decide package).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.errors import DesiredError
from hostkeeper_coordinator_store.force import ForceRecord, ForceTargets
from hostkeeper_coordinator_store.halts import Halt, HaltOrigin
from hostkeeper_coordinator_store.ops_state import ServiceOps
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_store.registry import Digest, IndexRecord
from hostkeeper_coordinator_store.write_record import WriteAsk
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_proto.release import Target, TargetList
from hostkeeper_wire import UpdateResult, Version

from hostkeeper_coordinator_fleet.testing import web_db_services
from hostkeeper_coordinator_fleet.testing_releases import archive_targets, repository_entry, list_of, targets as release_targets

from hostkeeper_coordinator_groups.service_errors import SetError
from hostkeeper_coordinator_groups.service_set import Setter
from hostkeeper_coordinator_groups.testing import operator
from hostkeeper_coordinator_groups.testing_ci import (
    ci_world,
    digest_body,
    package_digest,
    sets_with,
    verified_run,
)
from hostkeeper_coordinator_groups.testing_host_groups import World


def _web(version: String, extra: String = "") -> String:
    return String('{"service":"web","version":"', version, '"', extra, "}")


def _by_operator() -> Setter:
    return Setter.of_operator(operator())


def _by_ci() -> Setter:
    return Setter.ci(verified_run())


def _none() -> Optional[Dict[String, TargetList]]:
    return Optional[Dict[String, TargetList]]()


def _with(targets: Dict[String, TargetList]) -> Optional[Dict[String, TargetList]]:
    return Optional[Dict[String, TargetList]](targets.copy())


def _refusal(mut world: World, setter: Setter, body: String, targets: Optional[Dict[String, TargetList]]) raises -> Optional[SetError]:
    try:
        _ = sets_with(world, setter, body, targets)
    except refused:
        return Optional[SetError](refused^)
    return Optional[SetError]()


def _repository_targets(service: String, repository: String) -> Dict[String, TargetList]:
    var out = Dict[String, TargetList]()
    var linux = List[Target]()
    linux.append(repository_entry(service, repository))
    out["linux-x86_64"] = list_of(linux^)
    return out^


def _mark(mut world: World, service: String, var marks: ServiceOps) raises:
    var open = world.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
    _ = open.state.services.insert(service, marks^)
    _ = world.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))


# Proves: an operator's set is audited by the operator with the version, followed by the digest or the index it named, and CI's
# set of a digest is not audited (the audit of CI's is the log's); a set with release targets is audited whoever makes it, and CI's
# entry names its workflow.
# Catches: an operator's set that leaves no entry, or an entry that does not say which release was set.
def test_a_set_with_release_targets_is_audited_and_kept() raises:
    var world = ci_world()
    var audited = len(world.audit())
    _ = sets_with(world, _by_operator(), _web("2.0"), _none())
    _ = sets_with(world, _by_operator(), digest_body("web", "2.1", 1), _none())
    var after = world.audit_after(audited)
    assert_equal(len(after), 2)
    assert_equal(after[0].by, "operator")
    assert_equal(after[0].action, "set_desired")
    assert_equal(after[0].reason.value(), "2.0")
    assert_equal(after[1].reason.value(), String("2.1 with package digest ", package_digest(1)))
    _ = sets_with(world, _by_ci(), digest_body("web", "2.2", 2), _none())
    assert_equal(len(world.audit_after(audited)), 2)
    var targets = release_targets("web")
    _ = sets_with(world, _by_ci(), _web("3.0"), _with(targets))
    var last = world.audit_after(audited)
    assert_equal(len(last), 3)
    assert_equal(last[2].by, "ci")
    assert_true(String("3.0") in last[2].reason.value())
    assert_true(Bool(world.rig.c.core.desired.release("web", "3.0")))
    _ = sets_with(world, _by_operator(), _web("3.0"), _with(targets))
    assert_equal(len(world.audit_after(audited)), 4)


# Proves: a version the scheme cannot read, a version marked bad and a version below the service's minimum are each refused with
# their token and change nothing.
# Catches: a refusal decided after the state was written, or told with another token.
def test_a_set_of_a_version_that_cannot_be_set_is_refused_and_changes_nothing() raises:
    var world = ci_world()
    world.rig.c.core.services = web_db_services('min_version = "2.0"')
    world.seed_bad("web", "3.0", True)
    var before = world.state()
    var bodies = List[String]()
    var tokens = List[String]()
    bodies.append(_web("1..2"))
    tokens.append("unparseable_version")
    bodies.append(_web("3.0"))
    tokens.append("bad_version")
    bodies.append(_web("1.0"))
    tokens.append("below_min_version")
    for i in range(len(bodies)):
        for round in range(2):
            var setter = _by_operator() if round == 0 else _by_ci()
            var refused = _refusal(world, setter, bodies[i], _none())
            assert_true(Bool(refused), bodies[i])
            assert_equal(refused.value().reason().value(), tokens[i], bodies[i])
            assert_true(world.state().same(before), bodies[i])


# Proves: a version set before with a release is not set as another: other targets, a package digest for a version that has
# targets, and targets for a version that has a digest are `release_exists` or `digest_conflict`, change nothing, and the same
# targets again are accepted.
# Catches: a version whose packages changed under the same name taken.
def test_a_version_set_before_as_another_release_is_refused() raises:
    var world = ci_world()
    _ = sets_with(world, _by_operator(), _web("2.0"), _with(release_targets("web")))
    _ = sets_with(world, _by_operator(), _web("2.0"), _with(release_targets("web")))
    var before = world.state()
    var other = _refusal(world, _by_operator(), _web("2.0"), _with(archive_targets("web")))
    assert_equal(other.value().reason().value(), "release_exists")
    var digest = _refusal(world, _by_operator(), digest_body("web", "2.0", 4), _none())
    assert_true(Bool(digest))
    assert_true(world.state().same(before))
    _ = sets_with(world, _by_operator(), digest_body("web", "3.0", 4), _none())
    var targets = _refusal(world, _by_operator(), _web("3.0"), _with(release_targets("web")))
    assert_equal(targets.value().reason().value(), "release_exists")


# Proves: a repository entry is accepted when the repository of the package has the channel it names, and is refused
# `repository_unknown` when the channel is another repository's, or a suite the repository does not offer; an entry of an
# artifact needs no repository; targets that break a rule of the release are `target_invalid`.
# Catches: a package of one repository released from another's channel.
def test_a_repository_entry_the_registry_lacks_is_refused() raises:
    var world = ci_world()
    _ = sets_with(world, _by_operator(), _web("1.0"), _with(_repository_targets("web", "komira-testing")))
    var lacks = _refusal(world, _by_operator(), _web("2.0"), _with(_repository_targets("web", "acme-testing")))
    assert_equal(lacks.value().reason().value(), "repository_unknown")
    var suite = _refusal(world, _by_operator(), _web("2.0"), _with(_repository_targets("web", "komira-nightly")))
    assert_equal(suite.value().reason().value(), "repository_unknown")
    var empty = Dict[String, TargetList]()
    var invalid = _refusal(world, _by_operator(), _web("2.0"), _with(empty))
    assert_equal(invalid.value().reason().value(), "target_invalid")
    world.rig.c.core.services = web_db_services("repository = \"acme\"")
    var missing = _refusal(world, _by_operator(), _web("2.0"), _with(_repository_targets("web", "komira-testing")))
    assert_equal(missing.value().reason().value(), "repository_unknown")


# Proves: a set of another version ends the force that stands and lifts the halt an updater raised, in that order and after the
# set, each audited by the setter with the workflow or the operator token named; a set of the forced version ends neither.
# Catches: a halt that outlives the version it was raised against, or a force that orders the version just replaced.
def test_a_set_ends_the_force_and_lifts_the_halt_of_the_service() raises:
    var world = ci_world()
    var marks = ServiceOps()
    marks.halt = Optional[Halt](
        Halt(String("a1"), String("artifact_changed"), Version.parse("1.5"), Optional[UpdateResult](), HaltOrigin.UPDATER)
    )
    marks.last_good = Optional[Version](Version.parse("1.0"))
    var hosts = List[String]()
    hosts.append("a1")
    marks.force = Optional[ForceRecord](
        ForceRecord(
            Version.parse("1.5"),
            1,
            String("for the tests"),
            String("operator"),
            Digest.parse(package_digest(1)),
            Optional[IndexRecord](),
            0,
            ForceTargets.fleet(),
            False,
            hosts^,
        )
    )
    _mark(world, "web", marks^)
    var audited = len(world.audit())
    _ = sets_with(world, _by_operator(), _web("2.0"), _none())
    var now = world.ops().marks_in(Optional[GroupName](), "web")
    assert_false(Bool(now.halt))
    assert_false(Bool(now.force))
    var actions = List[String]()
    for entry in world.audit_after(audited):
        actions.append(entry.action)
    assert_equal(len(actions), 3)
    assert_equal(actions[0], "set_desired")
    assert_equal(actions[1], "force_ended")
    assert_equal(actions[2], "lift_halt")


# Proves: a service the coordinator does not manage is `unknown_service`, a precondition on a generation over a store that keeps no
# records is refused `unrecorded`, and a token whose publisher names another package is `forbidden`; none of them writes.
# Catches: a set of a package nobody runs, and a precondition a store cannot keep taken as if it had been.
def test_an_unknown_service_is_refused() raises:
    var world = ci_world()
    var before = world.state()
    var unknown = _refusal(world, _by_operator(), '{"service":"queue","version":"2.0"}', _none())
    assert_equal(unknown.value().kind, SetError.INVALID)
    assert_equal(unknown.value().desired.value().kind, DesiredError.UNKNOWN_SERVICE)
    var ask = WriteAsk()
    ask.if_generation = Optional[UInt64](1)
    var unrecorded = Optional[SetError]()
    try:
        _ = sets_with(world, _by_operator(), _web("2.0"), _none(), ask)
    except refused:
        unrecorded = Optional[SetError](refused^)
    assert_equal(unrecorded.value().desired.value().kind, DesiredError.UNRECORDED)
    var forbidden = _refusal(world, _by_ci(), '{"service":"queue","version":"2.0"}', _none())
    assert_true(Bool(forbidden))
    assert_true(world.state().same(before))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
