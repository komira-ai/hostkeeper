# =============================================================================
# test_clear_record.mojo -- `clear_record` from a coordinator's order (two-programs.md section 3.2): only a step record that does not
# read is set aside, as `step-record.json.corrupt` with its bytes, and nothing else of the host changes; a record that reads, a held
# lock and a store that fails are refused with their tokens. The order is taken whatever the record says.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/clear_record.rs: a_clear_record_order_refuses_a_record_that_reads_fine,
# a_clear_record_or_abort_order_of_a_bad_service_name_is_invalid_order, a_clear_record_order_clears_a_corrupt_record_and_nothing_else,
# a_clear_record_order_is_refused_while_the_service_lock_is_held, a_clear_record_order_is_accepted_by_both_of_the_executors_paths,
# a_clear_record_order_of_a_record_that_cannot_be_read_is_store_failed and
# a_clear_record_order_whose_rename_fails_is_store_failed_and_leaves_the_record.
#
# Not ported: `the_order_is_taken_by_a_daemon_whose_record_of_the_service_does_not_read`, which runs the real coordinator's
# `Hosts.ClearRecord`, the real heartbeat loop and the real executor end to end: it needs the Rust coordinator in process (SPEC S1),
# and the Links row of step H18.
#
# Files read, staged from //crates/hostkeeper-steps:tests/fixtures/kbf-v0.0.64 under golden/kbf-v0.0.64/ (the `test_data` of this file
# in BUCK): pending.json, running.json, done.json, finished.json and newer-schema.json, the step records the Rust crate wrote at tag
# v0.0.64 (schema 1, and one of schema 2).
#
# Changes from the Rust: the coordinator's order is `clear_record_order(service)` of the harness (order id and try as the wire
# order of the Rust test carries them do not appear in a refusal or in the verdict), the lock of the update the Rust test builds by
# hand is a `Package` taken through `daemon.ctx.locks`, and the files' bytes are compared as `List[UInt8]` (`_bytes`).
# =============================================================================

from libc.path_calls import FileKind
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Verdict

from hostkeeper_config.names import Version

from hostkeeper_proto.agent import Order

from hostkeeper_steps._sys import join, lstat, mkdir_p, read_file, read_text, write_private
from hostkeeper_steps.record import PARAMS_FILE, RECORD_FILE

from hostkeeper_daemon.halt import HELD_HALT_FILE
from hostkeeper_daemon.locks import Package
from hostkeeper_daemon.order_types import HookedVerb, PackageDigest
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import name, snapshot, succeeded
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_orders import abort_verb_order, clear_record_order, d
from hostkeeper_daemon.verb import Verb
from hostkeeper_daemon.verbs_clear_record import CORRUPT_FILE, REASON_RECORD_CLEARED


def _fixture(file: String) raises -> String:
    """A record of the step runner's committed fixtures of schema 1 (and one of schema 2)."""
    return read_text("golden/kbf-v0.0.64/" + file)


def _as_bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(text.as_bytes())
    return out^


def _put(path: String, bytes: List[UInt8]) raises:
    """Writes the file `path` with `bytes`."""
    write_private(path, Span(bytes))


def _with_record(host: StdHost, record: List[UInt8]) raises -> String:
    """`web`'s state directory, made, with `record` as its step record."""
    var dir = join(host.state, "web")
    mkdir_p(dir)
    _put(join(dir, String(RECORD_FILE)), record)
    return dir^


def _bytes(path: String) -> Optional[List[UInt8]]:
    """The bytes of the file at `path`, none when it is absent."""
    try:
        return Optional[List[UInt8]](read_file(path))
    except:
        return None


def _present(path: String) raises -> Bool:
    """Whether anything is at `path` (a link is not followed)."""
    return Bool(lstat(path))


def _is_dir(path: String) raises -> Bool:
    var found = lstat(path)
    return Bool(found) and found.value().kind == FileKind.DIRECTORY


def _cleared() -> Reply:
    """The answer to an order that set the record aside."""
    return Reply.finished(Verdict.succeeded(False), Optional[String](String(REASON_RECORD_CLEARED)), False)


def _reads(what: String) -> Reply:
    return Reply.refused(Refusal.RECORD_READS, "the step record of web " + what + "; only a corrupt one is cleared")


def _update_lock() raises -> Package:
    """The update of `service` to 2.0.0, the lock an order of it holds."""
    var digest = PackageDigest.new(d())
    assert_true(Bool(digest), "a digest")
    return Package(HookedVerb.UPDATE, Version.parse("2.0.0"), digest.take())


