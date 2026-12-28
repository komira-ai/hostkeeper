# =============================================================================
# decide_types.mojo -- what the decision says: the gates, the skips, why a host is told nothing, and the
# decision itself.
# =============================================================================
#
# The port of the types of crates/hostkeeper-coordinator/src/decide.rs: `Gate` (a rule that is closed at this
# moment and opens by itself or when something changes), `Skip` (a question that does not apply), `Why` (either,
# spelled in snake case for the status), `Decision` (what `decide_why` found for one host and service) and the
# mapping of a decision to the JSON reply (`reply_of`: an update, or nothing: an install and an uninstall go only
# as typed orders). The variants of `Gate` and `Skip` are in the order of the Rust enums. These are plain data:
# the rules that make a decision are `decide.mojo`'s.
# =============================================================================

from hostkeeper_wire import PackageDigest, Reply, Version


@fieldwise_init
struct Gate(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A rule that holds an order back at this moment. The status says it in snake case (`no_slot`). The variants are
    in the order of the Rust enum."""

    var _index: Int

    comptime HALTED = Gate(0)
    """The service is halted: a host reported a failure no version can repair and an operator has not cleared it, and
    the halt holds this host. Checked before every other rule."""
    comptime HALTED_HERE = Gate(1)
    """The host holds a halt of the service of its own that no halt of this coordinator stands for, under a generation
    this coordinator has issued: it refuses every order of the service until a greater one. Checked right after
    `HALTED`."""
    comptime STALE_HALT_HERE = Gate(2)
    """As `HALTED_HERE`, under a generation above any this coordinator has issued."""
    comptime HELD = Gate(3)
    """An operator holds the pair: it is ordered nothing until the hold is released."""
    comptime BAD = Gate(4)
    """The desired version is marked bad."""
    comptime BELOW_MIN_VERSION = Gate(5)
    """The desired version is below the minimum version that applies to the host."""
    comptime UPDATING = Gate(6)
    """The host is updating this service."""
    comptime CORDONED_FOR_REPAIR = Gate(7)
    """The host is cordoned for repair. Before `BUSY_ELSEWHERE`."""
    comptime BUSY_ELSEWHERE = Gate(8)
    """The host is updating another service or has an order outstanding for one, or is in its turn of a maintenance
    run."""
    comptime NO_SLOT = Gate(9)
    """As many hosts of the host's role hold an update slot of the service as the desired state's `max_updating` of
    the role lets."""
    comptime QUIET = Gate(10)
    """The coordinator started less than its quiet start ago."""
    comptime CANARY_WAIT = Gate(11)
    """No longer given: a canary is the first stage of the update plan."""
    comptime BAKING = Gate(12)
    """The hosts of the plan's current stage run the desired version, and some have not yet baked; the host waits for
    a later stage."""
    comptime PAUSED = Gate(13)
    """An operator paused the service's update plan."""
    comptime ADVANCE_WAIT = Gate(14)
    """The host waits for a stage the plan enters only by an operator's Advance."""
    comptime STAGE_FAILED = Gate(15)
    """A host of the plan's current stage failed the desired version and is still eligible; the host waits for a later
    stage."""
    comptime STAGE_WAIT = Gate(16)
    """The host waits for a later stage while the current one fills and updates."""
    comptime BELOW_MIN_UP = Gate(17)
    """Ordering the host would leave fewer live hosts of its role up than the desired state's `min_up` of the role."""
    comptime ROLLOUT_ELSEWHERE = Gate(18)
    """The service's rollout is not live and other services' are, as many as the coordinator's `--live-rollouts` lets
    be."""
    comptime INSTALL_ORDER = Gate(19)
    """In a host group: a package listed before this one is not installed on the host yet, can be, and was not
    declined by the host at its desired version. The install waits, and takes no place of its plan."""
    comptime UNINSTALL_ORDER = Gate(20)
    """In a host group: a package whose uninstall goes before this one's is still on the host. The uninstall waits."""
    comptime MOVING = Gate(21)
    """In a host group: the host was moved into its group and its move has not started or is not over."""

    comptime COUNT: Int = 22
    """How many variants there are."""

    def as_str(self) -> StaticString:
        """The snake case spelling the status uses."""
        if self._index == 0:
            return "halted"
        if self._index == 1:
            return "halted_here"
        if self._index == 2:
            return "stale_halt_here"
        if self._index == 3:
            return "held"
        if self._index == 4:
            return "bad"
        if self._index == 5:
            return "below_min_version"
        if self._index == 6:
            return "updating"
        if self._index == 7:
            return "cordoned_for_repair"
        if self._index == 8:
            return "busy_elsewhere"
        if self._index == 9:
            return "no_slot"
        if self._index == 10:
            return "quiet"
        if self._index == 11:
            return "canary_wait"
        if self._index == 12:
            return "baking"
        if self._index == 13:
            return "paused"
        if self._index == 14:
            return "advance_wait"
        if self._index == 15:
            return "stage_failed"
        if self._index == 16:
            return "stage_wait"
        if self._index == 17:
            return "below_min_up"
        if self._index == 18:
            return "rollout_elsewhere"
        if self._index == 19:
            return "install_order"
        if self._index == 20:
            return "uninstall_order"
        return "moving"

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


@fieldwise_init
struct Skip(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A question that does not apply to this host and service: there is nothing to decide. The status says it in
    snake case (`up_to_date`). The variants are in the order of the Rust enum."""

    var _index: Int

    comptime NO_DESIRED = Skip(0)
    """The service has no desired state."""
    comptime NOT_A_MEMBER = Skip(1)
    """The service is not one the coordinator manages or not assigned to the host, an operator excluded the host from
    it, or the coordinator has not heard from the host for it."""
    comptime UP_TO_DATE = Skip(2)
    """The host runs the desired version."""
    comptime FAILED_HERE = Skip(3)
    """The host failed an update or an install to the desired version, or the uninstall it is ordered."""
    comptime DEFERRED = Skip(4)
    """The host declined an update to the desired version, or the uninstall it is ordered, and its wait is not over."""
    comptime UNSUPPORTED = Skip(5)
    """The pair needs an install, an uninstall or a rollback and the host's agent did not announce that it takes it,
    or the service is the host's agent itself, installed at the desired version while the agent kept running
    another."""
    comptime NO_DIGEST = Skip(6)
    """The pair needs an install, and the desired version has no package digest to install."""
    comptime NO_PACKAGE_FOR_PLATFORM = Skip(7)
    """The desired version's release index lists no package for the host's platform. Nothing decides it now; the
    variant keeps the reason the status spells."""
    comptime NO_TARGET = Skip(8)
    """The desired version was set with targets and none for the host's platform."""
    comptime NO_BUILD_FOR_HOST = Skip(9)
    """The desired version's list for the host's platform has no entry whose installer the host's daemon lists, and
    the host does not run the service."""
    comptime INSTALLER_DROPPED = Skip(10)
    """The host runs the service with an installer the desired version's list has no entry of, or its daemon no longer
    lists."""

    comptime COUNT: Int = 11
    """How many variants there are."""

    def as_str(self) -> StaticString:
        """The snake case spelling the status uses."""
        if self._index == 0:
            return "no_desired"
        if self._index == 1:
            return "not_a_member"
        if self._index == 2:
            return "up_to_date"
        if self._index == 3:
            return "failed_here"
        if self._index == 4:
            return "deferred"
        if self._index == 5:
            return "unsupported"
        if self._index == 6:
            return "no_digest"
        if self._index == 7:
            return "no_package_for_platform"
        if self._index == 8:
            return "no_target"
        if self._index == 9:
            return "no_build_for_host"
        return "installer_dropped"

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


struct Why(Copyable, Equatable, Movable, Writable):
    """Why a host is told nothing, as the status says it in `hold`: a gate or a skip, each in its own snake case
    spelling (`"no_slot"`, `"up_to_date"`)."""

    var is_gate: Bool
    """Whether it is a gate that is closed; else a question that does not apply."""
    var closed: Gate
    """The gate, when `is_gate`."""
    var skipped: Skip
    """The skip, when not `is_gate`."""

    def __init__(out self, is_gate: Bool, closed: Gate, skipped: Skip):
        self.is_gate = is_gate
        self.closed = closed
        self.skipped = skipped

    @staticmethod
    def gate(closed: Gate) -> Self:
        """A gate that is closed."""
        return Self(True, closed, Skip.NO_DESIRED)

    @staticmethod
    def skip(skipped: Skip) -> Self:
        """A question that does not apply."""
        return Self(False, Gate.HALTED, skipped)

    def as_str(self) -> StaticString:
        """The snake case spelling of the gate or the skip."""
        if self.is_gate:
            return self.closed.as_str()
        return self.skipped.as_str()

    def __eq__(self, other: Self) -> Bool:
        if self.is_gate != other.is_gate:
            return False
        if self.is_gate:
            return self.closed == other.closed
        return self.skipped == other.skipped

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


struct Decision(Copyable, Equatable, Movable, Writable):
    """What `decide_why` found for one host and service: an update, an install or an uninstall to order, or why the
    host is told nothing (a gate that is closed, or a question that does not apply). Made by `Decision.update`,
    `install`, `uninstall`, `gate` and `skip`."""

    comptime UPDATE: Int = 0
    """Tell the host to update to `version`."""
    comptime INSTALL: Int = 1
    """Tell the host to install the service at `version`, from the package `digest`."""
    comptime UNINSTALL: Int = 2
    """Tell the host, which runs `running` of the service, to uninstall it."""
    comptime GATE: Int = 3
    """Tell it nothing: a gate is closed."""
    comptime SKIP: Int = 4
    """Tell it nothing: the question does not apply."""

    var kind: Int
    """`UPDATE`, `INSTALL`, `UNINSTALL`, `GATE` or `SKIP`."""
    var version: Optional[Version]
    """The desired version, of an `UPDATE` and an `INSTALL`."""
    var digest: Optional[PackageDigest]
    """The digest of the package for the host's platform, as CI set it, of an `INSTALL`."""
    var index_digest: Optional[PackageDigest]
    """The digest of the release index `digest` was taken from, when CI set an index, of an `INSTALL`."""
    var order_id: Optional[String]
    """The order id of the uninstall the operator's `Unassign` ordered, of an `UNINSTALL`."""
    var running: Optional[Version]
    """The version the host runs, which the uninstall is tracked against, of an `UNINSTALL`."""
    var closed: Gate
    """The gate that is closed, of a `GATE`."""
    var skipped: Skip
    """The question that does not apply, of a `SKIP`."""

    def __init__(out self, kind: Int):
        """A decision of `kind` with every field at its empty value; the constructors below fill the ones the kind
        uses."""
        self.kind = kind
        self.version = Optional[Version]()
        self.digest = Optional[PackageDigest]()
        self.index_digest = Optional[PackageDigest]()
        self.order_id = Optional[String]()
        self.running = Optional[Version]()
        self.closed = Gate.HALTED
        self.skipped = Skip.NO_DESIRED

    @staticmethod
    def update(var version: Version) -> Self:
        """Tell the host to update to `version`."""
        var out = Self(Self.UPDATE)
        out.version = Optional[Version](version^)
        return out^

    @staticmethod
    def install(var version: Version, var digest: PackageDigest, var index_digest: Optional[PackageDigest]) -> Self:
        """Tell the host to install the service at `version`, from the package `digest` (taken from the release
        index `index_digest`, when CI set one)."""
        var out = Self(Self.INSTALL)
        out.version = Optional[Version](version^)
        out.digest = Optional[PackageDigest](digest^)
        out.index_digest = index_digest^
        return out^

    @staticmethod
    def uninstall(var order_id: String, var running: Version) -> Self:
        """Tell the host, which runs `running` of the service, to uninstall it by the order `order_id`."""
        var out = Self(Self.UNINSTALL)
        out.order_id = Optional[String](order_id^)
        out.running = Optional[Version](running^)
        return out^

    @staticmethod
    def gate(closed: Gate) -> Self:
        """Tell it nothing: the gate `closed` is closed."""
        var out = Self(Self.GATE)
        out.closed = closed
        return out^

    @staticmethod
    def skip(skipped: Skip) -> Self:
        """Tell it nothing: the question `skipped` does not apply."""
        var out = Self(Self.SKIP)
        out.skipped = skipped
        return out^

    def is_order(self) -> Bool:
        """Whether the host is told to update, install or uninstall."""
        return self.kind <= Self.UNINSTALL

    def why(self) -> Optional[Why]:
        """Why the host is told nothing, or none when it is told to update, install or uninstall."""
        if self.kind == Self.GATE:
            return Optional[Why](Why.gate(self.closed))
        if self.kind == Self.SKIP:
            return Optional[Why](Why.skip(self.skipped))
        return Optional[Why]()

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.UPDATE:
            return self.version == other.version
        if self.kind == Self.INSTALL:
            return (
                self.version == other.version
                and self.digest == other.digest
                and self.index_digest == other.index_digest
            )
        if self.kind == Self.UNINSTALL:
            return self.order_id == other.order_id and self.running == other.running
        if self.kind == Self.GATE:
            return self.closed == other.closed
        return self.skipped == other.skipped

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """A line a failed assertion shows: the kind and what it carries."""
        if self.kind == Self.UPDATE:
            writer.write("update ", self.version.value())
        elif self.kind == Self.INSTALL:
            writer.write("install ", self.version.value(), " ", self.digest.value())
            if self.index_digest:
                writer.write(" index ", self.index_digest.value())
        elif self.kind == Self.UNINSTALL:
            writer.write("uninstall ", self.order_id.value(), " running ", self.running.value())
        elif self.kind == Self.GATE:
            writer.write("gate ", self.closed)
        else:
            writer.write("skip ", self.skipped)


def reply_of(decision: Decision) -> Reply:
    """The JSON reply the decision says: an update, or nothing (an install and an uninstall go only as typed orders):
    `decide_in`'s mapping of `decide_why`."""
    if decision.kind == Decision.UPDATE:
        return Reply.update(decision.version.value())
    return Reply.nothing()
