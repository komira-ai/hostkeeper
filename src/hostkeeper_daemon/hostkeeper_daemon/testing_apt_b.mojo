# =============================================================================
# testing_apt_b.mojo -- what the three apt tests of damaged versions, forces and early or repeated orders share.
# =============================================================================
#
# The port of the parts of crates/hostkeeper-daemon/tests/support_apt/mod.rs (its `seen`: `install_of`, `update_of`, `failed`,
# `deferred`) and tests/support/force.rs (`calls`) that testing_apt and testing_force do not give for an apt rig, and of the
# `damage` function of apt_damaged.rs.
#
# Deviations from the Rust:
#   * `install_of` and `update_of` take the rig first (the Rust functions of `seen` are free of it), and are named as they are
#     there, though testing_apt_services has two of another signature (a service name and a version, its own package).
#   * `failed_before` is the Rust `seen::failed` (`Failed` before the commit); `testing_force.failed` takes the phase.
#   * `rig_calls` is `testing_force.calls` over an apt rig (that one takes a `NativeHost`).
#   * `same_inst` compares two optional packages of the fake host, as `assert_eq!` does for `Option<Inst>`.
# =============================================================================

from libc.path_calls import FileKind

from hostkeeper_install.fakes_apt import Inst
from hostkeeper_placed.fakes import Event, FsWrite, UnitCall
from hostkeeper_placed.placer import is_temporary
from hostkeeper_proto.agent import Order
from hostkeeper_steps._sys import chmod, join, lstat, write_private

from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_apt import APT_SERVICE, StdApt, apt_entry, open_up
from hostkeeper_daemon.testing_orders import force_order, force_rollback_order, install_order, update_order, with_entry
from hostkeeper_hook import Class, Phase, Verdict


def failed_before(class_: Class, reason: String) -> Reply:
    """The reply of an order that ran to `Failed` before the commit point, blamed on `class_`, with `reason`, now."""
    return Reply.finished(Verdict.failed(Phase.BEFORE_COMMIT, class_), Optional[String](reason.copy()), False)


def deferred(reason: String) -> Reply:
    """The reply of an order that ran to `Deferred` for the stage's 60 seconds, with `reason`, now."""
    return Reply.finished(Verdict.deferred(Optional[UInt64](UInt64(60))), Optional[String](reason.copy()), False)


def install_of(version: String, package_version: String, pin: String, order_try: UInt64) -> Order:
    """The order to install `version` from `package_version`, pinned to `pin`."""
    return with_entry(install_order(String(APT_SERVICE), version, pin, order_try), apt_entry(package_version, pin))


def update_of(version: String, package_version: String, pin: String, order_try: UInt64) -> Order:
    """The order to update to `version` from `package_version`, pinned to `pin`."""
    return with_entry(update_order(String(APT_SERVICE), version, pin, order_try), apt_entry(package_version, pin))


def force_of(version: String, package_version: String, pin: String, order_try: UInt64, halt_generation: UInt64) -> Order:
    """The order to force to `version` from `package_version`, pinned to `pin`."""
    return with_entry(
        force_order(String(APT_SERVICE), version, pin, order_try, halt_generation), apt_entry(package_version, pin)
    )


def rollback_of(version: String, package_version: String, pin: String, order_try: UInt64) -> Order:
    """The order to force-roll-back to `version` from `package_version`, pinned to `pin`."""
    return with_entry(force_rollback_order(String(APT_SERVICE), version, pin, order_try), apt_entry(package_version, pin))


def damage(apt: StdApt, version: String, file: String, text: String) raises:
    """Overwrites `file` of the sealed version `version` with `text`."""
    open_up(join(apt.rig.packages_dir, String(APT_SERVICE)))
    var path = join(apt.version_dir(version), file)
    chmod(path, 0o644)
    write_private(path, text.as_bytes())


def is_dir(path: String) raises -> Bool:
    """Whether a directory is at `path`."""
    var found = lstat(path)
    return Bool(found) and found.value().kind == FileKind.DIRECTORY


def exists(path: String) raises -> Bool:
    """Whether anything is at `path`, a link included."""
    return Bool(lstat(path))


def same_inst(got: Optional[Inst], want: Optional[Inst]) -> Bool:
    """Whether `got` and `want` are both none or the same package state."""
    if not got or not want:
        return not got and not want
    return got.value() == want.value()


def rig_calls(apt: StdApt) -> List[String]:
    """The calls and writes of a force in the apt rig's placed log, coarsely: `stop`, `start` and `reload` of the service
    manager, `unlink` and `link` of a link, and `switch` for the rename of `current` (testing_force.calls, over an apt rig)."""
    var out = List[String]()
    var events = apt.rig.placed_log.log().events()
    for i in range(len(events)):
        ref event = events[i]
        if event.kind == Event.UNIT:
            if event.call.kind == UnitCall.STOP:
                out.append("stop " + event.call.unit)
            elif event.call.kind == UnitCall.START:
                out.append("start " + event.call.unit)
            elif event.call.kind == UnitCall.DAEMON_RELOAD:
                out.append("reload")
        elif event.kind == Event.FS:
            if event.write.kind == FsWrite.REMOVE:
                out.append("unlink " + event.write.first)
            elif event.write.kind == FsWrite.RENAME and _is_current(event.write.second):
                out.append("switch")
            elif event.write.kind == FsWrite.SYMLINK and not is_temporary(_base(event.write.second)):
                out.append("link " + event.write.second)
    return out^


def _is_current(path: String) -> Bool:
    return path == "current" or path.endswith("/current")


def _base(path: String) -> String:
    var parts = path.split("/")
    return String(parts[len(parts) - 1])
