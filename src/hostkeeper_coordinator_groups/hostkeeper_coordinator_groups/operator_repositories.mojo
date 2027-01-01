# =============================================================================
# operator_repositories.mojo -- `Repositories` of `hostkeeper.operator.v1`: List, Get, Put, Remove, Discover and Add.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/operator_repositories.rs, as plain functions over the messages as the other
# operator calls are: the operator's registry of package repositories (the registry itself is the store's, `Registry` of
# repositories.mojo).
#
# Every call takes the operator token only: a valid CI token is `forbidden`, and no token or any other `unauthorized`, before the
# request is looked at. `List` and `Get` change nothing. `Put` and `Remove` change the registry and write one audit entry,
# `repository_put` and `repository_remove`, in the same commit (`open_change_staged` and `land_staged` of the operations store): a
# change whose audit line cannot be appended is refused `audit_unavailable` and not made, and one whose commit fails
# `store_failed`; each leaves the registry as it was. The registry's generation grows by one at each.
#
# A repository is judged by the rules of the release package (`check_repository`): a keyring that breaks one is `keyring_invalid`,
# any other field `invalid_request`. A `Put` whose channels (`<name>-<suite>`) are another repository's is `conflict`, and a new
# name while the registry holds `MAX_REPOSITORIES` is `capacity`. A `Remove` of a repository a service of the rollout file names
# is `in_use`.
#
# Differences from the Rust:
# - a call is a free function over the `Coordinator`, and its refusal is raised as a `RepositoriesRefused` holding the number of
#   the `RepositoriesRefusal`;
# - `Discover` and `Add` read through the `Origin` seam they are given (blocking, where the Rust's are `async`);
# - the registry is edited on the staged desired state (`stage_open`), on the registry the change replaces, under the writers'
#   lock, as the Rust's `stage_repositories` does.
# =============================================================================

from log import ArgStr, Field, error, warn

from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.release import Repository
from hostkeeper_proto.repositories import (
    AddRepositoryRequest,
    AddRepositoryResponse,
    DiscoverRepositoryRequest,
    DiscoverRepositoryResponse,
    Discovery,
    GetRepositoryRequest,
    GetRepositoryResponse,
    ListRepositoriesRequest,
    ListRepositoriesResponse,
    PutRepositoryRequest,
    PutRepositoryResponse,
    RegisteredRepository,
    RemoveRepositoryRequest,
    RemoveRepositoryResponse,
    RepositoriesRefusal,
)

from hostkeeper_release.descriptor import Descriptor
from hostkeeper_release.grammar import is_repository_name
from hostkeeper_release.keyring import keyring_sha256
from hostkeeper_release.registry import (
    ACCESS_HOSTS,
    ACCESS_PUBLIC,
    KIND_APT,
    MAX_SUITES,
    RepositoryError,
    check_repository,
    is_private,
)

from hostkeeper_coordinator_store.audit import AuditBy, AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.repositories import Kept, PutError, platforms_of, put_reason, remove_reason

from hostkeeper_decide.ordered import SSet

from hostkeeper_coordinator_fleet.caller import Caller, Operator, entry_proto, refusal_of, valid_reason

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.group_assign import packages_with_repositories, repository_of_state
from hostkeeper_coordinator_groups.repository_credential import read_credential
from hostkeeper_coordinator_groups.repository_discover import DiscoverRefused, Found, read_repository
from hostkeeper_coordinator_groups.seams import Origin

comptime _R = RepositoriesRefusal


struct RepositoriesRefused(Copyable, Movable, Writable):
    """Why a `Repositories` call refused: the number of the `RepositoriesRefusal` it answers."""

    var number: Int

    def __init__(out self, number: Int):
        self.number = number

    def refusal(self) -> RepositoriesRefusal:
        return RepositoriesRefusal(self.number)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("repositories refusal ", self.number)


