# =============================================================================
# test_errors.mojo -- the error values of the package: the class, reason and text of every refusal, the
# text of every owner, and the lock `Placer.lock` hands out.
# =============================================================================
#
# The port of crates/hostkeeper-placed/tests/errors.rs (every_placed_error_has_its_class_and_reason,
# io_and_locked_errors_keep_their_source, every_owner_has_its_text, failing_reload_is_a_units_error,
# a_foreign_lock_has_its_class_reason_and_text, placer_lock_returns_the_token_and_a_second_lock_is_refused), of
# crates/hostkeeper-placed/tests/switch.rs (a_reload_is_one_daemon_reload_under_the_lock) and of
# crates/hostkeeper-placed/src/placer_tests.rs (a_dropped_lock_is_free_while_a_copy_of_its_descriptor_lives).
#
# An error is one struct of a `kind` (`PlacedError.PATH_CONFLICT`, `CORRUPT`, `NEWER_SCHEMA`, `IO`, `LOCKED`, `UNITS`,
# `FOREIGN_LOCK`) with the fields of every kind, built by a static constructor per variant; `String(error)` is the Rust
# Display text word for word. `class_()` is `hostkeeper_config.manifest.Class`. The `source` of an Io or a Locked error is
# the `IoError` it carries. `PlacedLock.try_clone_fd()` is the seam of the test of the dropped lock: a second descriptor of the
# lock's open file, as a child process spawned meanwhile holds one. No fixture file is read.
# =============================================================================

from hostkeeper_config.manifest import Class
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_placed._sys import IoError, lstat, remove_tree, symlink
from hostkeeper_placed.error import Owner, PlacedError
from hostkeeper_placed.fakes import FakeUnitControl
from hostkeeper_placed.lock import PlacedLock
from hostkeeper_placed.placer import Placer
from hostkeeper_placed.rig import World, expect_list, lines, put, there
from hostkeeper_placed.unit_control import UnitControlError

comptime PLACE = "/var/lib/hostkeeper/packages/tierstore/current"
comptime RECORD = "/var/lib/hostkeeper/placed.json"


def _units_error() -> UnitControlError:
    return UnitControlError("systemctl daemon-reload", "exit status 1")


def _check(error: PlacedError, class_: Class, reason: String, text: String) raises:
    assert_true(error.class_() == class_, text)
    assert_equal(error.reason(), reason, text)
    assert_equal(String(error), text)


def test_every_placed_error_has_its_class_and_reason() raises:
    """Proves each variant has its class (Release for a path conflict, Environment for the rest), its reason token
    (`path_conflict`, `link_failed`, `daemon_reload_failed`) and its exact text. Catches a wrong class or reason for any
    variant, and a changed message."""
    _check(
        PlacedError.path_conflict(PLACE, Owner.file()),
        Class.RELEASE,
        "path_conflict",
        "/var/lib/hostkeeper/packages/tierstore/current is held by a regular file",
    )
    _check(
        PlacedError.corrupt(RECORD, "expected a map"),
        Class.ENVIRONMENT,
        "link_failed",
        "/var/lib/hostkeeper/placed.json is not a placed-path record: expected a map",
    )
    _check(
        PlacedError.newer_schema(RECORD, UInt64(7)),
        Class.ENVIRONMENT,
        "link_failed",
        "/var/lib/hostkeeper/placed.json has schema 7; this daemon reads schema 1 and leaves it as it is",
    )
    _check(
        PlacedError.io("write", RECORD, IoError.other("disk full")),
        Class.ENVIRONMENT,
        "link_failed",
        "cannot write /var/lib/hostkeeper/placed.json: disk full",
    )
    _check(
        PlacedError.locked(RECORD, IoError.other("busy")),
        Class.ENVIRONMENT,
        "link_failed",
        "another daemon holds /var/lib/hostkeeper/placed.json, or its lock cannot be taken: busy",
    )
    _check(
        PlacedError.units(_units_error()),
        Class.ENVIRONMENT,
        "daemon_reload_failed",
        "systemctl daemon-reload failed: exit status 1",
    )


