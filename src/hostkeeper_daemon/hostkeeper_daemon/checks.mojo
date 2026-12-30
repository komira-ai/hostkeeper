# =============================================================================
# checks.mojo -- the daemon's own checks of an order, each a function that answers with a closed `Refusal` token.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/checks.rs (docs/design/hostkeeper-design.md, section 5.1).
#
# The grammars are those of `hostkeeper_config.names`; the package digest is the form the protobuf files fix. The manifest's
# `name`, `version` and `min_hostkeeper` are checked by the manifest's loader, which the update and force verbs call with the
# order's service and version.
#
# `Checks` says which of these an order is held to: every one for a hooked order, every one but `busy` and the standing halt for
# a `force` (`Checks.for_force`).
#
# Deviations from the Rust:
#   * `Result<(), Refusal>` is a typed raise: every check raises the `Refusal` where Rust returns `Err(refusal)`.
#   * `compare_versions` gives -1, 0 or 1 (`hostkeeper_wire.version.host_order`) where Rust gives an `Ordering`.
#   * `Check` is a struct with a `kind` and comptime constants; `Checks` is a bit mask of the checks it skips (Rust holds a
#     static slice), and `skipped()` gives them as a list, in `Check.all()` order.
#   * `TryRule` is a struct with a `kind` and its answer or refusal, with one constructor per variant (`run`, `answered`,
#     `refused`); a row is compared by those fields.
#   * `force_allowed` takes the `Lifecycle` of `installed`, which this module imports besides `refusal` and `order_types`.
#   * `SELF_SERVICE` is `order_types.SELF_SERVICE` (Rust: `verbs::force::SELF_SERVICE`).
# =============================================================================

from hostkeeper_config.names import ServiceName, Version
from hostkeeper_hook import VerdictKind
from hostkeeper_steps.record import Finished, Record, State
from hostkeeper_wire.version import host_order

from hostkeeper_daemon.installed import Lifecycle
from hostkeeper_daemon.order_types import SELF_SERVICE, HookedVerb, PackageDigest
from hostkeeper_daemon.refusal import Refusal


def service_name(text: String) raises Refusal -> ServiceName:
    """A service name (`hostkeeper_config.names.is_service_name`); `invalid_order` when it is none."""
    try:
        return ServiceName.parse(text)
    except e:
        raise Refusal.INVALID_ORDER


def version(text: String) raises Refusal -> Version:
    """A version (`hostkeeper_config.names.is_version`); `invalid_order` when it is none."""
    try:
        return Version.parse(text)
    except e:
        raise Refusal.INVALID_ORDER


def digest(text: String) raises Refusal -> PackageDigest:
    """A package digest: 64 lower-case hex digits; `invalid_order` when it is none."""
    var made = PackageDigest.new(text)
    if not made:
        raise Refusal.INVALID_ORDER
    return made.take()


def compare_versions(a: String, b: String) -> Int:
    """The order of versions the daemon compares a target with the running version by (`hostkeeper_wire.version.host_order`, the
    one the coordinator also reads to send a version below the running one as a `force_rollback` rather than an `update`): -1, 0
    or 1 for less, equal and greater."""
    return host_order(a, b)


@fieldwise_init
struct Check(Equatable, ImplicitlyCopyable, Movable):
    """One check of design section 5.1 the daemon makes of an order that names a package. Refusing a version below the running
    one is not among them: it is the rule of the verb `update` alone (`not_below_running`)."""

    var kind: Int

    comptime GRAMMAR = Check(0)
    """The service name and the version keep their grammars."""
    comptime DIGEST = Check(1)
    """The package digest is 64 lower-case hex digits."""
    comptime MANIFEST_NAME = Check(2)
    """The manifest's `name` is the order's service."""
    comptime MANIFEST_VERSION = Check(3)
    """The manifest's `version` is the order's version."""
    comptime MIN_HOSTKEEPER = Check(4)
    """The manifest's `min_hostkeeper` is not above this daemon."""
    comptime SHAPE = Check(5)
    """The package's shape and its manifest's rules, which the installer's stage judges."""
    comptime PATH_CLAIM = Check(6)
    """No path the package places is another service's (`path_conflict`): no installer places a path now, so no order is refused
    by it."""
    comptime BUSY = Check(7)
    """No unfinished order of another package of the service (`busy`)."""
    comptime HALT = Check(8)
    """No standing halt of the service (`halted`)."""

    @staticmethod
    def all() -> List[Check]:
        """Every check, in the order of the Rust `Check::ALL`."""
        var out = List[Check]()
        for kind in range(9):
            out.append(Check(kind))
        return out^

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind


