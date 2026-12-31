# =============================================================================
# hook_steps.mojo -- the steps after `prepare`: `cutover`, `verify`, `rollback`, `cleanup` and `uninstall`, and the boot step
# `reconcile` (hook.mojo says what each does). The port of crates/hostkeeper-pxe/src/hook/steps.rs.
# =============================================================================
#
# A step that takes the boot directory's lock holds it to its last line (`Lock.hold`); `verify` takes none.
#
# Deviations from the Rust: a path is text; the entries of the boot directory are listed by hostkeeper_steps' `list_entries`,
# which refuses a name that is not UTF-8 (the Rust walks it); the Rust runs `rollback`'s `previous != Some(target)` over
# `Option<&str>`, here an `Optional[String]` compared by hand.
# =============================================================================

from libc.path_calls import FileKind

from hostkeeper_steps._sys import join, list_entries

from hostkeeper_pxe.hook_boot import (
    CURRENT,
    current_version,
    is_dir,
    point_current,
    remove_file,
    remove_tree,
)
from hostkeeper_pxe.hook_host import BootFetch, Failure, Host
from hostkeeper_pxe.hook_lock import Lock
from hostkeeper_pxe.hook_params import HookParams
from hostkeeper_pxe.hook_prepare import prepare
from hostkeeper_pxe.hook_systemctl import Systemctl

comptime VERIFY_RETRY_SECS: UInt64 = 2
"""The seconds `verify` asks to be run again after, while the unit is not active."""
comptime NOT_LOADED: Int = 5
"""`systemctl stop`'s exit code for a unit that is not loaded."""


def _point(params: HookParams, version: String) raises Failure:
    """Points `current` at `version`."""
    try:
        point_current(params.boot_dir, version)
    except e:
        raise Failure.io(join(params.boot_dir, CURRENT), e)


def _words(*args: String) -> List[String]:
    var out = List[String]()
    for arg in args:
        out.append(arg.copy())
    return out^


def _accepts(accepted: List[Int], code: Int) -> Bool:
    for one in accepted:
        if one == code:
            return True
    return False


def _systemctl[S: Systemctl, F: BootFetch](
    host: Host[S, F], args: List[String], accepted: List[Int], reason: String
) raises Failure:
    """Runs `systemctl <args>`; an exit code outside `accepted`, and a program that cannot be run, are the release failure
    `reason`."""
    var words = String(" ").join(args)
    var code = 0
    try:
        code = host.systemctl.run(args)
    except e:
        raise Failure.release(reason, "systemctl " + words + " could not run: " + String(e))
    if not _accepts(accepted, code):
        raise Failure.release(reason, "systemctl " + words + " exited " + String(code))


def _ok() -> List[Int]:
    var out = List[Int]()
    out.append(0)
    return out^


def _ok_or_not_loaded() -> List[Int]:
    var out = _ok()
    out.append(NOT_LOADED)
    return out^


def _cutover_locked[S: Systemctl, F: BootFetch](host: Host[S, F], params: HookParams) raises Failure:
    var dir = join(params.boot_dir, params.target)
    if not is_dir(dir):
        raise Failure.release("not_prepared", dir + " is not a directory: the version was not prepared")
    _point(params, params.target)
    _systemctl(host, _words("restart", params.unit), _ok(), "not_started")


def cutover[S: Systemctl, F: BootFetch](host: Host[S, F], params: HookParams) raises Failure:
    """Points `current` at the target and restarts the unit."""
    var lock = Lock.create(params.boot_dir)
    _cutover_locked(host, params)
    lock.hold()


def reconcile[S: Systemctl, F: BootFetch](
    host: Host[S, F], params: HookParams, mut err: Some[Writer]
) raises Failure:
    """The boot step: nothing when `current` already points at the target's directory; otherwise `prepare` (which keeps a
    sealed set of the target), then `current` pointed at the target and the unit restarted if it runs (`try-restart`, which
    starts no unit; a unit that is not loaded is no error)."""
    var served = current_version(params.boot_dir)
    if Bool(served) and served.value() == params.target and is_dir(join(params.boot_dir, params.target)):
        return
    prepare(host, params, err)
    var lock = Lock.create(params.boot_dir)
    _point(params, params.target)
    _systemctl(host, _words("try-restart", params.unit), _ok_or_not_loaded(), "not_restarted")
    lock.hold()


def verify[S: Systemctl, F: BootFetch](host: Host[S, F], params: HookParams) raises Failure:
    """The unit is active, or the step is deferred."""
    var active = False
    try:
        active = host.systemctl.run(_words("is-active", "--quiet", params.unit)) == 0
    except:
        pass
    if not active:
        raise Failure.deferred("not_active", VERIFY_RETRY_SECS, params.unit + " is not active")


def _rollback_locked[S: Systemctl, F: BootFetch](host: Host[S, F], params: HookParams) raises Failure:
    var previous = Optional[String]()
    if params.previous:
        if is_dir(join(params.boot_dir, params.previous.value())):
            previous = Optional[String](params.previous.value().copy())
    if previous:
        # A failed `prepare` never moved `current`: the live server stays as it is.
        var served = current_version(params.boot_dir)
        if not (Bool(served) and served.value() == previous.value()):
            _point(params, previous.value())
            _systemctl(host, _words("restart", params.unit), _ok(), "not_restarted")
    else:
        _systemctl(host, _words("stop", params.unit), _ok_or_not_loaded(), "not_stopped")
        var current = join(params.boot_dir, CURRENT)
        try:
            remove_file(current)
        except e:
            raise Failure.io(current, e)
    if not (Bool(previous) and previous.value() == params.target):
        var dir = join(params.boot_dir, params.target)
        try:
            remove_tree(dir)
        except e:
            raise Failure.io(dir, e)


def rollback[S: Systemctl, F: BootFetch](host: Host[S, F], params: HookParams) raises Failure:
    """Puts the previous boot set back (pointing `current` at it and restarting the unit only when it does not already serve
    it), or stops the unit when there is none; removes the target's."""
    var lock = Lock.create(params.boot_dir)
    _rollback_locked(host, params)
    lock.hold()


def _cleanup_locked(params: HookParams) raises Failure:
    var kinds = List[Bool]()
    var names = List[String]()
    try:
        var entries = list_entries(params.boot_dir)
        for i in range(len(entries)):
            names.append(entries[i].path.copy())
            kinds.append(entries[i].stat.kind == FileKind.DIRECTORY)
    except e:
        raise Failure.io(params.boot_dir, e)
    for i in range(len(names)):
        if names[i] == CURRENT or names[i] == params.target:
            continue
        var path = join(params.boot_dir, names[i])
        try:
            if kinds[i]:
                remove_tree(path)
            else:
                remove_file(path)
        except e:
            raise Failure.io(path, e)


def cleanup(params: HookParams) raises Failure:
    """Removes every entry of the boot directory but `current` and the target."""
    var lock = Lock.create(params.boot_dir)
    _cleanup_locked(params)
    lock.hold()


def uninstall(params: HookParams) raises Failure:
    """Removes the boot directory whole; one that is not there is done."""
    if not is_dir(params.boot_dir):
        return
    var lock = Lock.open(params.boot_dir)
    try:
        remove_tree(params.boot_dir)
    except e:
        raise Failure.io(params.boot_dir, e)
    lock.hold()
