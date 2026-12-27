# =============================================================================
# desired.mojo -- the desired state of a service: its version and the limits per role.
# =============================================================================
#
# The port of the data of crates/hostkeeper-coordinator/src/desired.rs: `RoleLimits` (with its
# defaults: `max_updating` 1, and 2 for `daemon` and `mac-daemon`; `min_up` 0) and `Desired`. What
# the decision reads is the version, `max_updating_of` and `min_up_of`. The release digest and the
# release index are plain optionals here (the decision reads a build through the kept releases, not
# through them); the store of the state is not here. `Desired.parse` (the JSON of a state, with its checks) is a
# placeholder until the port.
# =============================================================================

from hostkeeper_wire import PackageDigest, Version

from hostkeeper_decide.consts import FORMAT_ROLES
from hostkeeper_decide.ordered import SMap


def default_max_updating(role: String) -> Int:
    """The `max_updating` of a role the state names no limit for: 2 for `daemon` and `mac-daemon`, else 1."""
    if role == "daemon" or role == "mac-daemon":
        return 2
    return 1


struct RoleLimits(Copyable, Equatable, Movable):
    """A count per role: the `max_updating` or the `min_up` of a desired state."""

    var _limits: SMap[Int]

    def __init__(out self):
        """No role named."""
        self._limits = SMap[Int]()

    @staticmethod
    def from_pairs(roles: List[String], counts: List[Int]) -> Self:
        """The limits that name `roles[i]` as `counts[i]`, as `RoleLimits::from([(role, n), ...])`."""
        var out = Self()
        for i in range(len(roles)):
            out._limits.put(roles[i], counts[i])
        return out^

    @staticmethod
    def max_updating_default() -> Self:
        """The default `max_updating`: the four roles of the format, each at its default."""
        var out = Self()
        var roles = FORMAT_ROLES()
        for i in range(len(roles)):
            out._limits.put(roles[i], default_max_updating(roles[i]))
        return out^

    def get(self, role: String) -> Optional[Int]:
        """The limit named for `role`, if one is."""
        return self._limits.get(role)

    def set(mut self, role: String, n: Int):
        """Names the limit of `role` as `n`."""
        self._limits.put(role, n)

    def roles(self) -> List[String]:
        """The roles named, in name order."""
        return self._limits.keys()

    def max_updating_of(self, role: String) -> Int:
        """The `max_updating` of `role`: the one named, else the default of the role."""
        var found = self._limits.get(role)
        if found:
            return found.value()
        return default_max_updating(role)

    def min_up_of(self, role: String) -> Int:
        """The `min_up` of `role`: the one named, else 0."""
        var found = self._limits.get(role)
        if found:
            return found.value()
        return 0

    def __eq__(self, other: Self) -> Bool:
        if len(self._limits) != len(other._limits):
            return False
        for i in range(len(self._limits)):
            if self._limits.key_at(i) != other._limits.key_at(i):
                return False
            if self._limits.value_at(i) != other._limits.value_at(i):
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct DesiredError(Copyable, Equatable, Movable, Writable):
    """Why a desired state is refused (`DesiredError::Malformed`): the text says what is wrong."""

    var text: String
    """What is wrong."""

    def __init__(out self, text: String):
        self.text = text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("malformed desired state: ", self.text)


struct Desired(Copyable, Movable):
    """The desired state of one service."""

    var version: Version
    """The version every host of the service should run."""
    var max_updating: RoleLimits
    """The most hosts of a role that may update at once."""
    var min_up: RoleLimits
    """The fewest hosts of a role that must stay up."""
    var release_digest: Optional[PackageDigest]
    """The digest of the package the version was set with, if one was."""
    var release_index: Optional[String]
    """The digest of the release index the version was set with, if one was; exclusive with `release_digest`."""

    def __init__(out self, var version: Version, var max_updating: RoleLimits, var min_up: RoleLimits):
        """A desired state with no release digest and no release index."""
        self.version = version^
        self.max_updating = max_updating^
        self.min_up = min_up^
        self.release_digest = Optional[PackageDigest]()
        self.release_index = Optional[String]()

    @staticmethod
    def parse(text: String) raises DesiredError -> Self:
        """The desired state of the JSON `text`: its `version`, an optional `max_updating` (the default limits when
        absent) and an optional `min_up`, checked as `Desired::parse` checks them. Raises `DesiredError`."""
        # placeholder until the port
        raise DesiredError("not ported yet")