def test_a_foreign_lock_has_its_class_reason_and_text() raises:
    """Proves a record written under the lock of another state directory has the class Environment, the reason `link_failed`
    and the text naming both files. Catches a wrong class, reason or text of ForeignLock."""
    var foreign = PlacedError.foreign_lock("/var/lib/other/placed.lock", RECORD)
    _check(
        foreign,
        Class.ENVIRONMENT,
        "link_failed",
        "the lock /var/lib/other/placed.lock is not the lock of /var/lib/hostkeeper/placed.json",
    )


def test_io_and_locked_errors_keep_their_source() raises:
    """Proves an Io and a Locked error carry the `IoError` they were made of, and the other variants carry none. Catches a
    lost source, which a log line needs to name the cause."""
    var read_error = PlacedError.io("read", "/p", IoError.other("cause"))
    var locked = PlacedError.locked("/p", IoError.other("cause"))
    assert_equal(String(read_error.source.value()), "cause")
    assert_equal(String(locked.source.value()), "cause")
    assert_false(Bool(PlacedError.corrupt("/p", "x").source))
    assert_false(Bool(PlacedError.path_conflict("/p", Owner.directory()).source))


def test_every_owner_has_its_text() raises:
    """Proves each owner of a path is described in its exact words, and owners are equal when their kind and target are.
    Catches an owner described wrongly in a path_conflict message."""
    assert_equal(String(Owner.file()), "a regular file")
    assert_equal(String(Owner.directory()), "a directory")
    assert_equal(String(Owner.link("/srv/elsewhere")), "a link to /srv/elsewhere")
    assert_equal(String(Owner.other()), "a socket, pipe or device")
    assert_true(Owner.link("/a") == Owner.link("/a"))
    assert_true(Owner.link("/a") != Owner.link("/b"))
    assert_true(Owner.file() != Owner.directory())


def test_failing_reload_is_a_units_error() raises:
    """Proves a failed reload is returned as Units carrying the fake's action and reason, with the class Environment and the
    reason `daemon_reload_failed`, and the call was made once. Catches a reload failure swallowed or mis-wrapped."""
    var world = World.new(test_tmpdir(), "errors_reload")
    var units = FakeUnitControl.failing(world.log)
    var placer = Placer.new(world.roots, world.fs, units)
    var failed = Optional[PlacedError]()
    try:
        placer.reload()
    except e:
        failed = Optional[PlacedError](e.copy())
    assert_true(Bool(failed))
    assert_equal(failed.value().kind, PlacedError.UNITS)
    assert_true(failed.value().units_error.value() == UnitControlError("DaemonReload", "the fake fails every call"))
    assert_true(failed.value().class_() == Class.ENVIRONMENT)
    assert_equal(failed.value().reason(), "daemon_reload_failed")
    expect_list(world.unit_calls_text(), lines("DaemonReload"))


def test_a_reload_is_one_daemon_reload_under_the_lock() raises:
    """Proves the reload is one `daemon-reload` call, refused as Locked while another holds the lock (and nothing runs), and
    a failed reload is the units' error with the lock released again. Catches a reload that runs without the lock of
    placed.json, or leaves it held."""
    var world = World.new(test_tmpdir(), "errors_reload_lock")
    var placer = world.placer()
    placer.reload()
    expect_list(world.unit_calls_text(), lines("DaemonReload"))
    assert_true(placer.roots() == world.roots)

    var held = placer.lock()
    var refused = Optional[PlacedError]()
    try:
        placer.reload()
    except e:
        refused = Optional[PlacedError](e.copy())
    assert_true(Bool(refused))
    assert_equal(refused.value().kind, PlacedError.LOCKED)
    expect_list(world.unit_calls_text(), lines("DaemonReload"))
    _ = held^

    world.units.fail_reload()
    var failed = Optional[PlacedError]()
    try:
        placer.reload()
    except e:
        failed = Optional[PlacedError](e.copy())
    assert_true(Bool(failed))
    assert_equal(failed.value().kind, PlacedError.UNITS)
    assert_true(failed.value().class_() == Class.ENVIRONMENT)
    assert_equal(failed.value().reason(), "daemon_reload_failed")
    var again = placer.lock()
    _ = again^


