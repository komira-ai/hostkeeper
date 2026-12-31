# =============================================================================
# verbs_force_target.mojo -- the package a force switches to, and the answers of a force that failed before it changed anything.
# =============================================================================
#
# The port of the `Target` struct and the helpers `force_reply`, `failed_before` and `package_class` of
# crates/hostkeeper-daemon/src/verbs/force/mod.rs (lines 89-96, 362-394). A leaf of the force modules: `verbs_force_switch`,
# `verbs_force_begin` and `verbs_force` all import it, so none of them needs another for these names (Rust has them in the one
# `mod.rs`).
#
# Deviations from the Rust:
#   * The Rust `Target` is `ForceTarget`, so that it never clashes with `hostkeeper_proto`'s `Target` (the entry) in the modules
#     that use both.
#   * `ManifestClass` (the Rust `manifest::Class`) is a struct with a `kind` (`RELEASE` or `ENVIRONMENT`, Int constants, as the
#     other force modules build it: `ManifestClass(ManifestClass.ENVIRONMENT)`); `ManifestClass.of(class_)` is the one of a
#     `hostkeeper_config.manifest.Class`, which a `ManifestRefusal.class_()` gives.
# =============================================================================

from hostkeeper_config.manifest import Class, Manifest
from hostkeeper_hook import Class as HookClass, Phase, Verdict
from hostkeeper_proto.release import Target

from hostkeeper_daemon.packages import PackageError
from hostkeeper_daemon.reply import Reply

struct ManifestClass(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """Whom a failure is blamed on: the release (`RELEASE`) or the host (`ENVIRONMENT`)."""

    comptime RELEASE: Int = 0
    """The package is bad."""
    comptime ENVIRONMENT: Int = 1
    """The host cannot take the package yet."""

    var kind: Int
    """Which: `RELEASE` or `ENVIRONMENT`."""

    def __init__(out self, kind: Int):
        self.kind = kind

    @staticmethod
    def of(class_: Class) -> Self:
        """The class of a manifest's refusal."""
        if class_ == Class.RELEASE:
            return Self(Self.RELEASE)
        return Self(Self.ENVIRONMENT)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind


struct ForceTarget(Copyable, Movable):
    """The package a force switches to, read and checked."""

    var manifest: Manifest
    """Its manifest."""
    var entry: Target
    """The entry its version directory was staged for, as its `target.json` holds it."""
    var tree_digest: String
    """The digest of its version directory, as its seal holds it."""

    def __init__(out self, var manifest: Manifest, var entry: Target, var tree_digest: String):
        self.manifest = manifest^
        self.entry = entry^
        self.tree_digest = tree_digest^


def failed_before(class_: ManifestClass, reason: String) -> Reply:
    """The verdict of a force that failed before anything on the host changed: `Failed` before the commit, of `class_`, with
    `reason`."""
    var blamed = HookClass.ENVIRONMENT
    if class_.kind == ManifestClass.RELEASE:
        blamed = HookClass.RELEASE
    return Reply.finished(Verdict.failed(Phase.BEFORE_COMMIT, blamed), Optional[String](reason.copy()), False)


def package_class(error: PackageError) -> ManifestClass:
    """Whom a package error is blamed on: the class it carries (`PackageError.class_`)."""
    if error.class_() == HookClass.RELEASE:
        return ManifestClass(ManifestClass.RELEASE)
    return ManifestClass(ManifestClass.ENVIRONMENT)


def force_reply(reply: Reply) -> Reply:
    """A force's answer for a repository stage that ended before anything on the host changed: its verdict as it is, a refusal
    (or an interruption) as `Failed` before the commit with the refusal's token."""
    if reply.kind == Reply.REFUSED or reply.kind == Reply.INTERRUPTED:
        return failed_before(ManifestClass(ManifestClass.ENVIRONMENT), reply.cause.token())
    return reply.copy()
