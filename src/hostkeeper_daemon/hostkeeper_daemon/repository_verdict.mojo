# =============================================================================
# repository_verdict.mojo -- what the daemon says of a repository entry: its native installer, why a version could not be
# staged, and how a step's failure becomes the order's verdict, the switch's error or the step's exit.
# =============================================================================
#
# The port of the free items of crates/hostkeeper-daemon/src/repository.rs: `backend_of_entry`, `Native`,
# `native_of_entry`, `no_backend`, `StageFailure`, `finished`, `exit_of`, `unpack_refusal` and `switch_error`. The methods of
# `Repository` are the free functions of `repository_stage`, `repository_switch` and `repository_adopt` over
# `RepositoryParts`, and `repository` forwards to them.
#
# Deviations from the Rust:
#   * `Native` is a struct with a `kind` (`REPOSITORY`, `MACOS_PKG`) and the backend of the first (`Backend(Backend.APT)` is
#     the filler of `MACOS_PKG`); `&'static dyn Backend` is `hostkeeper_install.repository_backend.Backend`.
#   * `StageFailure` is one struct with a `kind` and the field of each kind, a constructor per Rust variant and the Rust
#     `Display` text (`{0}` of the cause).
#   * `Repository::stage_with`'s `fetch_failed: &dyn Fn(PackageError) -> Reply` is the trait `FetchFailed`; `stage` passes
#     `StageFetchFailed`, the force passes its own (`verbs_force.ForceFetchFailed`).
#   * `Accept` (the Rust `adopt`'s `&dyn Fn(&str) -> bool`) belongs to `own_package_rules`; this module does not use it.
#   * The report's last line (`exit_of`) is written by hand: the text of `serde_json::json!({...}).to_string()` (compact, the
#     keys in byte order as a `BTreeMap` has them, every string by `write_json_string`).
#   * `Reply.refused` takes the detail as text, so `impl ToString` is a `String(...)` at each call.
# =============================================================================

from json import write_json_string

from hostkeeper_config.debug_text import debug_str
from hostkeeper_hook import Class as HookClass, Phase, Verdict
from hostkeeper_install.installer import backend_of
from hostkeeper_install.repository_backend import Backend
from hostkeeper_install.repository_outcome import Class as InstallClass, Failure, Outcome, Reason
from hostkeeper_install.version_error import (
    REASON_ARTIFACT_CHANGED,
    REASON_DAEMON_TOO_OLD,
    REASON_IO_ERROR,
    REASON_NO_SPACE,
    REASON_RESERVED_VERSION,
    REASON_VERSION_TOO_LONG,
    UnpackError,
)
from hostkeeper_proto.release import Target
from hostkeeper_release.installer import Installer
from hostkeeper_steps.launcher import StepExit
from hostkeeper_steps.switch import SwitchError

from hostkeeper_daemon.own_package_rules import DEFER_SECS
from hostkeeper_daemon.packages import PackageError
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.target import TargetError

comptime EXIT_FAILED: Int = 1
"""The code of a step that failed (`Outcome.Failed`)."""
comptime EXIT_DEFERRED: Int = 75
"""The code of a step that deferred (`Outcome.Deferred`)."""


struct StageFailure(Copyable, Movable, Writable):
    """Why a version could not be staged."""

    comptime INSTALLER: Int = 0
    """The installer's step failed (`failure`)."""
    comptime TARGET: Int = 1
    """The entry could not be written or read as `target.json` (`target`)."""
    comptime CHANGED: Int = 2
    """The version is on the host for another entry than the order's (`text`)."""
    comptime FETCH: Int = 3
    """The package store could not give the `.pkg` of a `macos-pkg` entry (`fetch`)."""
    var kind: Int
    """Which failure this is."""
    var failure: Optional[Failure]
    """`INSTALLER`: the failure."""
    var target: Optional[TargetError]
    """`TARGET`: the error."""
    var text: String
    """`CHANGED`: what changed."""
    var fetch: Optional[PackageError]
    """`FETCH`: the store's refusal."""

    def __init__(
        out self,
        kind: Int,
        var failure: Optional[Failure],
        var target: Optional[TargetError],
        text: String,
        var fetch: Optional[PackageError],
    ):
        self.kind = kind
        self.failure = failure^
        self.target = target^
        self.text = text.copy()
        self.fetch = fetch^

    @staticmethod
    def installer(var failure: Failure) -> Self:
        """The installer's `failure`."""
        return Self(Self.INSTALLER, Optional[Failure](failure^), Optional[TargetError](), String(), Optional[PackageError]())

    @staticmethod
    def target_error(var error: TargetError) -> Self:
        """The `target.json` of the entry could not be written or read."""
        return Self(Self.TARGET, Optional[Failure](), Optional[TargetError](error^), String(), Optional[PackageError]())

    @staticmethod
    def changed(text: String) -> Self:
        """The version is on the host for another entry than the order's."""
        return Self(Self.CHANGED, Optional[Failure](), Optional[TargetError](), text, Optional[PackageError]())

    @staticmethod
    def of_fetch(var error: PackageError) -> Self:
        """The package store's refusal."""
        return Self(Self.FETCH, Optional[Failure](), Optional[TargetError](), String(), Optional[PackageError](error^))

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.INSTALLER:
            writer.write(self.failure.value())
        elif self.kind == Self.TARGET:
            writer.write(self.target.value())
        elif self.kind == Self.CHANGED:
            writer.write(self.text)
        else:
            writer.write(self.fetch.value())


