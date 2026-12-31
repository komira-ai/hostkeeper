# =============================================================================
# test_halt.mojo -- the held halt generation: persisted, never lowered while it is kept, removed when its halt is lifted, never read as
# 0 when it is not a number, and written so that a crash leaves it absent or whole.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/halt.rs, every test of it:
# the_held_halt_generation_survives_a_restart_and_is_never_lowered, held_halt_is_written_with_temp_fsync_rename,
# a_held_halt_that_cannot_be_read_or_written_is_an_error and a_held_halt_is_read_as_written_or_absent_and_removed.
#
# Changes from the Rust: `raise` is `raise_to` (a Mojo keyword), the gate that stops a write at a step is a `WriteGate` (data), and a
# `Result` is a typed raise, caught here into an `Optional[HaltError]` (`_get_error`, `_raise_error`, `_remove_error`). The scratch
# directory is the harness's `Scratch`, removed when it goes out of use.
#
# New in the Mojo port: the file the store writes is read back as bytes (`5\n`) and its mode and its directory's mode are asserted
# with the same values as the Rust test; no other fixture file is read.
# =============================================================================

from libc.path_calls import FileKind
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import ServiceName

from hostkeeper_steps._sys import lstat, mkdir_p, read_text, symlink

from hostkeeper_daemon.files import WriteGate, WriteStep
from hostkeeper_daemon.halt import HELD_HALT_FILE, HaltError, HaltStore
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon_health.testing_scratch import Scratch


def _web() raises -> ServiceName:
    return name("web")


def _mode(path: String) raises -> Int:
    """The permission bits of `path`, a link not followed."""
    var found = lstat(path)
    assert_true(Bool(found), path)
    return Int(found.value().mode) & 0o7777


def _put(path: String, text: String) raises:
    """Writes the file `path` with `text`."""
    with open(path, "w") as f:
        f.write(text)


def _get_error(store: HaltStore, service: ServiceName) -> Optional[HaltError]:
    """The error `store.get(service)` raises, none when it reads."""
    try:
        _ = store.get(service)
    except e:
        return Optional[HaltError](e.copy())
    return None


def _raise_error(store: HaltStore, service: ServiceName, generation: UInt64) -> Optional[HaltError]:
    """The error `store.raise_to(service, generation)` raises, none when it holds."""
    try:
        store.raise_to(service, generation)
    except e:
        return Optional[HaltError](e.copy())
    return None


def _remove_error(store: HaltStore, service: ServiceName) -> Optional[HaltError]:
    """The error `store.remove(service)` raises, none when it removes."""
    try:
        store.remove(service)
    except e:
        return Optional[HaltError](e.copy())
    return None


def _file_text(path: String) raises -> String:
    return read_text(path)


# Proves a halt is kept across a restart and its generation is never lowered, and a file that holds no number is never read as 0: a
# missing file reads 0; a raise is read back by a new store on the same directory; a lower raise is refused with its text and changes
# nothing; the same one again changes nothing; the file is `5\n` at mode 0600 in a 0700 directory; a file of garbage (empty, a lone
# newline, a letter, no newline, a sign, a number past 64 bits) is an error naming the service and the file's text, and a raise
# over it fails too. Catches a halt that a restart lifts, a generation that goes down, or a file that does not hold a number read
# as 0 (which would lift the halt).
def test_the_held_halt_generation_survives_a_restart_and_is_never_lowered() raises:
    var scratch = Scratch.new("halt_keep")
    var state = scratch.join("state")
    var store = HaltStore(state)
    assert_equal(store.get(_web()), UInt64(0), "missing reads 0")
    store.raise_to(_web(), 5)
    var restarted = HaltStore(state)
    assert_equal(restarted.get(_web()), UInt64(5), "read")
    var lower = _raise_error(restarted, _web(), 3)
    assert_true(Bool(lower), "lower")
    assert_equal(String(lower.value()), "the held halt generation of web is 5; it is never lowered to 3")
    assert_equal(lower.value().kind, HaltError.LOWER)
    assert_equal(lower.value().held, UInt64(5))
    assert_equal(lower.value().asked, UInt64(3))
    assert_false(Bool(_raise_error(restarted, _web(), 5)), "the same again")
    assert_equal(restarted.get(_web()), UInt64(5), "read")
    var file = state + "/web/" + HELD_HALT_FILE
    assert_equal(_file_text(file), "5\n")
    assert_equal(_mode(file), 0o600)
    assert_equal(_mode(state + "/web"), 0o700)
    var garbage = List[String]()
    var shown = List[String]()
    garbage.append("")
    shown.append('""')
    garbage.append("\n")
    shown.append('"\\n"')
    garbage.append("x\n")
    shown.append('"x\\n"')
    garbage.append("5")
    shown.append('"5"')
    garbage.append("-1\n")
    shown.append('"-1\\n"')
    garbage.append("18446744073709551616\n")
    shown.append('"18446744073709551616\\n"')
    for i in range(len(garbage)):
        _put(file, garbage[i])
        var error = _get_error(restarted, _web())
        assert_true(Bool(error), shown[i])
        assert_equal(String(error.value()), "the held halt generation of web is not a number: " + shown[i])
        assert_true(Bool(_raise_error(restarted, _web(), 9)), shown[i])
    _ = scratch^


