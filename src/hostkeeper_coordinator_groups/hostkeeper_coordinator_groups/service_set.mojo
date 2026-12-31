# =============================================================================
# service_set.mojo -- who sets the desired state, and the refusals every set of it makes.
# =============================================================================
#
# The port of the types and the refusals of crates/hostkeeper-coordinator/src/service_ci.rs that a set of a service and a set in
# host groups share: `Setter` (CI by a verified token, or an operator, and who the audit names), `release_of`, `ci_admits`,
# `refuse` (the version itself), `refuse_release` (another release than the version was set as) and `refuse_repository` (a
# repository entry the registry does not hold), and, of service.rs, `Set` and `kept`. The sets themselves are service_ci.mojo's
# (a service) and service_groups.mojo's (host groups).
#
# Differences from the Rust: a refusal is raised as a `SetError`; the Rust's `Arc<Release>` is the release itself; the targets of a
# set are the dictionary of platform lists `releases.checked` takes.
# =============================================================================

from log import ArgStr, Field, warn

from hostkeeper_oidc import Verified
from hostkeeper_proto.release import TargetList
from hostkeeper_release.registry import channels
from hostkeeper_release.target import is_repository_entry
from hostkeeper_wire import Version

from hostkeeper_coordinator_store.audit import AuditBy
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.desired import Desired
from hostkeeper_coordinator_store.errors import DesiredError
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.registry import Digest
from hostkeeper_coordinator_store.ops_state import ServiceOps
from hostkeeper_coordinator_store.releases import Release as Kept
from hostkeeper_coordinator_store.write_record import WriteRecord

from hostkeeper_decide.services import ServiceDef

from hostkeeper_coordinator_fleet.caller import Operator
from hostkeeper_coordinator_fleet.consts import CI
from hostkeeper_coordinator_fleet.force_release import KeptVersions
from hostkeeper_coordinator_fleet.releases import audit_reason, checked, targets_of

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.service_errors import SetError
from hostkeeper_coordinator_groups.service_repository import package_repository
from hostkeeper_coordinator_groups.trusted_match import publisher_admits


struct Setter(AuditBy, Copyable, Movable):
    """Who sets the desired state: CI, by a verified token, or an operator. A set is audited by `ci` for CI, and by the operator,
    with their API token, for an operator."""

    comptime CI: Int = 0
    comptime OPERATOR: Int = 1

    var kind: Int
    var verified: Optional[Verified]
    var operator: Optional[Operator]

    def __init__(out self, kind: Int, var verified: Optional[Verified], var operator: Optional[Operator]):
        self.kind = kind
        self.verified = verified^
        self.operator = operator^

    @staticmethod
    def ci(var verified: Verified) -> Self:
        """CI, by this verified token."""
        return Self(Self.CI, Optional[Verified](verified^), Optional[Operator]())

    @staticmethod
    def of_operator(var operator: Operator) -> Self:
        """This operator."""
        return Self(Self.OPERATOR, Optional[Verified](), Optional[Operator](operator^))

    def by_name(self) -> String:
        if self.kind == Self.CI:
            return String(CI)
        return self.operator.value().name()

    def by_token(self) -> Optional[String]:
        if self.kind == Self.CI:
            return Optional[String]()
        return self.operator.value().api_token()

    def set_by(self) -> String:
        """What an audit entry of a force ended or a halt lifted by this set says set the version: the workflow of CI's run, or
        `operator token <name>`."""
        if self.kind == Self.CI:
            return self.verified.value().job_workflow_ref.copy()
        return String("operator token ", self.operator.value().name())


struct Set(Copyable, Movable):
    """What `POST /v1/desired` answers: the state as stored, and, only when there are any, the roles whose limits were dropped
    because the service does not have them."""

    var desired: Desired
    """The state as stored."""
    var dropped_roles: List[String]
    """The dropped roles, sorted."""

    def __init__(out self, var desired: Desired, var dropped_roles: List[String]):
        self.desired = desired^
        self.dropped_roles = dropped_roles^


struct SetOutcome(Copyable, Movable):
    """A set's answer: the state it made, and the service's write record after it, none over a store that keeps no records."""

    var set: Set
    var record: Optional[WriteRecord]

    def __init__(out self, var set: Set, var record: Optional[WriteRecord]):
        self.set = set^
        self.record = record^


def kept(marks: ServiceOps) -> KeptVersions:
    """The versions the registry of digests keeps at its cap, whatever their age: the service's last good version and the versions
    marked bad, which `marks` holds."""
    var versions = marks.bad.copy()
    if marks.last_good:
        versions.append(marks.last_good.value().copy())
    return KeptVersions(versions^)


