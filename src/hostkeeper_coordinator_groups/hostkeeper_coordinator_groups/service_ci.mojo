# =============================================================================
# service_ci.mojo -- the calls of the coordinator that act for a caller already checked: CI's set of the desired state of a
# service, and the check of CI's token.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/service_ci.rs and of `ci`, `set_desired` and `set_desired_noting` of service.rs.
# A CI token is checked by `ci`, which spends it, so a token is checked once; an operator's token is resolved to its name by the
# transport and spends nothing. CI and an operator both set the desired state. They differ in what may be set (CI: the packages
# that have a trusted publisher the token matches, and in the host groups that publisher names, when it names any; an operator:
# any service the coordinator manages) and in who the audit names.
#
# A set parses the body, admits the service, then, under the fleet's lock, refuses (the version, the release, the repository, the
# precondition of the write), audits (an operator's, and any set with targets), records, ends a force of another version and lifts
# a halt the updater raised, both audited by the setter. A set whose audit line cannot be appended is refused with nothing written;
# a later `OPS` refusal means the desired state is set and the end of a force or the lift of a halt could not be written: setting
# the same state again is safe and tries them again.
#
# Differences from the Rust: the verifier is a parameter of `ci`, as the seams are of the calls that need them, so that the
# coordinator type stays generic over its backend alone; the fleet's lock is taken with the seams the call is given and let go on
# every path; the body is text, and the targets of a set are the dictionary of platform lists `releases.checked` takes. The
# convergence CI reads (`convergence_verified`, `convergence`) reads over `convergence_in` of group_converge.rs, which is a later
# step's, and is not ported here.
# =============================================================================

from log import ArgStr, ArgU64, Field, info, warn

from hostkeeper_oidc import Clock, KeySource, Refusal, SpentJtis, Verified, Verifier
from hostkeeper_proto.release import TargetList
from hostkeeper_wire import Version

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.desired import Desired, Requested
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.registry import Release
from hostkeeper_coordinator_store.write_record import WriteRecord
from hostkeeper_coordinator_store.errors import DesiredError, OpsError
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_store.releases import Release as Kept
from hostkeeper_coordinator_store.write_record import WriteAsk

from hostkeeper_coordinator_fleet.force_end import end_by_setter
from hostkeeper_coordinator_fleet.halt import lift_by_setter
from hostkeeper_coordinator_fleet.seams import Seams

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.service_errors import CiRefused, SetError
from hostkeeper_coordinator_groups.service_groups import set_desired_by_group
from hostkeeper_coordinator_groups.service_set import (
    Set,
    SetOutcome,
    Setter,
    audit_text,
    ci_admits,
    kept,
    named_text,
    refuse,
    refuse_release,
    refuse_repository,
    release_of,
)
from hostkeeper_coordinator_groups.trusted_match import PublisherJudge

comptime MAX_BEARER_BYTES: Int = 8192
"""The most bytes of a bearer token."""


def ci[
    B: Backend, K: KeySource, S: SpentJtis, C: Clock
](c: Coordinator[B], mut verifier: Verifier[K, S, C], bearer: Optional[String]) raises CiRefused -> Verified:
    """The CI token in `bearer`, checked by `verifier`: its issuer, audience, times and run rules as the allow-list file says them,
    and then that some package trusts the run (refused as the rule that fails says, `repository`, `workflow`, `ref` or
    `environment`), before its `jti` is spent. Which package it may set is `ci_admits`."""
    if not bearer or len(bearer.value().as_bytes()) > MAX_BEARER_BYTES:
        raise CiRefused(CiRefused.UNAUTHORIZED, "missing")
    var judge = PublisherJudge(c.core.ops.state(), c.listed_publishers.copy())
    try:
        return verifier.verify_open(bearer.value(), judge)
    except refusal:
        if refusal.kind == Refusal.KEYS_UNAVAILABLE or refusal.kind == Refusal.REPLAY_CACHE_UNAVAILABLE:
            raise CiRefused(CiRefused.UNAVAILABLE)
        raise CiRefused(CiRefused.UNAUTHORIZED, refusal.name())


