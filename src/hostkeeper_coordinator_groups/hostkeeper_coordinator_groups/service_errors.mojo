# =============================================================================
# service_errors.mojo -- why the desired state was not set (`SetError`) and why a CI token was not accepted (`CiRefused`).
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/service_errors.rs: the refusals of the service's calls that take CI's token. Every
# refusal is decided before anything changes: a refused set leaves the state file, the ops file and memory as they were.
#
# Differences from the Rust: `SetError` is one struct with the variant's `kind` and the payload that variant carries, and the
# conversions the Rust makes with `From` are the constructors `of_write` and `of_release`; the texts are the Rust's `#[error]`
# texts word for word.
# =============================================================================

from hostkeeper_release.target_error import TargetError

from hostkeeper_coordinator_store.errors import DesiredError, OpsError, StoreError
from hostkeeper_coordinator_store.write_record import WriteError

from hostkeeper_coordinator_fleet.releases import ReleaseRefused


struct SetError(Copyable, Movable, Writable):
    """Why the desired state was not set."""

    comptime UNAUTHORIZED: Int = 0
    """The caller has no valid CI token: no bearer, or the verifier refused it (`detail` is the verifier's short reason; the
    operator token is refused like any bad token)."""
    comptime UNAVAILABLE: Int = 1
    """The token's issuer keys could not be fetched."""
    comptime INVALID: Int = 2
    """The body is no desired state (`desired`)."""
    comptime STORE: Int = 3
    """The state file could not be written (`store`)."""
    comptime OPS: Int = 4
    """The ops file could not be written (`ops`): for a set of a service, the desired state is set, and the halt the updater raised,
    which the set lifts, stands; setting the same state again is safe and tries the lift again. For a set in host groups, whose
    desired state and audit entries are one commit, nothing is set; `OpsError.DESIRED_CHANGED` there means the desired state
    changed in the store each time the set was decided."""
    comptime FORBIDDEN: Int = 5
    """The allow-list entry that admitted the token does not name this service, or names `host_groups` that exclude where the set
    would deploy."""
    comptime BELOW_MIN_VERSION: Int = 6
    """The version is below the service's `min_version`."""
    comptime UNPARSEABLE_VERSION: Int = 7
    """The service's `version_scheme` cannot order the version."""
    comptime BAD_VERSION: Int = 8
    """The version is marked bad: only the operator's unmark or a force lifts the mark."""
    comptime DIGEST_CONFLICT: Int = 9
    """CI set the version before with another package digest: a changed artifact for a version."""
    comptime TARGET_INVALID: Int = 10
    """The set's targets break a rule of the release (`target`)."""
    comptime RELEASE_EXISTS: Int = 11
    """The version was set before as another release."""
    comptime REPOSITORY_UNKNOWN: Int = 12
    """A repository entry names a repository the registry does not hold."""
    comptime NOT_IN_HOST_GROUP: Int = 13
    """The set names a host group that does not exist or does not list the package, or names none and no group lists it."""
    comptime AMBIGUOUS_HOST_GROUP: Int = 14
    """The set names `if_generation` and no group, and more than one group lists the package."""
    comptime LIMITS_IN_HOST_GROUP: Int = 15
    """The set carries `max_updating` or `min_up`, which are a group's policy."""

    var kind: Int
    var detail: String
    var desired: Optional[DesiredError]
    var store: Optional[StoreError]
    var ops: Optional[OpsError]
    var target: Optional[TargetError]

    def __init__(out self, kind: Int):
        self.kind = kind
        self.detail = String()
        self.desired = Optional[DesiredError]()
        self.store = Optional[StoreError]()
        self.ops = Optional[OpsError]()
        self.target = Optional[TargetError]()

    @staticmethod
    def unauthorized(why: String) -> Self:
        """`unauthorized: <why>`."""
        var out = Self(Self.UNAUTHORIZED)
        out.detail = why.copy()
        return out^

    @staticmethod
    def invalid(why: DesiredError) -> Self:
        """A refusal of the desired state itself (`Invalid(#[from] DesiredError)`)."""
        var out = Self(Self.INVALID)
        out.desired = Optional[DesiredError](why.copy())
        return out^

    @staticmethod
    def of_store(why: StoreError) -> Self:
        """The state file could not be written."""
        var out = Self(Self.STORE)
        out.store = Optional[StoreError](why.copy())
        return out^

    @staticmethod
    def of_ops(why: OpsError) -> Self:
        """The ops file could not be written."""
        var out = Self(Self.OPS)
        out.ops = Optional[OpsError](why.copy())
        return out^

    @staticmethod
    def target_invalid(why: TargetError) -> Self:
        """`target_invalid: <why>`."""
        var out = Self(Self.TARGET_INVALID)
        out.target = Optional[TargetError](why)
        return out^

    @staticmethod
    def of_write(why: WriteError) -> Self:
        """`From<WriteError>`: a generation conflict and a store that keeps no record are refusals of the desired state, a store
        failure is the store's."""
        if why.kind == WriteError.CONFLICT:
            return Self.invalid(DesiredError.generation_conflict(why.asked, why.now))
        if why.kind == WriteError.UNRECORDED:
            return Self.invalid(DesiredError.unrecorded())
        return Self.of_store(why.store)

    @staticmethod
    def of_release(why: ReleaseRefused) -> Self:
        """The refusal of the targets of a set (`releases::checked`'s `SetError`): a refusal of the desired state, or a rule of
        the release."""
        if why.desired:
            return Self.invalid(why.desired.value())
        return Self.target_invalid(why.target.value())

    def reason(self) -> Optional[String]:
        """The closed reason token of a refusal of the version itself (`below_min_version`, `unparseable_version`, `bad_version`,
        `digest_conflict`, `release_exists`, `repository_unknown`), of its release index (`index_invalid`,
        `index_digest_mismatch`), of its targets (`target_invalid`) or of its host group (`not_in_host_group`,
        `ambiguous_host_group`, `limits_in_host_group`), which the answer says; none for every other error."""
        if self.kind == Self.INVALID:
            return self.desired.value().reason()
        var token = Optional[String]()
        if self.kind == Self.BELOW_MIN_VERSION:
            token = Optional[String](String("below_min_version"))
        elif self.kind == Self.UNPARSEABLE_VERSION:
            token = Optional[String](String("unparseable_version"))
        elif self.kind == Self.BAD_VERSION:
            token = Optional[String](String("bad_version"))
        elif self.kind == Self.DIGEST_CONFLICT:
            token = Optional[String](String("digest_conflict"))
        elif self.kind == Self.TARGET_INVALID:
            token = Optional[String](String("target_invalid"))
        elif self.kind == Self.RELEASE_EXISTS:
            token = Optional[String](String("release_exists"))
        elif self.kind == Self.REPOSITORY_UNKNOWN:
            token = Optional[String](String("repository_unknown"))
        elif self.kind == Self.NOT_IN_HOST_GROUP:
            token = Optional[String](String("not_in_host_group"))
        elif self.kind == Self.AMBIGUOUS_HOST_GROUP:
            token = Optional[String](String("ambiguous_host_group"))
        elif self.kind == Self.LIMITS_IN_HOST_GROUP:
            token = Optional[String](String("limits_in_host_group"))
        return token^

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.UNAUTHORIZED:
            writer.write("unauthorized: ", self.detail)
        elif self.kind == Self.UNAVAILABLE:
            writer.write("the issuer's keys are unavailable")
        elif self.kind == Self.INVALID:
            writer.write(self.desired.value())
        elif self.kind == Self.STORE:
            writer.write(self.store.value())
        elif self.kind == Self.OPS:
            writer.write(self.ops.value())
        elif self.kind == Self.FORBIDDEN:
            writer.write("the token may not set this service")
        elif self.kind == Self.BELOW_MIN_VERSION:
            writer.write("below_min_version: the version is below the service's min_version")
        elif self.kind == Self.UNPARSEABLE_VERSION:
            writer.write("unparseable_version: the service's version scheme cannot read the version")
        elif self.kind == Self.BAD_VERSION:
            writer.write("bad_version: the version is marked bad")
        elif self.kind == Self.DIGEST_CONFLICT:
            writer.write("digest_conflict: the version was set before with another package digest")
        elif self.kind == Self.TARGET_INVALID:
            writer.write("target_invalid: ", self.target.value())
        elif self.kind == Self.RELEASE_EXISTS:
            writer.write("release_exists: the version was set before as another release")
        elif self.kind == Self.REPOSITORY_UNKNOWN:
            writer.write("repository_unknown: a repository entry names a repository the registry lacks")
        elif self.kind == Self.NOT_IN_HOST_GROUP:
            writer.write("not_in_host_group: no such group lists the package")
        elif self.kind == Self.AMBIGUOUS_HOST_GROUP:
            writer.write("ambiguous_host_group: more than one group lists the package")
        else:
            writer.write("limits_in_host_group: the limits are the group's policy")


struct CiRefused(Copyable, Equatable, Movable, Writable):
    """Why a CI token was not accepted."""

    comptime UNAUTHORIZED: Int = 0
    """No bearer, or the verifier refused it (`detail` is the verifier's short reason; the operator token is refused like any bad
    token)."""
    comptime UNAVAILABLE: Int = 1
    """The token's issuer keys could not be fetched."""

    var kind: Int
    var detail: String

    def __init__(out self, kind: Int, detail: String = ""):
        self.kind = kind
        self.detail = detail.copy()

    def into_set_error(self) -> SetError:
        """`From<CiRefused> for SetError`."""
        if self.kind == Self.UNAVAILABLE:
            return SetError(SetError.UNAVAILABLE)
        return SetError.unauthorized(self.detail)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.detail == other.detail

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.UNAVAILABLE:
            writer.write("the issuer's keys are unavailable")
        else:
            writer.write("unauthorized: ", self.detail)