def _operator(caller: Caller) raises RepositoriesRefused -> Operator:
    """The operator the call is made by: `forbidden` for a CI token, `unauthorized` for none."""
    try:
        return caller.operator()
    except denied:
        raise RepositoriesRefused(refusal_of[RepositoriesRefusal](denied).value)


def ops_refusal(why: OpsError) -> RepositoriesRefused:
    """The refusal for a change that was not written: `audit_unavailable` when its audit line could not be appended,
    `store_failed` for any other failure (`From<OpsError>`); logged."""
    error["an operator's change could not be written: nothing changed", "hostkeeper_coordinator_groups.operator_repositories"](
        Field("why", ArgStr(String(why)))
    )
    if why.kind == OpsError.AUDIT_UNAVAILABLE:
        return RepositoriesRefused(_R.REPOSITORIES_REFUSAL_AUDIT_UNAVAILABLE)
    return RepositoriesRefused(_R.REPOSITORIES_REFUSAL_STORE_FAILED)


def entry_refusal(why: RepositoryError) -> Int:
    """The refusal a rule of the registry makes of a `Put`: a keyring's is `keyring_invalid`."""
    if why.is_keyring():
        return _R.REPOSITORIES_REFUSAL_KEYRING_INVALID
    return _R.REPOSITORIES_REFUSAL_INVALID_REQUEST


def authorization_of(access: String, credential_file: String) raises RepositoriesRefused -> Optional[String]:
    """The `Authorization` line a private repository is read with, from the credential file; none for a public one. Raises
    `invalid_request` (an access that is neither, or a credential file that does not match it) and `credential_unusable`."""
    if (access == "" or access == ACCESS_PUBLIC) and credential_file.byte_length() == 0:
        return Optional[String]()
    if access == ACCESS_HOSTS and credential_file.byte_length() > 0:
        try:
            return Optional[String](read_credential(credential_file))
        except why:
            warn["refused a private repository", "hostkeeper_coordinator_groups.operator_repositories"](
                Field("why", ArgStr(String(why)))
            )
            raise RepositoriesRefused(_R.REPOSITORIES_REFUSAL_CREDENTIAL_UNUSABLE)
    raise RepositoriesRefused(_R.REPOSITORIES_REFUSAL_INVALID_REQUEST)


def served(descriptor: Descriptor, private: Bool) -> List[String]:
    """The platforms a descriptor's repository serves: all, and the Linux ones only for a private one (its macOS format is not
    served)."""
    var out = List[String]()
    var all = descriptor.platforms()
    for i in range(len(all)):
        if private and all[i].startswith("macos-"):
            continue
        out.append(all[i].copy())
    return out^


def entry_of[A: AuditBy](by: A, action: String, var reason: String) -> AuditEntry:
    """An audit entry by `by` for `action`, about no service, with `reason`."""
    var entry = AuditEntry.of(by, action)
    entry.reason = Optional[String](reason^)
    return entry^


def services_naming[B: Backend](c: Coordinator[B], name: String) -> List[String]:
    """The services that come from the repository `name`, by name: those of the rollout file, the packages a host group lists and
    those with a repository set, each by its repository."""
    var state = c.core.ops.state()
    var out = List[String]()
    var packages = packages_with_repositories(c, state)
    for i in range(len(packages)):
        if repository_of_state(c.core.services, state, packages[i]) == name:
            out.append(packages[i].copy())
    return out^


def registered[B: Backend](c: Coordinator[B], kept: Kept, with_keyring: Bool) -> RegisteredRepository:
    """`kept` as the answer says it, with its keyring and descriptor only when `with_keyring`."""
    var repository = kept.repository.copy()
    var digest = keyring_sha256(repository.keyring)
    if not with_keyring:
        repository.keyring = List[UInt8]()
        repository.descriptor = List[UInt8]()
    return RegisteredRepository(
        repository=Optional[Repository](repository^),
        keyring_sha256=digest^,
        generation=kept.generation,
        services=services_naming(c, kept.repository.name),
        builtin=False,
        platforms=platforms_of(kept.repository),
    )