def set_desired_noting[
    B: Backend, S: Seams, K: KeySource, SJ: SpentJtis, C: Clock
](
    c: Coordinator[B],
    mut seams: S,
    mut verifier: Verifier[K, SJ, C],
    bearer: Optional[String],
    body: String,
) raises SetError -> Set:
    """Sets the desired state from `body`, if `bearer` is a GitHub Actions OIDC token the allow-list accepts, also naming the
    roles whose limits the body carried and the service does not have: they are dropped, not refused, since one body serves
    every service. The token is checked before the body is parsed or any state is touched."""
    var verified: Verified
    try:
        verified = ci(c, verifier, bearer)
    except refused:
        raise refused.into_set_error()
    return set_desired_verified(c, seams, verified^, body).set.copy()


def set_desired_verified[
    B: Backend, S: Seams
](c: Coordinator[B], mut seams: S, var verified: Verified, body: String) raises SetError -> SetOutcome:
    """Sets the desired state from `body` for the CI token `verified`, as `set_desired_noting` does once the token is checked."""
    return set_desired_by(c, seams, Setter.ci(verified^), body, WriteAsk())


def set_desired_by[
    B: Backend, S: Seams
](c: Coordinator[B], mut seams: S, setter: Setter, body: String, ask: WriteAsk) raises SetError -> SetOutcome:
    """Sets the desired state from `body` for `setter`: CI's set is `set_desired_verified`; an operator's is the same with no
    allow-list (the operator may set any service the coordinator manages), with the same refusals in the same order, and
    nothing changes when one is made. Before an operator's state is recorded, one audit entry `set_desired` by the operator is
    written (the service, and as its reason the version, followed by `with package digest <digest>` when the body named one, or
    `with release index <digest>` when it named an index). `ask` is what `Releases.SetDesired` asks of the store beside the
    state; the answer carries the service's write record after the set, none over a store that keeps no records."""
    return set_desired_with(c, seams, setter, body, ask, Optional[Dict[String, TargetList]]())


def set_desired_with[
    B: Backend, S: Seams
](
    c: Coordinator[B],
    mut seams: S,
    setter: Setter,
    body: String,
    ask: WriteAsk,
    targets: Optional[Dict[String, TargetList]],
) raises SetError -> SetOutcome:
    """`set_desired_by` with the release `targets` of the version, when the set has them. After the body is read, the targets
    are judged (`index_invalid` beside a package digest, `target_invalid`), and the state is stored with neither a package digest
    nor an index, the release kept beside it with the digest of the index set with it, whose text is not read. Under the
    fleet's lock, after the refusals of the state, a version set before as another release is refused (`release_exists`); then
    the precondition of `ask`; then one audit entry `set_desired` by the setter, CI's as `ci`; then the state and the release are
    recorded in one commit."""
    return set_desired_in(c, seams, setter, body, ask, targets, String())


def set_desired_in[
    B: Backend, S: Seams
](
    c: Coordinator[B],
    mut seams: S,
    setter: Setter,
    body: String,
    ask: WriteAsk,
    targets: Optional[Dict[String, TargetList]],
    host_group: String,
) raises SetError -> SetOutcome:
    """`set_desired_with` for a set that names the host group `host_group` (none: empty). A coordinator that holds a host group
    sets the desired version of the package in the group, or in each group that lists it (`set_desired_by_group`); one that
    holds none refuses every set of a CI token whose allow-list entry names `host_groups` `forbidden` (its deployments are
    limited to groups, and there are none), and then a set that names a group `not_in_host_group`."""
    if c.core.in_group_mode():
        return set_desired_by_group(c, seams, setter, body, ask, targets, host_group)
    if ask.needs_records() and not c.core.desired.keeps_write_records():
        raise SetError.invalid(DesiredError.unrecorded())
    var requested: Requested
    try:
        requested = Desired.parse_request_noting(body, c.core.services, c.core.legacy)
    except why:
        raise SetError.invalid(why)
    var service = requested.service.copy()
    var desired = requested.desired.copy()
    # The state as the set named its release, which a set without targets is refused by.
    var names_release = Bool(desired.release())
    var release = Optional[Kept]()
    if targets:
        release = Optional[Kept](release_of(service, desired, targets.value().copy()))
        desired.set_release(Optional[Release]())
    if setter.kind == Setter.CI:
        if ci_admits(c, setter.verified.value(), service):
            # A publisher limited to host groups deploys to groups alone, and there are none.
            warn["refused a desired state: the trusted publisher names host groups, the coordinator none", "hostkeeper_coordinator_groups.service_ci"](
                Field("workflow", ArgStr(setter.verified.value().job_workflow_ref.copy()))
            )
            raise SetError(SetError.FORBIDDEN)
    if host_group != "":
        raise SetError(SetError.NOT_IN_HOST_GROUP)
    # The fleet's lock is held to the end of the set: a heartbeat plans a rollback and writes it under that lock, so it cannot
    # write a rollback from the state it read over the version stored meanwhile, and the refusals below are decided on the marks
    # and the registry the set is made over. The desired state goes first and the lift of an updater's halt after it: a lift
    # that fails leaves the service halted (the safe side), and the reverse would order the halted target again.
    c.core.lock_fleet(seams)
    var failure = Optional[SetError]()
    var record = Optional[WriteRecord]()
    try:
        record = _set_locked(c, setter, service, desired, release, names_release, ask)
    except why:
        failure = Optional[SetError](why^)
    c.core.unlock_fleet()
    if failure:
        raise failure.take()
    _log_set(setter, service, 0)
    return SetOutcome(Set(desired^, requested.dropped.copy()), record^)