def _kept(host: StdHost, dir: String) -> List[String]:
    """What a clear of `web`'s record leaves alone: its held halt and params files, the package directory with `current` and
    `previous`, and another service's state directory."""
    var out = List[String]()
    var files = List[String]()
    files.append(String(HELD_HALT_FILE))
    files.append(String(PARAMS_FILE))
    for i in range(len(files)):
        var bytes = _bytes(join(dir, files[i]))
        if bytes:
            var held = bytes.take()
            out.append(files[i] + ": " + String(unsafe_from_utf8=Span(held)))
        else:
            out.append(files[i] + ": absent")
    out.append("packages:")
    out.extend(snapshot(host.rig.packages_dir))
    out.append("api:")
    out.extend(snapshot(join(host.state, "api")))
    return out^


# Proves a record that reads is not removed by the order: an absent record, one in each state (`pending`, `running`, `done`,
# `finished`), and one of a newer schema are each refused `record_reads` with their own text, and the state directory is byte for byte
# as it was. Catches a record that reads removed by the order.
def test_a_clear_record_order_refuses_a_record_that_reads_fine() raises:
    var host = StdHost.new("clear_reads")
    var daemon = host.daemon()
    mkdir_p(join(host.state, "web"))
    var before = snapshot(host.state)
    assert_equal(daemon.order(clear_record_order("web")), _reads("is absent"))
    assert_equal(snapshot(host.state), before)
    var files = List[String]()
    var whats = List[String]()
    files.append("pending.json")
    whats.append("reads")
    files.append("running.json")
    whats.append("reads")
    files.append("done.json")
    whats.append("reads")
    files.append("finished.json")
    whats.append("reads")
    files.append("newer-schema.json")
    whats.append("has schema 2, of a newer hostkeeper")
    for i in range(len(files)):
        _ = _with_record(host, _as_bytes(_fixture(files[i])))
        var row_before = snapshot(host.state)
        assert_equal(daemon.order(clear_record_order("web")), _reads(whats[i]), files[i])
        assert_equal(snapshot(host.state), row_before, files[i])
    _ = host^


# Proves a service name that breaks its rule does not reach the state directory: the `clear_record` order and the `abort` order of
# `a b` are each refused `invalid_order`, and the state directory is byte for byte as it was. Catches a bad service name reaching the
# state directory.
def test_a_clear_record_or_abort_order_of_a_bad_service_name_is_invalid_order() raises:
    var host = StdHost.new("clear_bad_name")
    var daemon = host.daemon()
    _ = _with_record(host, _as_bytes("{"))
    var before = snapshot(host.state)
    var orders = List[Order]()
    orders.append(clear_record_order("a b"))
    orders.append(abort_verb_order("a b"))
    for i in range(len(orders)):
        var reply = daemon.order(orders[i].copy())
        assert_true(reply.refusal() == Optional[Refusal](Refusal.INVALID_ORDER), String(reply))
    assert_equal(snapshot(host.state), before)
    _ = host^