def test_placer_lock_returns_the_token_and_a_second_lock_is_refused() raises:
    """Proves the first lock is a `PlacedLock` on the file `placed.lock`, a second while it is held is Locked naming the lock
    file with the class Environment, the reason `link_failed`, the text of the Rust message and a source, and once the first
    is dropped the lock can be taken again. Catches a `Placer.lock` that returns no token or lets two holders in."""
    var world = World.new(test_tmpdir(), "errors_lock")
    var placer = world.placer()
    var lock = placer.lock()
    assert_true(there(world.host("/var/lib/hostkeeper/placed.lock")))
    assert_equal(lock.path(), world.host("/var/lib/hostkeeper/placed.lock"))
    var refused = Optional[PlacedError]()
    try:
        _ = placer.lock()
    except e:
        refused = Optional[PlacedError](e.copy())
    assert_true(Bool(refused))
    var error = refused.value().copy()
    assert_equal(error.kind, PlacedError.LOCKED)
    assert_equal(error.path, "/var/lib/hostkeeper/placed.lock")
    assert_true(error.class_() == Class.ENVIRONMENT)
    assert_equal(error.reason(), "link_failed")
    assert_true(
        String(error).startswith(
            "another daemon holds /var/lib/hostkeeper/placed.lock, or its lock cannot be taken: "
        ),
        String(error),
    )
    assert_true(Bool(error.source))
    _ = lock^
    var again = placer.lock()
    _ = again^


def test_a_lock_file_is_private_and_never_a_link() raises:
    """Proves the lock file is created with mode 0600, a state directory that is not there is an Io error of `open` naming
    the lock file, and a lock file that is a link is refused and its target left alone (the file is opened without following
    a link). Catches a lock file readable by others, or a lock that follows a link."""
    var world = World.new(test_tmpdir(), "errors_lock_file")
    var placer = world.placer()
    var lock = placer.lock()
    assert_equal(lstat(world.host("/var/lib/hostkeeper/placed.lock")).value().mode & 0o777, 0o600)
    _ = lock^

    remove_tree(world.host("/var/lib/hostkeeper"))
    var missing = Optional[PlacedError]()
    try:
        _ = placer.lock()
    except e:
        missing = Optional[PlacedError](e.copy())
    assert_true(Bool(missing))
    assert_equal(missing.value().kind, PlacedError.IO)
    assert_equal(missing.value().op, "open")
    assert_equal(missing.value().path, "/var/lib/hostkeeper/placed.lock")

    var other = World.new(test_tmpdir(), "errors_lock_link")
    put(other.host("/var/lib/hostkeeper/elsewhere"), "keep")
    symlink("elsewhere", other.host("/var/lib/hostkeeper/placed.lock"))
    var refused = Optional[PlacedError]()
    try:
        _ = other.placer().lock()
    except e:
        refused = Optional[PlacedError](e.copy())
    assert_true(Bool(refused))
    assert_equal(refused.value().kind, PlacedError.IO)
    assert_equal(refused.value().op, "open")


def test_a_dropped_lock_is_free_while_a_copy_of_its_descriptor_lives() raises:
    """Proves a dropped `PlacedLock` lets the next holder in while another descriptor of its open file still lives, as a
    child process spawned meanwhile holds a copy of every descriptor until its exec. Catches a lock released only by closing
    its descriptor, which a concurrent spawn keeps held for the moment the child takes to exec, so the next `lock` fails
    Locked with no holder."""
    var world = World.new(test_tmpdir(), "errors_dropped_lock")
    var placer = world.placer()
    var lock = placer.lock()
    var copy = lock.try_clone_fd()
    _ = lock^
    var second = placer.lock()
    _ = second^
    _ = copy^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
