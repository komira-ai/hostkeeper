# =============================================================================
# hello/failure.mojo -- the reasons of hello's hook, and a step that failed.
# =============================================================================
#
# The last line is `hostkeeper_hook`'s `Report`: one JSON object, its keys in
# byte order, `class`, `promotion_pending` and `reversible` always stated. The
# Rust hello (examples/hello/src/report.rs) writes its own line and leaves
# `reversible` out unless a step states it; the contract reads a line without
# `reversible` as `reversible: true` everywhere but in a failed `cleanup`, where
# a line that leaves it out is retried and one that states `true` is rolled
# back. So a `cleanup` that fails without stating it (any failure but "verify
# has not succeeded") says `reversible: false`, which the updater reads the
# same way: `cleanup` again, then `Failed` after the commit
# (`hostkeeper_hook.next`).
# =============================================================================

from hostkeeper_hook import Class, ReasonToken, Report

comptime EXIT_FAILURE = 1
"""A step that failed."""
comptime EXIT_USAGE = 2
"""A command line the hook cannot read."""
comptime EXIT_DEFERRED = 75
"""A step that asks to be run again later."""


@fieldwise_init
struct Why(Equatable, ReasonToken):
    """The `reason` tokens of hello's hook."""

    var _value: Int

    comptime BAD_ARTIFACT = Why(0)
    """The staged release has no program."""
    comptime NOT_READY = Why(1)
    """`GET /readyz` answered 503."""
    comptime BAD_STATUS = Why(2)
    """The server answered a status it never answers."""
    comptime WRONG_VERSION = Why(3)
    """The server runs another version than the update's."""
    comptime NOT_LISTENING = Why(4)
    """Nothing answered on the port."""

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def as_str(self) -> StaticString:
        if self._value == 0:
            return "bad_artifact"
        if self._value == 1:
            return "not_ready"
        if self._value == 2:
            return "bad_status"
        if self._value == 3:
            return "wrong_version"
        return "not_listening"


def release_report() -> Report[Why]:
    """A report of class `release` with nothing else stated."""
    return Report[Why]()


def detailed(var detail: String) -> Report[Why]:
    """A report of class `release` with `detail`."""
    var report = Report[Why]()
    report.detail = Optional[String](detail^)
    return report^


struct Failure(Copyable, Movable, Writable):
    """A step that ended without success: the exit status and what it
    reports. `stated` is whether the step stated `reversible` itself."""

    var code: Int
    var said: Report[Why]
    """What the step reports."""
    var stated: Bool

    def __init__(out self, code: Int, var report: Report[Why]):
        self.code = code
        self.said = report^
        self.stated = False

    @staticmethod
    def release(var detail: String) -> Failure:
        """Exit 1, class `release`, with `detail`."""
        return Failure(EXIT_FAILURE, detailed(detail^))

    @staticmethod
    def environment(var detail: String) -> Failure:
        """Exit 1, class `environment`, with `detail`."""
        var report = detailed(detail^)
        report.class_ = Class.ENVIRONMENT
        return Failure(EXIT_FAILURE, report^)

    @staticmethod
    def usage(var detail: String) -> Failure:
        """Exit 2, class `environment`, with `detail`: a command line the hook
        cannot read."""
        var failure = Failure.environment(detail^)
        failure.code = EXIT_USAGE
        return failure^

    def with_reason(var self, reason: Why) -> Failure:
        """The same failure with a `reason` token."""
        self.said.reason = Optional[Why](reason)
        return self^

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.said.to_line())
