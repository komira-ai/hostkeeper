# =============================================================================
# words.mojo -- the words of a heartbeat that the order and the ports share.
# =============================================================================
#
# Part of crates/hostkeeper-link/src/beat.rs: `Feature` with its list of
# announced names and `Features`, and the `Health` and `Liveness` words. They are
# here and not in `beat` because `order` (a verdict is shaped by the features a
# reply advertised) and `ports` (an observation holds a liveness and a health) are
# imported by `beat`, and Mojo has no cyclic imports. `beat` imports them again, so
# `from hostkeeper_link.beat import Feature` names the same type.
#
# `ANNOUNCED` and the lists of the features the loop adds are functions, since a
# `comptime` list of structs is not a value Mojo can index at run time.
# =============================================================================

from hostkeeper_wire import ORDER_FEATURE, VERDICT_ACKS_FEATURE


struct Feature(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A feature of the coordinator's side that the daemon can use, by its wire name."""

    var _value: Int

    comptime DEFERRED_V1 = Feature(0)
    """`deferred-v1`: report a deferral, and decline its target until the retry time."""
    comptime HALT_V1 = Feature(1)
    """`halt-v1`: report a halt as one, and keep the clear generations of the reply."""
    comptime HEARTBEAT_V2 = Feature(2)
    """`heartbeat-v2`: the heartbeat lists every service installed. The daemon always does, so nothing it does depends on the
    coordinator advertising it."""
    comptime FORCED_V1 = Feature(3)
    """`forced-v1`: run the forced update."""
    comptime ORDER_V1 = Feature(4)
    """`order-v1`: the JSON route's update answer carries the order's id, try and package digest."""
    comptime VERDICT_ACKS_V1 = Feature(5)
    """`verdict-acks-v1`: the coordinator names the verdicts it has stored, by service, order id and try."""
    comptime GRPC_V1 = Feature(6)
    """`grpc-v1`: the coordinator serves the heartbeat as gRPC over HTTP/2 on its heartbeat listener; the daemon uses it for the
    next heartbeat."""
    comptime INSTALL_V1 = Feature(7)
    """`install-v1`: the daemon runs the `install` and `uninstall` orders of the gRPC route. It says what the loop takes."""
    comptime ABORT_V1 = Feature(8)
    """`abort-v1`: the daemon runs the `abort` order of the gRPC route, beside the order it stops."""
    comptime CLEAR_RECORD_V1 = Feature(9)
    """`clear-record-v1`: the daemon runs the `clear_record` order of the gRPC route and reports its verdict."""
    comptime TARGET_V1 = Feature(10)
    """`target-v1`: the daemon takes the `target` entry of an `update`, `force` or `install` of the gRPC route and lists its
    `installers` in the heartbeat."""
    comptime REPOSITORIES_V1 = Feature(11)
    """`repositories-v1`: the daemon writes the repository sets the coordinator sends and reports what it holds. Announced only
    by a daemon with a repository configuration to manage; it is not in `ANNOUNCED`, and the loop adds it."""
    comptime FACTS_V1 = Feature(12)
    """`facts-v1`: the daemon writes the host's facts the coordinator sends to its facts file before it acts on the order of the
    same reply, and reports the generation the file holds. Announced only by a daemon with a facts file."""
    comptime PRIVATE_REPOSITORY_V1 = Feature(13)
    """`private-repository-v1`: the daemon reads the files of a private repository from the coordinator. Read from a reply here;
    this port announces it never."""
    comptime OPERATOR_KEYS_V1 = Feature(14)
    """`operator-keys-v1`: the daemon writes the operator keys the coordinator sends. Read from a reply here; announced never."""
    comptime SSH_V1 = Feature(15)
    """`ssh-v1`: the daemon sets sshd up from the access the coordinator sends. Read from a reply here; announced never."""
    comptime PREREQUISITES_V1 = Feature(16)
    """`prerequisites-v1`: the daemon makes sure of the host prerequisites the coordinator sends. Read from a reply here;
    announced never."""
    comptime MAINTENANCE_V1 = Feature(17)
    """`maintenance-v1`: the daemon reports its host's maintenance and takes the `maintain` order. Read from a reply here;
    announced never."""
    comptime HOST_HEALTH_V1 = Feature(18)
    """`host-health-v1`: the daemon reports its host's hardware health. Read from a reply here; announced never."""
    comptime FORCE_ROLLBACK_V1 = Feature(19)
    """`force-rollback-v1`: the daemon takes the `force_rollback` order, the hooked update to a version below the one it runs.
    Announced only once the coordinator advertised it; not in `ANNOUNCED`."""

    def __init__(out self, value: Int):
        self._value = value

    def as_str(self) -> StaticString:
        """Its wire name."""
        if self._value == 0:
            return "deferred-v1"
        if self._value == 1:
            return "halt-v1"
        if self._value == 2:
            return "heartbeat-v2"
        if self._value == 3:
            return "forced-v1"
        if self._value == 4:
            return ORDER_FEATURE
        if self._value == 5:
            return VERDICT_ACKS_FEATURE
        if self._value == 6:
            return "grpc-v1"
        if self._value == 7:
            return "install-v1"
        if self._value == 8:
            return "abort-v1"
        if self._value == 9:
            return "clear-record-v1"
        if self._value == 10:
            return "target-v1"
        if self._value == 11:
            return "repositories-v1"
        if self._value == 12:
            return "facts-v1"
        if self._value == 13:
            return "private-repository-v1"
        if self._value == 14:
            return "operator-keys-v1"
        if self._value == 15:
            return "ssh-v1"
        if self._value == 16:
            return "prerequisites-v1"
        if self._value == 17:
            return "maintenance-v1"
        if self._value == 18:
            return "host-health-v1"
        return "force-rollback-v1"

    @staticmethod
    def parse(name: String) -> Optional[Feature]:
        """The feature of a wire name; none for a name the daemon does not know."""
        for value in range(20):
            var feature = Feature(value)
            if String(feature.as_str()) == name:
                return Optional[Feature](feature)
        return None

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


def ANNOUNCED() -> List[Feature]:
    """The features every heartbeat announces, in this order. Each names something the loop does: `install-v1`, `abort-v1`,
    `clear-record-v1` and `target-v1` are here because the loop hands those orders to the executor."""
    var out = List[Feature]()
    out.append(Feature.DEFERRED_V1)
    out.append(Feature.HALT_V1)
    out.append(Feature.HEARTBEAT_V2)
    out.append(Feature.FORCED_V1)
    out.append(Feature.ORDER_V1)
    out.append(Feature.VERDICT_ACKS_V1)
    out.append(Feature.GRPC_V1)
    out.append(Feature.INSTALL_V1)
    out.append(Feature.ABORT_V1)
    out.append(Feature.CLEAR_RECORD_V1)
    out.append(Feature.TARGET_V1)
    return out^


comptime REPOSITORIES: Feature = Feature.REPOSITORIES_V1
"""The feature a daemon with a repository sink announces after `ANNOUNCED`."""

comptime FACTS: Feature = Feature.FACTS_V1
"""The feature a daemon with a facts sink announces after `ANNOUNCED` (and `REPOSITORIES`, when it announces that)."""

comptime FORCE_ROLLBACK: Feature = Feature.FORCE_ROLLBACK_V1
"""The feature every daemon announces to a coordinator that advertises it: the loop hands a `force_rollback` order to the
executor."""


struct Features(Copyable, Equatable, Movable):
    """The features the coordinator's last reply advertised: none until a reply came, and none from a coordinator that
    advertises nothing, which is then served the old shapes."""

    var _features: List[Feature]

    def __init__(out self):
        self._features = List[Feature]()

    @staticmethod
    def of(advertised: List[Feature]) -> Features:
        """The features `advertised`."""
        var out = Features()
        out._features = advertised.copy()
        return out^

    def has(self, feature: Feature) -> Bool:
        """Whether the reply advertised `feature`."""
        for i in range(len(self._features)):
            if self._features[i] == feature:
                return True
        return False

    def list(self) -> List[Feature]:
        """The advertised features, in the order they were given."""
        return self._features.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._features == other._features

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Health(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Whether a service serves what it should."""

    var _value: Int

    comptime HEALTHY = Health(0)
    comptime UNHEALTHY = Health(1)
    """It does not, or the observer cannot tell."""
    comptime ABSENT = Health(2)
    """It is installed and has never run."""

    def __init__(out self, value: Int):
        self._value = value

    def as_str(self) -> StaticString:
        """Its wire name."""
        if self._value == 0:
            return "healthy"
        if self._value == 1:
            return "unhealthy"
        return "absent"

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


struct Liveness(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The state of a service's units, as the service manager reports it (design 5.8)."""

    var _value: Int

    comptime RUNNING = Liveness(0)
    comptime STOPPED = Liveness(1)
    comptime TRANSITIONING = Liveness(2)
    comptime ABSENT = Liveness(3)
    comptime UNOBSERVED = Liveness(4)
    """The observation failed; never read as absent or stopped."""
    comptime UNMONITORED = Liveness(5)
    """The package names no units to run."""

    def __init__(out self, value: Int):
        self._value = value

    def as_str(self) -> StaticString:
        """Its word in a heartbeat."""
        if self._value == 0:
            return "running"
        if self._value == 1:
            return "stopped"
        if self._value == 2:
            return "transitioning"
        if self._value == 3:
            return "absent"
        if self._value == 4:
            return "unobserved"
        return "unmonitored"

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())