def release_of(service: String, desired: Desired, targets: Dict[String, TargetList]) raises SetError -> Kept:
    """The release a set of `service` whose state is `desired` names with `targets`, judged by `checked` with the digest of the
    release index `desired` holds, if it has one."""
    var index = Optional[Digest]()
    if desired.release_index:
        index = Optional[Digest](desired.release_index.value().digest.copy())
    try:
        return checked(service, targets, Bool(desired.release_digest), index^)
    except why:
        raise SetError.of_release(why)


def ci_admits[
    B: Backend
](c: Coordinator[B], verified: Verified, service: String) raises SetError -> Optional[List[String]]:
    """Whether a trusted publisher of `service` admits `verified`. The answer is the host groups that entry limits a call to:
    none when it limits none. (They are judged where the groups are.) Raises `FORBIDDEN`: no entry of the package admits the
    token."""
    var found = publisher_admits(c, verified, service)
    if not found:
        warn["refused a desired state: no trusted publisher of the package admits the token", "hostkeeper_coordinator_groups.service_set"](
            Field("workflow", ArgStr(verified.job_workflow_ref.copy())), Field("service", ArgStr(service.copy()))
        )
        raise SetError(SetError.FORBIDDEN)
    return found.value().copy()


def refuse[B: Backend](c: Coordinator[B], def_: ServiceDef, desired: Desired) raises SetError:
    """Why CI may not set `desired` for the service `def_` defines, if it may not: the version's scheme cannot read it, it is
    below the service's `min_version`, it is marked bad, or it was set before with another package digest, in that order."""
    var version = desired.version.copy()
    if not def_.version_scheme.parses(version):
        raise SetError(SetError.UNPARSEABLE_VERSION)
    if def_.min_version and not version.at_least(def_.min_version.value()):
        raise SetError(SetError.BELOW_MIN_VERSION)
    var bad = c.core.ops.state().marks_in(Optional[GroupName](), def_.name).bad.copy()
    for i in range(len(bad)):
        if bad[i] == version:
            raise SetError(SetError.BAD_VERSION)
    var registered = c.core.desired.digests(def_.name).get(version)
    var now = desired.release()
    if Bool(registered) and Bool(now) and registered.value() != now.value():
        raise SetError(SetError.DIGEST_CONFLICT)


def refuse_release[
    B: Backend
](
    c: Coordinator[B], service: String, version: Version, release: Optional[Kept], names_release: Bool
) raises SetError:
    """Refuses a set of `version` of `service` as another release than the version was set as (`release_exists`): with targets
    (`release`), when the version's release is another, or when it has none and the registry names the version (set before with a
    digest or an index); without targets, when the set names a digest or an index (`names_release`) and the version has a release.
    A set with no digest, no index and no targets of a version with a release changes its limits and keeps the release."""
    var held = c.core.desired.release(service, version.as_str())
    var exists: Bool
    if Bool(release) and Bool(held):
        exists = release.value() != held.value()
    elif Bool(release):
        exists = Bool(c.core.desired.digests(service).get(version))
    else:
        exists = names_release and Bool(held)
    if exists:
        raise SetError(SetError.RELEASE_EXISTS)


def refuse_repository[
    B: Backend
](c: Coordinator[B], def_: ServiceDef, release: Optional[Kept]) raises SetError:
    """Refuses a set whose `release` holds a repository entry (`repository_unknown`) when the registry does not hold the
    repository `def_` names, or when an entry's `repository` is not `<name>-<suite>` of that repository's name and one of its
    suites. A set without targets, or with artifact entries alone, is not checked."""
    if not release:
        return
    var named = List[String]()
    var lists = targets_of(release.value())
    for i in range(len(lists)):
        for j in range(len(lists[i].list.entries)):
            ref entry = lists[i].list.entries[j]
            if is_repository_entry(entry):
                named.append(entry.repository.or_else(String()))
    if len(named) == 0:
        return
    var held = c.core.desired.repositories().get(package_repository(c, def_.name))
    if not held:
        raise SetError(SetError.REPOSITORY_UNKNOWN)
    var offered = channels(held.value().repository)
    for i in range(len(named)):
        var found = False
        for j in range(len(offered)):
            if offered[j] == named[i]:
                found = True
        if not found:
            raise SetError(SetError.REPOSITORY_UNKNOWN)


def named_text(desired: Desired) -> String:
    """The version of `desired`, followed by `with package digest <digest>` when it names one, or `with release index <digest>`
    when it names an index."""
    if desired.release_digest:
        return String(desired.version.as_str(), " with package digest ", desired.release_digest.value())
    if desired.release_index:
        return String(desired.version.as_str(), " with release index ", desired.release_index.value().digest)
    return desired.version.as_str()


def audit_text(version: Version, release: Kept, workflow: Optional[String]) raises SetError -> String:
    """`releases.audit_reason`, whose failure (a manifest that does not encode) no set reaches, as a refusal of the body."""
    try:
        return audit_reason(version, release, workflow)
    except why:
        raise SetError.invalid(DesiredError.malformed(String(why)))