def repositories_list[
    B: Backend
](c: Coordinator[B], caller: Caller, request: ListRepositoriesRequest) raises RepositoriesRefused -> ListRepositoriesResponse:
    """`Repositories.List`: every repository of the registry by name, without its keyring, and the registry's generation; and the
    repositories the rollout file's services name that the registry lacks. Changes nothing. Raises `unauthorized`, `forbidden`."""
    _ = _operator(caller)
    var held = c.core.desired.repositories()
    var state = c.core.ops.state()
    var lacking = SSet()
    var packages = packages_with_repositories(c, state)
    for i in range(len(packages)):
        var name = repository_of_state(c.core.services, state, packages[i])
        if not held.get(name):
            _ = lacking.add(name)
    var listed = List[RegisteredRepository]()
    var kept = held.listed()
    for i in range(len(kept)):
        listed.append(registered(c, kept[i], False))
    return ListRepositoriesResponse(repositories=listed^, generation=held.generation, unregistered=lacking.keys())


def repositories_get[
    B: Backend
](c: Coordinator[B], caller: Caller, request: GetRepositoryRequest) raises RepositoriesRefused -> GetRepositoryResponse:
    """`Repositories.Get`: one repository, with its keyring. Changes nothing. Raises `unauthorized`, `forbidden`,
    `invalid_request` (not a repository name), `unknown_repository`."""
    _ = _operator(caller)
    if not is_repository_name(request.name):
        raise RepositoriesRefused(_R.REPOSITORIES_REFUSAL_INVALID_REQUEST)
    var kept = c.core.desired.repositories().get(request.name)
    if not kept:
        raise RepositoriesRefused(_R.REPOSITORIES_REFUSAL_UNKNOWN_REPOSITORY)
    return GetRepositoryResponse(repository=Optional[RegisteredRepository](registered(c, kept.value(), True)))


def repositories_put[
    B: Backend
](c: Coordinator[B], caller: Caller, request: PutRepositoryRequest) raises RepositoriesRefused -> PutRepositoryResponse:
    """`Repositories.Put`: adds the repository, or replaces the one of its name (a key rotation, when its keyring or
    fingerprints differ), and raises the registry's generation by one. Audited as `repository_put`. Raises `unauthorized`,
    `forbidden`, `invalid_request` (the reason, or a field of the repository that breaks its rule), `keyring_invalid`,
    `credential_unusable`, `conflict`, `capacity`, `store_failed`, `audit_unavailable`."""
    var by = _operator(caller)
    var why = valid_reason(request.reason)
    if not why:
        raise RepositoriesRefused(_R.REPOSITORIES_REFUSAL_INVALID_REQUEST)
    if not request.repository:
        raise RepositoriesRefused(_R.REPOSITORIES_REFUSAL_INVALID_REQUEST)
    return put_entry(c, by, why.take(), request.repository.value().copy())


def put_entry[
    B: Backend
](c: Coordinator[B], by: Operator, why: String, var repository: Repository) raises RepositoriesRefused -> PutRepositoryResponse:
    """Puts `repository` as `by`, for the reason `why`: the checks, the credential of a private one, the registry's write and
    the audit entry `repository_put`, one commit."""
    try:
        check_repository(repository)
    except broken:
        raise RepositoriesRefused(entry_refusal(broken))
    if is_private(repository):
        try:
            _ = read_credential(repository.credential_file)
        except unusable:
            warn["refused a private repository", "hostkeeper_coordinator_groups.operator_repositories"](
                Field("repository", ArgStr(repository.name.copy())), Field("why", ArgStr(String(unusable)))
            )
            raise RepositoriesRefused(_R.REPOSITORIES_REFUSAL_CREDENTIAL_UNUSABLE)
    var audit = entry_of(by, "repository_put", put_reason(why, repository))
    var name = repository.name.copy()
    # The checks that read the registry run under the writers' lock, on the registry the change replaces.
    var staged = c.core.desired.stage_open()
    try:
        staged.after.repositories = staged.before.repositories.put(repository^)
    except refused:
        staged^.abandon()
        if refused.kind == PutError.CONFLICT:
            raise RepositoriesRefused(_R.REPOSITORIES_REFUSAL_CONFLICT)
        raise RepositoriesRefused(_R.REPOSITORIES_REFUSAL_CAPACITY)
    var kept = staged.after.repositories.get(name)
    var done: List[AuditEntry]
    try:
        var open = c.core.ops.open_change_staged(staged^)
        var entries = List[AuditEntry]()
        entries.append(audit^)
        done = c.core.ops.land_staged(open^, entries^)
    except failed:
        raise ops_refusal(failed)
    var shown = Optional[RegisteredRepository]()
    if kept:
        shown = Optional[RegisteredRepository](registered(c, kept.value(), True))
    return PutRepositoryResponse(repository=shown^, entry=Optional[ProtoEntry](entry_proto(done[0])))


