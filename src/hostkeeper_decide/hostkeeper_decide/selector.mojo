# =============================================================================
# selector.mojo -- which hosts should run a service: the `[service.selector]` table.
# =============================================================================
#
# The port of `Selector`, `RawSelector` and `SelectorError` of
# crates/hostkeeper-coordinator/src/membership.rs. The roles a selector names are roles of the
# service (none named: all of them); the labels are those an operator gave a host, which must all
# match. The rest of membership.rs (the membership of a node, the standing of a service) is not here.
# =============================================================================

from hostkeeper_decide._text import is_name
from hostkeeper_decide.consts import MAX_LABELS, MAX_LABEL_BYTES
from hostkeeper_decide.ordered import SMap, SSet


struct RawSelector(Copyable, Movable):
    """A selector as a rollout file spells it."""

    var roles: List[String]
    """The roles named, in the file's order; none: all of the service's."""
    var labels: SMap[String]
    """The labels a host must carry."""

    def __init__(out self):
        self.roles = List[String]()
        self.labels = SMap[String]()


struct SelectorError(Copyable, Equatable, Movable, Writable):
    """Why a selector is refused. The text follows the service name and `selector`."""

    comptime UNKNOWN_ROLE: Int = 0
    """It names a role the service does not have."""
    comptime BAD_LABEL: Int = 1
    """A label is outside the grammar of the operator's labels."""

    var kind: Int
    """`UNKNOWN_ROLE` or `BAD_LABEL`."""
    var role: String
    """For `UNKNOWN_ROLE`: the role."""

    def __init__(out self, kind: Int, role: String):
        self.kind = kind
        self.role = role.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.role == other.role

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.UNKNOWN_ROLE:
            writer.write("names ", self.role, ", a role it does not have")
        else:
            writer.write("has a bad label: at most 8, each key and value 1 to 32 bytes of [a-z0-9-]")


struct Selector(Copyable, Equatable, Movable):
    """Which hosts should run a service."""

    var roles: SSet
    """The roles selected; always roles of the service."""
    var labels: SMap[String]
    """The labels a host must carry, each with this value."""

    def __init__(out self, var roles: SSet, var labels: SMap[String]):
        self.roles = roles^
        self.labels = labels^

    @staticmethod
    def new(raw: RawSelector, service_roles: SSet) raises SelectorError -> Self:
        """The selector of `raw` over a service whose roles are `service_roles`: no roles means all of them. Raises a
        role the service lacks, or labels beyond the grammar of the operator's labels."""
        for i in range(len(raw.roles)):
            if not service_roles.contains(raw.roles[i]):
                raise SelectorError(SelectorError.UNKNOWN_ROLE, raw.roles[i])
        var bad = len(raw.labels) > MAX_LABELS
        for i in range(len(raw.labels)):
            if not is_name(raw.labels.key_at(i), MAX_LABEL_BYTES) or not is_name(
                raw.labels.value_at(i), MAX_LABEL_BYTES
            ):
                bad = True
        if bad:
            raise SelectorError(SelectorError.BAD_LABEL, String())
        var roles = service_roles.copy()
        if len(raw.roles) > 0:
            roles = SSet()
            for i in range(len(raw.roles)):
                _ = roles.add(raw.roles[i])
        return Self(roles^, raw.labels.copy())

    def selects(self, role: String, has: Optional[SMap[String]]) -> Bool:
        """Whether it selects a host of the role `role` with the labels `has`."""
        if not self.roles.contains(role):
            return False
        for i in range(len(self.labels)):
            if not has:
                return False
            var held = has.value().get(self.labels.key_at(i))
            if not held or held.value() != self.labels.value_at(i):
                return False
        return True

    def __eq__(self, other: Self) -> Bool:
        if self.roles != other.roles or len(self.labels) != len(other.labels):
            return False
        for i in range(len(self.labels)):
            if self.labels.key_at(i) != other.labels.key_at(i):
                return False
            if self.labels.value_at(i) != other.labels.value_at(i):
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