def backend_of_entry(entry: Target) -> Optional[Backend]:
    """The repository installer's backend of `entry`, `None` for an artifact entry (or an installer this build has no backend
    of)."""
    try:
        return backend_of(Installer.parse(entry.installer))
    except:
        return Optional[Backend]()


struct Native(Copyable, Equatable, Movable):
    """A native installer whose steps the daemon runs itself, with its own ports: the repository installer over a backend
    (`apt`), or `macos-pkg`."""

    comptime REPOSITORY: Int = 0
    """A repository installer's backend."""
    comptime MACOS_PKG: Int = 1
    """The `macos-pkg` installer."""
    var kind: Int
    """Which native installer."""
    var backend: Backend
    """`REPOSITORY`: the backend (`Backend.APT` for `MACOS_PKG`, which has none)."""

    def __init__(out self, kind: Int, backend: Backend):
        self.kind = kind
        self.backend = backend.copy()

    @staticmethod
    def repository(backend: Backend) -> Self:
        """The repository installer over `backend`."""
        return Self(Self.REPOSITORY, backend)

    @staticmethod
    def macos_pkg() -> Self:
        """The `macos-pkg` installer."""
        return Self(Self.MACOS_PKG, Backend(Backend.APT))

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.backend == other.backend

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def native_of_entry(entry: Target) -> Optional[Native]:
    """The native installer of `entry`; `None` for an entry of an artifact installer the package store stages
    (`hostkeeper-archive`)."""
    try:
        if Installer.parse(entry.installer) == Installer.MACOS_PKG:
            return Optional[Native](Native.macos_pkg())
    except:
        pass
    var backend = backend_of_entry(entry)
    if backend:
        return Optional[Native](Native.repository(backend.value()))
    return Optional[Native]()


def no_backend(installer: String) -> String:
    """The answer a step gives for an entry of `installer`."""
    return "the installer " + debug_str(installer) + " has no backend here"


trait FetchFailed(Copyable, Movable, Deinitable):
    """The reply to a refusal of the package store (the fetch of a `.pkg`): the one method of `stage_with`'s
    `fetch_failed`."""

    def reply(self, error: PackageError) -> Reply:
        """The order's reply to `error`."""
        ...


struct StageFetchFailed(FetchFailed, Copyable, Movable):
    """The normal mapping (`Repository.stage`): the refusal of the store, with its token."""

    def __init__(out self):
        pass

    def reply(self, error: PackageError) -> Reply:
        return Reply.refused(error.refusal(), String(error))


def _hook_class(class_: InstallClass) -> HookClass:
    """The hook's class of the installer's."""
    if class_ == InstallClass.RELEASE:
        return HookClass.RELEASE
    return HookClass.ENVIRONMENT


def finished(failure: Failure) -> Reply:
    """The order's verdict for a step that failed before the runner: `Failed` before the commit point with the failure's
    class, or `Deferred` for `DEFER_SECS`, with its reason."""
    var reason = failure.reason()
    var verdict: Verdict
    if reason.outcome() == Outcome.FAILED:
        verdict = Verdict.failed(Phase.BEFORE_COMMIT, _hook_class(reason.class_of()))
    else:
        verdict = Verdict.deferred(Optional[UInt64](DEFER_SECS))
    return Reply.finished(verdict^, Optional[String](reason.token()), False)


def _quoted(text: String) -> String:
    """`text` as a JSON string, quotes included."""
    var out = List[UInt8]()
    write_json_string(out, text)
    return String(unsafe_from_utf8=Span(out))


def exit_of(failure: Failure) -> StepExit:
    """The exit a step ends with when its installer half failed in the switch: 1 for `Failed`, 75 for `Deferred`, and the
    report's line with the failure's class, reason and detail (and `retry_after_secs` for a deferral)."""
    var reason = failure.reason()
    var code = EXIT_FAILED
    var retry = Optional[UInt64]()
    if reason.outcome() == Outcome.DEFERRED:
        code = EXIT_DEFERRED
        retry = Optional[UInt64](DEFER_SECS)
    var line = String("{\"class\":") + _quoted(reason.class_of().token())
    line += ",\"detail\":" + _quoted(failure.detail())
    line += ",\"reason\":" + _quoted(reason.token())
    if retry:
        line += ",\"retry_after_secs\":" + String(retry.value())
    line += "}"
    return StepExit(Optional[Int](code), Optional[String](line^), List[String]())


def unpack_refusal(error: UnpackError) -> Refusal:
    """The refusal of a failure of the staging directory's own steps (the version's name, the seal of one already on the host,
    the disk): the unpack's reason token as the closed set spells it, `package_failed` for a token this table does not know."""
    var token = error.reason()
    if token == REASON_DAEMON_TOO_OLD:
        return Refusal.DAEMON_TOO_OLD
    if token == REASON_NO_SPACE:
        return Refusal.NO_SPACE
    if token == REASON_ARTIFACT_CHANGED:
        return Refusal.ARTIFACT_CHANGED
    if token == REASON_RESERVED_VERSION:
        return Refusal.RESERVED_VERSION
    if token == REASON_VERSION_TOO_LONG:
        return Refusal.VERSION_TOO_LONG
    if token == REASON_IO_ERROR:
        return Refusal.PACKAGE_IO_ERROR
    return Refusal.PACKAGE_FAILED


def switch_error(failure: Failure) -> SwitchError:
    """The switch's error for a step's failure: a failure of the host's files is tried again; any other ends the step with its
    exit (`exit_of`)."""
    if failure.reason() == Reason.IO_ERROR:
        return SwitchError.failed(String(failure))
    return SwitchError.ended(exit_of(failure))