@fieldwise_init
struct Checks(Equatable, ImplicitlyCopyable, Movable):
    """Which checks an order is held to: every one but those it skips (a bit mask by `Check.kind`)."""

    var _skipped: Int

    @staticmethod
    def hooked() -> Self:
        """A hooked order (`update`, `force_rollback`): every check."""
        return Checks(0)

    @staticmethod
    def for_force() -> Self:
        """A `force` (design section 5.1): every check but `busy`, since a force stops the running step of its service instead,
        and the standing halt, which its halt generation lifts."""
        return Checks((1 << Check.BUSY.kind) | (1 << Check.HALT.kind))

    def skipped(self) -> List[Check]:
        """The checks skipped, in `Check.all()` order."""
        var out = List[Check]()
        for kind in range(9):
            if (self._skipped >> kind) & 1 == 1:
                out.append(Check(kind))
        return out^

    def skips(self, check: Check) -> Bool:
        """Whether `check` is skipped."""
        return (self._skipped >> check.kind) & 1 == 1

    def __eq__(self, other: Self) -> Bool:
        return self._skipped == other._skipped

    def __ne__(self, other: Self) -> Bool:
        return self._skipped != other._skipped


def not_below_running(verb: HookedVerb, target: Version, running: Optional[Version]) raises Refusal:
    """An `update` is refused below the running version (`below_running`); a `force_rollback` and a `force` are not. A service
    that runs no version has nothing to be below."""
    if not running:
        return
    var below = compare_versions(target.as_str(), running.value().as_str()) < 0
    if verb == HookedVerb.UPDATE and below:
        raise Refusal.BELOW_RUNNING


def installed_rule(verb: HookedVerb, installed: Bool, resuming: Bool, tombstoned: Bool) raises Refusal:
    """Which hooked orders a service takes, by where it is in its life (design section 6.1): none while its uninstall is
    unfinished (`tombstoned`: `uninstalling`); `install` only when no release is installed (`already_installed`), `update` and
    `force_rollback` only when one is (`not_installed`). An order the step record holds unfinished for the same package
    (`resuming`) is resumed whatever `current` says: an install may have switched `current` before the daemon stopped."""
    var wants_installed = verb != HookedVerb.INSTALL
    if tombstoned:
        raise Refusal.UNINSTALLING
    if resuming or installed == wants_installed:
        return
    if verb == HookedVerb.INSTALL:
        raise Refusal.ALREADY_INSTALLED
    raise Refusal.NOT_INSTALLED


def force_allowed(lifecycle: Lifecycle) raises Refusal:
    """Whether a `force` may run for a service where it is in its life (design section 6.1): a force is refused, and nothing
    changes, for a service whose first install is under way (`installing`) and one whose uninstall is unfinished
    (`uninstalling`). A service with no release installed is forced as the `force` verb does it: its first switch places it."""
    if lifecycle == Lifecycle.INSTALLING:
        raise Refusal.INSTALLING
    if lifecycle == Lifecycle.REMOVING:
        raise Refusal.UNINSTALLING


def self_service(verb: HookedVerb, service: ServiceName) raises Refusal:
    """Whether `verb` may run for `service`: the service `hostkeeper` updates itself by its own path (design sections 5.1 and
    6.6), so a `force` of it is refused (`self_service`); every other verb, and every other service, passes. A `force_rollback`
    of it is that path, handed back to the version it names."""
    if verb == HookedVerb.FORCE and service.as_str() == SELF_SERVICE:
        raise Refusal.SELF_SERVICE