def _discovered(why: DiscoverRefused) -> RepositoriesRefused:
    return RepositoriesRefused(why.number)


def repositories_discover[
    B: Backend, O: Origin
](
    c: Coordinator[B], mut origin: O, caller: Caller, request: DiscoverRepositoryRequest
) raises RepositoriesRefused -> DiscoverRepositoryResponse:
    """`Discover` of `Repositories`: reads the descriptor and the key of the repository at the URL and answers what they say, with
    the fingerprints computed from the keyring. Changes nothing. Raises `unauthorized`, `forbidden`, `invalid_request` (the URL,
    the access, or a private repository with no credential file), `credential_unusable`, `discovery_failed`,
    `descriptor_invalid`."""
    _ = _operator(caller)
    var authorization = authorization_of(request.access, request.credential_file)
    var found: Found
    try:
        found = read_repository(origin, c.discovery, request.base_uri, authorization)
    except refused:
        raise _discovered(refused)
    var private = request.access == ACCESS_HOSTS
    var packages = List[String]()
    if found.descriptor.macos_pkg:
        for item in found.descriptor.macos_pkg.value().packages.items():
            packages.append(item.key.copy())
    return DiscoverRepositoryResponse(
        discovery=Optional[Discovery](
            Discovery(
                name=found.descriptor.name.copy(),
                description=found.descriptor.description.copy(),
                channels=found.descriptor.channels.copy(),
                platforms=served(found.descriptor, private),
                macos_packages=packages^,
                fingerprints=found.fingerprints.copy(),
                user_ids=found.user_ids.copy(),
                descriptor_sha256=found.descriptor_sha256.copy(),
                keyring_sha256=found.keyring_sha256.copy(),
                pinned=False,
            )
        )
    )


def _same_names(a: List[String], b: List[String]) -> Bool:
    """Whether `a` and `b` hold the same names, whatever their order and repeats."""
    for i in range(len(a)):
        if a[i] not in b:
            return False
    for i in range(len(b)):
        if b[i] not in a:
            return False
    return True


