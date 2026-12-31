# =============================================================================
# hook_host.mojo -- what the steps of the hook share: the host they run on, the fetch they hand work to, and how a step
# ends other than in success. The port of `Host`, `Failure` and (with hook_prepare.mojo) `FetchJob` of
# crates/hostkeeper-pxe/src/hook.rs and hook/prepare.rs, in a module of their own because Mojo has no cyclic imports: the
# steps and `hook.mojo` both stand on it.
# =============================================================================
#
# `Host` holds what the steps take from their host: the user the settings file, the daemon config, `gh` and the trusted
# root must belong to (root), the service manager (`Systemctl`, hook_systemctl.mojo) and the download of the boot sets
# (`BootFetch`). Both ports are type parameters, where the Rust holds `&dyn` references.
#
# `Failure` is how a step ended other than in success: the exit status, the report for the updater and the text for the
# operator. A step raises it.
#
# Deviations from the Rust: the fetch port's error is `FetchRefused`, a struct that holds the text the Rust `String` is.
# =============================================================================

from hostkeeper_hook import Class, Outcome, StepReport

from hostkeeper_pxe.fetch import Request
from hostkeeper_pxe.seal import Seal
from hostkeeper_steps._sys import IoError

from hostkeeper_pxe.hook_systemctl import Systemctl


struct FetchRefused(Copyable, Equatable, Movable, Writable):
    """Why a fetch of boot sets was refused: the text of the fetch's refusal."""

    var text: String

    def __init__(out self, text: String):
        self.text = text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


struct FetchJob(Copyable, Movable):
    """Everything a fetch is made from, once the settings are checked."""

    var request: Request
    """The request of `fetch`."""
    var roots: List[List[UInt8]]
    """The DER roots the HTTPS client trusts."""
    var gh: String
    """The `gh` that checks the attestations."""
    var trusted_root: String
    """The trusted root `gh` checks against."""

    def __init__(out self, var request: Request, var roots: List[List[UInt8]], gh: String, trusted_root: String):
        self.request = request^
        self.roots = roots^
        self.gh = gh.copy()
        self.trusted_root = trusted_root.copy()


trait BootFetch(Copyable, Deinitable, Movable):
    """The download of the boot sets of a release: what `prepare` hands the checked settings to."""

    def fetch(self, job: FetchJob, owner: UInt32) raises FetchRefused -> Seal:
        """Fetches and seals what `job` asks for; `owner` must own `gh` and the trusted root. Raises the fetch's refusal."""
        ...


struct Host[S: Systemctl, F: BootFetch](Movable):
    """What the steps take from their host."""

    var owner: UInt32
    """The user the settings file, the daemon config, `gh` and the trusted root must belong to."""
    var systemctl: Self.S
    """The service manager."""
    var fetch: Self.F
    """The download of the boot sets."""

    def __init__(out self, owner: UInt32, var systemctl: Self.S, var fetch: Self.F):
        self.owner = owner
        self.systemctl = systemctl^
        self.fetch = fetch^


struct Failure(Copyable, Movable, Writable):
    """How a step ended other than in success: the exit status, the report and the text for the operator. It writes the
    text."""

    var outcome: Outcome
    var report: StepReport
    var text: String

    def __init__(out self, outcome: Outcome, class_: Class, reason: String, text: String):
        self.outcome = outcome
        self.report = StepReport()
        self.report.class_ = class_
        self.report.reason = Optional[String](reason.copy())
        self.report.detail = Optional[String](text.copy())
        self.text = text.copy()

    @staticmethod
    def environment(reason: String, text: String) -> Self:
        """A failure of the host or its settings, not of the release."""
        return Self(Outcome.FAILURE, Class.ENVIRONMENT, reason, text)

    @staticmethod
    def io(path: String, error: IoError) -> Self:
        """A filesystem error at `path`: the reason `io_failed`, of class `environment`."""
        return Self.environment("io_failed", path + ": " + String(error))

    @staticmethod
    def release(reason: String, text: String) -> Self:
        """A failure of the release."""
        return Self(Outcome.FAILURE, Class.RELEASE, reason, text)

    @staticmethod
    def deferred(reason: String, retry_after_secs: UInt64, text: String) -> Self:
        """A step to run again later."""
        var failure = Self(Outcome.DEFERRED, Class.ENVIRONMENT, reason, text)
        failure.report.retry_after_secs = Optional[UInt64](retry_after_secs)
        return failure^

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)
