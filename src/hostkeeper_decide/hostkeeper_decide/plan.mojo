# =============================================================================
# plan.mojo -- the update plan of a service as the rollout file says it, and the stages it makes over
# the eligible hosts there are.
# =============================================================================
#
# The port of the plain data of crates/hostkeeper-coordinator/src/stages.rs: `Advance`, `Share`,
# `StageDef`, `Plan` (with `read`, `defs` and `stages`), `PlanStage`, `RawStage` (what `Plan::read`
# takes of a `stages` key), `first_entered`, `MAX_STAGES` and `DEFAULT_STAGES`. A plan is a list of
# stages, each the cumulative percent of the service's eligible hosts that run the desired version
# once the stage is done, with `canary = { count = n }` as a first stage of `n` hosts. A stage of
# percent `p` over `n` eligible hosts holds `max(1, ceil(p * n / 100))` hosts, never fewer than the
# stage before and never more than `n`; stages of the same size collapse into one, and when the
# folded stage is manual the next stage that adds hosts waits for an operator instead.
# =============================================================================

from hostkeeper_decide.consts import DEFAULT_STAGES, MAX_STAGES
from hostkeeper_decide.settings import Canary


@fieldwise_init
struct Advance(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """How the plan enters a stage: `AUTO` by itself once the stage before is done (the default), or `MANUAL` by an
    operator's Advance."""

    var _index: Int

    comptime AUTO = Advance(0)
    """By itself."""
    comptime MANUAL = Advance(1)
    """By an operator."""

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def as_str(self) -> StaticString:
        """The word of the rollout file and of the status."""
        if self._index == 0:
            return "auto"
        return "manual"


@fieldwise_init
struct Share(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """How many hosts a stage of the rollout file holds: `Share.percent(p)` is this percent of the eligible hosts,
    rounded up; `Share.hosts(n)` is this many hosts, the canary."""

    var is_percent: Bool
    """True for a percent, false for a count of hosts."""
    var value: Int
    """The percent, or the count."""

    @staticmethod
    def percent(value: Int) -> Self:
        """This percent of the eligible hosts."""
        return Self(True, value)

    @staticmethod
    def hosts(value: Int) -> Self:
        """This many hosts."""
        return Self(False, value)

    def __eq__(self, other: Self) -> Bool:
        return self.is_percent == other.is_percent and self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct StageDef(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """A stage as the rollout file says it."""

    var share: Share
    """How many hosts it holds."""
    var advance: Advance
    """How the plan enters it."""

    def __eq__(self, other: Self) -> Bool:
        return self.share == other.share and self.advance == other.advance

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct PlanStage(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """A stage of the plan over the eligible hosts there are now, after collapsing."""

    var percent: Optional[Int]
    """The percent of the last stage of the rollout file folded into it; none for the canary and a stage folded into
    it."""
    var hosts: Int
    """How many hosts run the desired version once it is done, the stages before included."""
    var advance: Advance
    """How the plan enters it."""
    var first: Int
    """The first stage of the rollout file folded into it, from 0."""
    var through: Int
    """One past the last."""

    def __eq__(self, other: Self) -> Bool:
        var same_percent = Bool(self.percent) == Bool(other.percent)
        if same_percent and Bool(self.percent):
            same_percent = self.percent.value() == other.percent.value()
        return (
            same_percent
            and self.hosts == other.hosts
            and self.advance == other.advance
            and self.first == other.first
            and self.through == other.through
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct RawStage(Copyable, Movable):
    """An element of the `stages` key as the rollout file spells it: a percent, a table with its percent and how the
    plan enters it, or anything else, kept to be refused with a text that says what to write."""

    var kind: Int
    """`PERCENT`, `TABLE` or `OTHER`."""
    var percent: Int
    """The percent of a `PERCENT` or a `TABLE`."""
    var advance: Advance
    """How a `TABLE` says the plan enters it; `AUTO` for a `PERCENT`."""

    comptime PERCENT: Int = 0
    """A bare percent: `10`."""
    comptime TABLE: Int = 1
    """A table: `{ percent = 10, advance = "manual" }`."""
    comptime OTHER: Int = 2
    """Anything else."""

    def __init__(out self, kind: Int, percent: Int, advance: Advance):
        self.kind = kind
        self.percent = percent
        self.advance = advance

    @staticmethod
    def of_percent(percent: Int) -> Self:
        """The bare percent `percent`."""
        return Self(Self.PERCENT, percent, Advance.AUTO)

    @staticmethod
    def table(percent: Int, advance: Advance) -> Self:
        """The table form of a stage: `percent`, entered by `advance`."""
        return Self(Self.TABLE, percent, advance)

    @staticmethod
    def other() -> Self:
        """An element that is neither."""
        return Self(Self.OTHER, 0, Advance.AUTO)


struct PlanError(Copyable, Equatable, Movable, Writable):
    """Why a `stages` key is refused: the text `Plan::read` gives."""

    var text: String
    """The refusal."""

    def __init__(out self, text: String):
        self.text = text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return self.text != other.text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def _ceil_div(a: Int, b: Int) -> Int:
    return (a + b - 1) // b


struct Plan(Copyable, Equatable, Movable):
    """The stages of a service's plan, as the rollout file says them: the canary's first, if it has one."""

    var _defs: List[StageDef]

    def __init__(out self):
        """The plan of a service that names none: 1, 10, 50 and 100 percent, each entered by itself."""
        self._defs = List[StageDef]()
        var percents = DEFAULT_STAGES()
        for i in range(len(percents)):
            self._defs.append(StageDef(Share.percent(percents[i]), Advance.AUTO))

    @staticmethod
    def of_defs(var defs: List[StageDef]) -> Self:
        """The plan of exactly the stages `defs`, unchecked: for a test that needs one `read` refuses."""
        var plan = Self()
        plan._defs = defs^
        return plan^

    @staticmethod
    def read(raw: Optional[List[RawStage]], canary: Optional[Canary]) raises PlanError -> Self:
        """The plan of a service from its `stages` key (the default plan when it has none) and its canary, which goes
        first. Raises why the list is refused: empty, more than `MAX_STAGES`, a stage that is not a percent from 1 to
        100 or a table of one with `advance`, percents that do not rise, or a last that is not 100."""
        var stages = List[StageDef]()
        if canary:
            stages.append(StageDef(Share.hosts(canary.value().count), Advance.AUTO))
        if not raw:
            var base = Self()
            for i in range(len(base._defs)):
                stages.append(base._defs[i])
            return Self.of_defs(stages^)
        var list = raw.value().copy()
        if len(list) == 0 or len(list) > MAX_STAGES:
            raise PlanError(String("stages lists 1 to ", MAX_STAGES, " stages"))
        var last = 0
        for i in range(len(list)):
            if list[i].kind == RawStage.OTHER:
                raise PlanError(
                    String('a stage is a percent, 10, or a table, { percent = 10, advance = "auto" } or "manual"')
                )
            var percent = list[i].percent
            if percent < 1 or percent > 100 or percent <= last:
                raise PlanError(String("stages are percents from 1 to 100 that rise"))
            last = percent
            stages.append(StageDef(Share.percent(percent), list[i].advance))
        if last != 100:
            raise PlanError(String("the last stage is 100"))
        return Self.of_defs(stages^)

    def defs(self) -> List[StageDef]:
        """The stages as the rollout file says them."""
        return self._defs.copy()

    def stages(self, n: Int) -> List[PlanStage]:
        """The stages over `n` eligible hosts, collapsed: none when there is no eligible host. A stage that comes out
        the size of the one before adds no host and is folded into it; when it is manual, the next stage that adds
        hosts waits for an operator instead."""
        var out = List[PlanStage]()
        var manual = False
        if n == 0:
            return out^
        for i in range(len(self._defs)):
            var def_ = self._defs[i]
            var want = def_.share.value
            if def_.share.is_percent:
                want = _ceil_div(def_.share.value * n, 100)
                if want < 1:
                    want = 1
            var prev = 0
            if len(out) > 0:
                prev = out[len(out) - 1].hosts
            var hosts = want
            if prev > hosts:
                hosts = prev
            if n < hosts:
                hosts = n
            var percent = Optional[Int]()
            if def_.share.is_percent:
                percent = Optional[Int](def_.share.value)
            if len(out) > 0 and out[len(out) - 1].hosts == hosts:
                var last = out[len(out) - 1]
                last.through = i + 1
                # A canary keeps its count: a percent folded into it is no percent of it.
                if self._defs[last.first].share.is_percent:
                    if percent:
                        last.percent = percent
                out[len(out) - 1] = last
                if def_.advance == Advance.MANUAL:
                    manual = True
            else:
                var advance = Advance.AUTO
                if manual or def_.advance == Advance.MANUAL:
                    advance = Advance.MANUAL
                manual = False
                out.append(PlanStage(percent, hosts, advance, i, i + 1))
        return out^

    def __eq__(self, other: Self) -> Bool:
        if len(self._defs) != len(other._defs):
            return False
        for i in range(len(self._defs)):
            if self._defs[i] != other._defs[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def first_entered(plan: Plan) -> Int:
    """How many stages of the rollout file a plan with no position kept has entered: the first, when it advances by
    itself."""
    var defs = plan.defs()
    if len(defs) > 0 and defs[0].advance == Advance.AUTO:
        return 1
    return 0