# Proves a held-halt file is written temp, fsync, rename: stopped before the rename, the old value stands and the file is whole (`2\n`,
# and a new store reads 2); stopped after it, the new value is there, whole (`7\n`, read 7), and the error is still raised; a gate that
# stops nowhere writes (8). The error of a crash names its step (`BeforeRename`). Catches a held halt file that a crash leaves half
# written.
def test_held_halt_is_written_with_temp_fsync_rename() raises:
    var scratch = Scratch.new("halt_crash")
    var state = scratch.join("state")
    HaltStore(state).raise_to(_web(), 2)
    var file = state + "/web/" + HELD_HALT_FILE
    var before = HaltStore(state).with_gate(WriteGate.at(WriteStep.BEFORE_RENAME))
    var crashed = _raise_error(before, _web(), 7)
    assert_true(Bool(crashed), "stopped before the rename")
    assert_true("BeforeRename" in String(crashed.value()), String(crashed.value()))
    assert_equal(_file_text(file), "2\n")
    assert_equal(HaltStore(state).get(_web()), UInt64(2))
    var after = HaltStore(state).with_gate(WriteGate.at(WriteStep.AFTER_RENAME))
    assert_true(Bool(_raise_error(after, _web(), 7)), "stopped after the rename")
    assert_equal(_file_text(file), "7\n")
    assert_equal(HaltStore(state).get(_web()), UInt64(7))
    var passing = HaltStore(state).with_gate(WriteGate.never())
    passing.raise_to(_web(), 8)
    assert_equal(HaltStore(state).get(_web()), UInt64(8))
    _ = scratch^


# Proves an unreadable file is not read as 0 and a write where the service's directory cannot be made is not reported as done: a
# directory in the file's place is an I/O error saying the generation of web cannot be read or written; a dangling link where the
# service's directory goes makes `raise_to` fail with the same kind. Catches an unreadable file read as 0, and a failed directory
# reported as done.
def test_a_held_halt_that_cannot_be_read_or_written_is_an_error() raises:
    var scratch = Scratch.new("halt_io")
    var state = scratch.join("state")
    mkdir_p(state + "/web/" + HELD_HALT_FILE)
    var unreadable = _get_error(HaltStore(state), _web())
    assert_true(Bool(unreadable), "a directory")
    assert_equal(unreadable.value().kind, HaltError.IO, String(unreadable.value()))
    assert_true(
        String(unreadable.value()).startswith("the held halt generation of web cannot be read or written: "),
        String(unreadable.value()),
    )
    var linked = scratch.join("linked")
    mkdir_p(linked)
    symlink("nowhere", linked + "/web")
    var error = _raise_error(HaltStore(linked), _web(), 1)
    assert_true(Bool(error), "not a directory")
    assert_equal(error.value().kind, HaltError.IO, String(error.value()))
    _ = scratch^


# Proves `read` tells no file from a written 0 and `remove` takes the generation away: a removed file reads `None` and 0, and removing it
# again is no error; a directory in the file's place is an error naming the service, and stays. Catches a removed generation that reads
# back, a missing file read as a generation, or a file that cannot be removed reported as removed.
def test_a_held_halt_is_read_as_written_or_absent_and_removed() raises:
    var scratch = Scratch.new("halt_remove")
    var state = scratch.join("state")
    var store = HaltStore(state)
    assert_false(Bool(store.read(_web())), "no file")
    store.raise_to(_web(), 7)
    var written = store.read(_web())
    assert_true(Bool(written), "the file")
    assert_equal(written.value(), UInt64(7))
    store.remove(_web())
    assert_false(Bool(store.read(_web())), "no file")
    assert_equal(store.get(_web()), UInt64(0), "no file")
    assert_false(Bool(lstat(state + "/web/" + HELD_HALT_FILE)))
    store.remove(_web())

    var in_the_way = state + "/api/" + HELD_HALT_FILE
    mkdir_p(in_the_way)
    var api = name("api")
    var error = _remove_error(store, api)
    assert_true(Bool(error), "a directory")
    assert_true(
        String(error.value()).startswith("the held halt generation of api cannot be read or written: "), String(error.value())
    )
    var found = lstat(in_the_way)
    assert_true(Bool(found) and found.value().kind == FileKind.DIRECTORY, "the directory stays")
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