def _log_set(setter: Setter, service: String, groups: Int):
    if setter.kind == Setter.CI:
        info["desired state set by CI", "hostkeeper_coordinator_groups.service_ci"](
            Field("workflow", ArgStr(setter.verified.value().job_workflow_ref.copy())),
            Field("service", ArgStr(service.copy())),
            Field("groups", ArgU64(UInt64(groups))),
        )
    else:
        info["desired state set by an operator", "hostkeeper_coordinator_groups.service_ci"](
            Field("operator", ArgStr(setter.operator.value().name())), Field("service", ArgStr(service.copy())), Field("groups", ArgU64(UInt64(groups)))
        )


def _set_locked[
    B: Backend
](
    c: Coordinator[B],
    setter: Setter,
    service: String,
    desired: Desired,
    release: Optional[Kept],
    names_release: Bool,
    ask: WriteAsk,
) raises SetError -> Optional[WriteRecord]:
    var def_ = c.core.services.get(service)
    if not def_:
        raise SetError.invalid(DesiredError.unknown_service())
    refuse(c, def_.value(), desired)
    refuse_release(c, service, desired.version, release, names_release)
    refuse_repository(c, def_.value(), release)
    # The precondition before the audit entry: a set refused for it writes nothing.
    try:
        c.core.desired.admits(service, ask)
    except why:
        raise SetError.of_write(why)
    var marks = c.core.ops.marks(service)
    # An operator's set, and any set with targets, is audited before the desired state is written: a set whose audit line cannot
    # be appended is refused (`audit_unavailable`) with nothing written.
    var reason = Optional[String]()
    if release:
        var workflow = Optional[String]()
        if setter.kind == Setter.CI:
            workflow = Optional[String](setter.verified.value().job_workflow_ref.copy())
        reason = Optional[String](audit_text(desired.version, release.value(), workflow))
    elif setter.kind == Setter.OPERATOR:
        reason = Optional[String](named_text(desired))
    if reason:
        var entry = AuditEntry.of(setter, String("set_desired"))
        entry.service = Optional[String](service.copy())
        entry.reason = Optional[String](reason.take())
        try:
            var open = c.core.ops.open_change(Write.BEFORE_MEMORY)
            _ = c.core.ops.land(open^, entry^)
        except why:
            raise SetError.of_ops(why)
    var record: Optional[WriteRecord]
    try:
        record = c.core.desired.record_as(service, desired.copy(), kept(marks), ask, release.copy())
    except why:
        raise SetError.of_write(why)
    # A set of another version ends a force that stands, before the lift: a lift that fails then leaves no force ordering the old
    # version.
    try:
        _ = end_by_setter(c.core.ops, service, desired.version, setter, setter.set_by())
        _ = lift_by_setter(c.core.ops, Optional[GroupName](), service, desired.version, setter, setter.set_by())
    except why:
        raise SetError.of_ops(why)
    return record^
