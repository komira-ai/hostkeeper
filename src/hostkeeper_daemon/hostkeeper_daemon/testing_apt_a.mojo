# =============================================================================
# testing_apt_a.mojo -- what the two apt tests of the lifecycle and of the adoption of a package installed by hand share.
# =============================================================================
#
# The port of the parts of crates/hostkeeper-daemon/tests/support_apt/mod.rs (its `seen`: `failed`, `deferred`, `install_of`,
# `update_of`) and of the `purges` function of apt_adopt.rs that testing_apt does not give.
#
# Deviations from the Rust:
#   * `install_of` and `update_of` take no rig (as the Rust functions of `seen` do not); they are the ones of the service `web`.
#   * `failed` is `failed_before` (a `Failed` before the commit point, as `seen::failed` is).
#   * `same_inst` compares two optional packages of the fake host, as `assert_eq!` does for `Option<Inst>`; `same_target` compares
#     two entries by their JSON, as the Rust `Target` is `PartialEq`.
#   * `is_file`, `is_dir` and `is_link` look at the path without following a link (`Path::is_symlink`); the Rust `is_file` and
#     `is_dir` follow a link, and every path the tests look at with them is no link.
# =============================================================================

from libc.path_calls import FileKind
from proto_codec import encode_json

from hostkeeper_install.fakes_apt import Inst
from hostkeeper_proto.agent import Order
from hostkeeper_proto.release import Target
from hostkeeper_steps._sys import lstat

from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_apt import APT_SERVICE, StdApt, TestDaemon, apt_entry
from hostkeeper_daemon.testing_orders import install_order, update_order, with_entry
from hostkeeper_hook import Class, Phase, Verdict


def failed_before(class_: Class, reason: String) -> Reply:
    """The reply of an order that ran to `Failed` before the commit point, blamed on `class_`, with `reason`, now."""
    return Reply.finished(Verdict.failed(Phase.BEFORE_COMMIT, class_), Optional[String](reason.copy()), False)


def deferred(reason: String) -> Reply:
    """The reply of an order that ran to `Deferred` for the stage's 60 seconds, with `reason`, now."""
    return Reply.finished(Verdict.deferred(Optional[UInt64](UInt64(60))), Optional[String](reason.copy()), False)


def install_of(version: String, package_version: String, pin: String, order_try: UInt64) -> Order:
    """The order to install `version` of `web` from `package_version`, pinned to `pin`."""
    return with_entry(install_order(String(APT_SERVICE), version, pin, order_try), apt_entry(package_version, pin))


def update_of(version: String, package_version: String, pin: String, order_try: UInt64) -> Order:
    """The order to update `web` to `version` from `package_version`, pinned to `pin`."""
    return with_entry(update_order(String(APT_SERVICE), version, pin, order_try), apt_entry(package_version, pin))


def same_inst(got: Optional[Inst], want: Optional[Inst]) -> Bool:
    """Whether `got` and `want` are both none or the same package state."""
    if not got or not want:
        return not got and not want
    return got.value() == want.value()


def same_target(got: Target, want: Target) raises -> Bool:
    """Whether the two entries are the same, by their JSON."""
    return encode_json(got) == encode_json(want)


def recorded_version(daemon: TestDaemon) raises -> Optional[String]:
    """The version of the service in the `installed` entry of `placed.json`; none when there is no entry or it names none."""
    var record = daemon.ctx.placer().store().load()
    var entry = record.installed_entry(String(APT_SERVICE))
    if not entry:
        return Optional[String]()
    return entry.value().version.copy()


def purges(apt: StdApt) -> Int:
    """How many times the package manager purged a package."""
    return len(apt.host.calls_of("dpkg --purge"))


def _kind_is(path: String, kind: FileKind) -> Bool:
    try:
        var found = lstat(path)
        return Bool(found) and found.value().kind == kind
    except:
        return False


def is_file(path: String) -> Bool:
    """Whether a regular file is at `path`."""
    return _kind_is(path, FileKind.REGULAR)


def is_dir(path: String) -> Bool:
    """Whether a directory is at `path`."""
    return _kind_is(path, FileKind.DIRECTORY)


def is_link(path: String) -> Bool:
    """Whether a link is at `path`."""
    return _kind_is(path, FileKind.SYMLINK)