@fieldwise_init
struct OrderKey(Copyable, Equatable, Movable):
    """What a hooked order is, for the try rules: the verb, the package and the try."""

    var verb: HookedVerb
    var version: Version
    var digest: PackageDigest
    var order_try: UInt64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.verb == other.verb
            and self.version == other.version
            and self.digest == other.digest
            and self.order_try == other.order_try
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct TryRule(Copyable, Movable):
    """What the try rules say of an order, given the service's step record: run it, answer it from the record, or refuse it."""

    comptime RUN: Int = 0
    """Run it: a new order, or the unfinished one the record holds, which the runner resumes."""
    comptime ANSWER: Int = 1
    """A resend of an order that ended: answer with the record's verdict and run nothing (`answer`)."""
    comptime REFUSE: Int = 2
    """Refuse it (`refusal`)."""

    var kind: Int
    var answer: Optional[Finished]
    var refusal: Optional[Refusal]

    def __init__(out self, kind: Int, var answer: Optional[Finished], var refusal: Optional[Refusal]):
        self.kind = kind
        self.answer = answer^
        self.refusal = refusal^

    @staticmethod
    def run() -> Self:
        """`Run`."""
        return TryRule(TryRule.RUN, None, None)

    @staticmethod
    def answered(var finished: Finished) -> Self:
        """`Answer(finished)`."""
        return TryRule(TryRule.ANSWER, Optional[Finished](finished^), None)

    @staticmethod
    def refused(refusal: Refusal) -> Self:
        """`Refuse(refusal)`."""
        return TryRule(TryRule.REFUSE, None, Optional[Refusal](refusal))


def finished_of(rec: Record) -> Optional[Finished]:
    """How the order of `rec` ended, none while it has not."""
    if rec.state.kind == State.FINISHED:
        return Optional[Finished](Finished(rec.state.verdict.copy(), rec.state.reason.copy()))
    return None


def same_package(rec: Record, key: OrderKey) -> Bool:
    """Whether `rec` is the step record of an order for the package `key` names, of the same kind: the record of a force
    answers only a `force`, and a hooked record only a hooked order."""
    var same_kind = Bool(rec.force) == (key.verb == HookedVerb.FORCE)
    return rec.target_version == key.version.as_str() and rec.tarball_digest == key.digest.as_str() and same_kind


def try_rule(last: Optional[Record], key: OrderKey) -> TryRule:
    """The try rules of design section 8.3, in this order, for the service whose step record is `last` (none when it has none):

    1. the same try and the same package as the record: a resend, answered from the record when the order ended, and resumed
       when it did not;
    2. a `Halt` verdict holds every other order, of any version, until `clear_halt`;
    3. the same try with another version or digest: `try_conflict`;
    4. a lower try: `stale_try`;
    5. a higher try is a new order once the last has ended, and `busy` while an unfinished order of another package is in the
       record (a post-success watcher is not in the way: the runner stops it for a new order). An unfinished order of the same
       package is resumed.

    A record written without a try (before the daemon kept one) counts as try 0."""
    return try_rule_with(last, key, Checks.hooked())


def try_rule_with(last: Optional[Record], key: OrderKey, checks: Checks) -> TryRule:
    """`try_rule` for an order held to `checks`. A `force` (`Checks.for_force`) skips rule 2, and rule 5 for an unfinished
    hooked update, which it stops instead; an unfinished force of another package is `busy` for it all the same."""
    if not last:
        return TryRule.run()
    ref rec = last.value()
    var finished = finished_of(rec)
    var halted = rec.state.kind == State.FINISHED and rec.state.verdict.kind == VerdictKind.HALT
    var same = same_package(rec, key)
    var held = rec.order_try.or_else(0)
    var same_try = key.order_try == held
    if same_try and same:
        if finished:
            return TryRule.answered(finished.take())
        return TryRule.run()
    if halted and not checks.skips(Check.HALT):
        return TryRule.refused(Refusal.HALTED)
    if same_try:
        return TryRule.refused(Refusal.TRY_CONFLICT)
    if key.order_try < held:
        return TryRule.refused(Refusal.STALE_TRY)
    var in_the_way = not finished and not rec.progress.watching and not same
    var stopped_instead = checks.skips(Check.BUSY) and not rec.force
    if in_the_way and not stopped_instead:
        return TryRule.refused(Refusal.BUSY)
    return TryRule.run()