# Proves the order deletes nothing beyond the record: an empty record, a truncated one and one with a field of the wrong type are each
# renamed to `step-record.json.corrupt` with the same bytes (replacing the one before) and answered `succeeded` with the reason
# `record_cleared`; the held halt, the params file, the package directory with `current` and `previous`, and another service's state
# directory are byte for byte as they were; and the next order of the service runs as generation 1. Catches an order that deletes
# anything beyond the record, or leaves the corrupt record in place.
def test_a_clear_record_order_clears_a_corrupt_record_and_nothing_else() raises:
    var host = StdHost.new("clear_corrupt")
    var web_versions = List[String]()
    web_versions.append("0.9.0")
    web_versions.append("1.0.0")
    web_versions.append("2.0.0")
    for i in range(len(web_versions)):
        _ = host.publish("web", web_versions[i])
    var api_versions = List[String]()
    api_versions.append("1.0.0")
    api_versions.append("2.0.0")
    for i in range(len(api_versions)):
        _ = host.publish("api", api_versions[i])
    var daemon = host.daemon()
    # `web` runs 1.0.0 with 0.9.0 as its previous release.
    assert_equal(daemon.order(host.install("web", "0.9.0", 1)), succeeded())
    assert_equal(daemon.order(host.update("web", "1.0.0", 2)), succeeded())
    assert_equal(daemon.order(host.install("api", "1.0.0", 1)), succeeded())
    assert_equal(daemon.order(host.update("api", "2.0.0", 2)), succeeded())
    var finished = _fixture("finished.json")
    var raw = _as_bytes(finished)
    var truncated = List[UInt8]()
    for i in range(len(raw) // 2):
        truncated.append(raw[i])
    var wrong_type = finished.replace('"generation": 13', '"generation": "thirteen"')
    assert_true(wrong_type != finished, "the fixture has the field")
    var dir = _with_record(host, List[UInt8]())
    _put(join(dir, String(HELD_HALT_FILE)), _as_bytes("3\n"))
    _put(join(dir, String(PARAMS_FILE)), _as_bytes("left = 1\n"))
    var before = _kept(host, dir)
    var corrupts = List[List[UInt8]]()
    corrupts.append(List[UInt8]())
    corrupts.append(truncated^)
    corrupts.append(_as_bytes(wrong_type))
    for i in range(len(corrupts)):
        _ = _with_record(host, corrupts[i].copy())
        assert_equal(daemon.order(clear_record_order("web")), _cleared(), String(i))
        assert_false(_present(join(dir, String(RECORD_FILE))), String(i))
        var aside = _bytes(join(dir, String(CORRUPT_FILE)))
        assert_true(Bool(aside), "set aside: " + String(i))
        assert_true(aside.value() == corrupts[i], "the bytes set aside: " + String(i))
        assert_equal(_kept(host, dir), before, String(i))
    assert_equal(daemon.order(host.update("web", "2.0.0", 1)), succeeded())
    assert_equal(host.record("web").generation, UInt64(1))
    _ = host^


# Proves the order takes the service's lock: with the lock held, the order of a corrupt record is refused `busy`, naming the holder,
# and the record stays where it is. Catches an order that ignores the service's lock.
def test_a_clear_record_order_is_refused_while_the_service_lock_is_held() raises:
    var host = StdHost.new("clear_record_busy")
    var daemon = host.daemon()
    var dir = _with_record(host, _as_bytes("{"))
    var guard = daemon.ctx.locks.take(name("web"), _update_lock())
    var detail = "web is locked by an order to update it to 2.0.0"
    assert_equal(daemon.order(clear_record_order("web")), Reply.refused(Refusal.BUSY, detail))
    var in_place = _bytes(join(dir, String(RECORD_FILE)))
    assert_true(Bool(in_place), "in place")
    assert_true(in_place.value() == _as_bytes("{"))
    guard^.release()
    _ = host^


# Proves both paths of the executor take the order: the wire's `clear_record` case given to `order` and the verb given to `execute`
# each clear a corrupt record and answer `record_cleared`, and neither leaves the service's lock held. Catches the order still
# refused, or run only by one of its two paths.
def test_a_clear_record_order_is_accepted_by_both_of_the_executors_paths() raises:
    var host = StdHost.new("clear_record_order")
    var daemon = host.daemon()
    var dir = _with_record(host, _as_bytes("{"))
    assert_equal(daemon.order(clear_record_order("web")), _cleared())
    assert_false(_present(join(dir, String(RECORD_FILE))))
    assert_false(Bool(daemon.ctx.locks.holder(name("web"))))
    _ = _with_record(host, _as_bytes("["))
    assert_equal(daemon.execute(Verb.clear_record(name("web"))), _cleared())
    var aside = _bytes(join(dir, String(CORRUPT_FILE)))
    assert_true(Bool(aside), "set aside")
    assert_true(aside.value() == _as_bytes("["))
    assert_false(Bool(daemon.ctx.locks.holder(name("web"))))
    _ = host^


# Proves a record that cannot be read at all is not taken for a corrupt one: with a directory in the record's place the order is
# `store_failed` (a refusal, not an interruption), and nothing is renamed. Catches a record that cannot be read taken for a corrupt one.
def test_a_clear_record_order_of_a_record_that_cannot_be_read_is_store_failed() raises:
    var host = StdHost.new("clear_record_dir")
    var daemon = host.daemon()
    var dir = join(host.state, "web")
    mkdir_p(join(dir, String(RECORD_FILE)))
    var reply = daemon.order(clear_record_order("web"))
    assert_true(reply.refusal() == Optional[Refusal](Refusal.STORE_FAILED), String(reply))
    assert_true(reply.kind == Reply.REFUSED, String(reply))
    assert_true(_is_dir(join(dir, String(RECORD_FILE))))
    assert_false(_present(join(dir, String(CORRUPT_FILE))))
    _ = host^


# Proves a rename that fails is not reported as cleared: with a directory that holds a file in the place of `step-record.json.corrupt`,
# the rename fails, the order is `store_failed`, and the corrupt record is still where it was. Catches a failed rename reported as
# cleared.
def test_a_clear_record_order_whose_rename_fails_is_store_failed_and_leaves_the_record() raises:
    var host = StdHost.new("clear_record_rename")
    var daemon = host.daemon()
    var dir = _with_record(host, _as_bytes("{"))
    mkdir_p(join(join(dir, String(CORRUPT_FILE)), "in-the-way"))
    var reply = daemon.order(clear_record_order("web"))
    assert_true(reply.refusal() == Optional[Refusal](Refusal.STORE_FAILED), String(reply))
    assert_true(reply.kind == Reply.REFUSED, String(reply))
    var in_place = _bytes(join(dir, String(RECORD_FILE)))
    assert_true(Bool(in_place), "in place")
    assert_true(in_place.value() == _as_bytes("{"))
    _ = host^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