def repositories_add[
    B: Backend, O: Origin
](
    c: Coordinator[B], mut origin: O, caller: Caller, request: AddRepositoryRequest
) raises RepositoriesRefused -> AddRepositoryResponse:
    """`Repositories.Add`: reads the repository at the URL again and, when its descriptor and fingerprints are the ones confirmed,
    puts the entry they make. Audited as `repository_put`. Raises those of `Discover`, `descriptor_changed`, and those of `Put`."""
    var by = _operator(caller)
    if not is_repository_name(request.name):
        raise RepositoriesRefused(_R.REPOSITORIES_REFUSAL_INVALID_REQUEST)
    var why = valid_reason(request.reason)
    if not why:
        raise RepositoriesRefused(_R.REPOSITORIES_REFUSAL_INVALID_REQUEST)
    var authorization = authorization_of(request.access, request.credential_file)
    var found: Found
    try:
        found = read_repository(origin, c.discovery, request.base_uri, authorization)
    except refused:
        raise _discovered(refused)
    if request.descriptor_sha256 != found.descriptor_sha256 or not _same_names(request.fingerprints, found.fingerprints):
        warn[
            "refused an add: what the repository serves is not what was confirmed",
            "hostkeeper_coordinator_groups.operator_repositories",
        ](Field("repository", ArgStr(request.name.copy())))
        raise RepositoriesRefused(_R.REPOSITORIES_REFUSAL_DESCRIPTOR_CHANGED)
    var suites = List[String]()
    if request.access == ACCESS_HOSTS:
        # The suites of a private repository are host groups' (hostgroups.md section 6.6).
        var groups = c.core.desired.held_copy().host_groups.groups.copy()
        for i in range(len(groups)):
            if len(suites) >= MAX_SUITES:
                break
            suites.append(groups.key_at(i))
    else:
        suites = found.descriptor.channels.copy()
    var repository = Repository(
        request.name.copy(),
        String(KIND_APT),
        found.descriptor.apt_uri(request.base_uri),
        suites^,
        found.descriptor.apt.components.copy(),
        found.fingerprints.copy(),
        found.keyring.copy(),
        request.access.copy(),
        request.credential_file.copy(),
        found.descriptor_bytes.copy(),
        request.base_uri.copy(),
    )
    var put = put_entry(c, by, why.take(), repository^)
    return AddRepositoryResponse(repository=put.repository.copy(), entry=put.entry.copy())


def repositories_remove[
    B: Backend
](c: Coordinator[B], caller: Caller, request: RemoveRepositoryRequest) raises RepositoriesRefused -> RemoveRepositoryResponse:
    """`Repositories.Remove`: removes the repository, which no service may come from (the rollout file's, a host group's package,
    or one with the repository set), and raises the registry's generation by one. Audited as `repository_remove`. Raises
    `unauthorized`, `forbidden`, `invalid_request` (the name or the reason), `unknown_repository`, `in_use`, `store_failed`,
    `audit_unavailable`."""
    var by = _operator(caller)
    if not is_repository_name(request.name):
        raise RepositoriesRefused(_R.REPOSITORIES_REFUSAL_INVALID_REQUEST)
    var why = valid_reason(request.reason)
    if not why:
        raise RepositoriesRefused(_R.REPOSITORIES_REFUSAL_INVALID_REQUEST)
    var audit = entry_of(by, "repository_remove", remove_reason(why.value(), request.name))
    c.repository_naming[].mutex.lock()
    var made = Optional[RemoveRepositoryResponse]()
    var failure = Optional[RepositoriesRefused]()
    try:
        made = Optional[RemoveRepositoryResponse](_remove_named(c, request.name, audit^))
    except e:
        failure = Optional[RepositoriesRefused](e^)
    c.repository_naming[].mutex.unlock()
    if failure:
        raise failure.take()
    return made.take()


def _remove_named[
    B: Backend
](c: Coordinator[B], name: String, var audit: AuditEntry) raises RepositoriesRefused -> RemoveRepositoryResponse:
    var in_use = len(services_naming(c, name)) > 0
    var staged = c.core.desired.stage_open()
    var next = staged.before.repositories.remove(name)
    if not next:
        staged^.abandon()
        raise RepositoriesRefused(_R.REPOSITORIES_REFUSAL_UNKNOWN_REPOSITORY)
    if in_use:
        staged^.abandon()
        raise RepositoriesRefused(_R.REPOSITORIES_REFUSAL_IN_USE)
    staged.after.repositories = next.take()
    var generation = staged.after.repositories.generation
    var done: List[AuditEntry]
    try:
        var open = c.core.ops.open_change_staged(staged^)
        var entries = List[AuditEntry]()
        entries.append(audit^)
        done = c.core.ops.land_staged(open^, entries^)
    except failed:
        raise ops_refusal(failed)
    return RemoveRepositoryResponse(generation=generation, entry=Optional[ProtoEntry](entry_proto(done[0])))
