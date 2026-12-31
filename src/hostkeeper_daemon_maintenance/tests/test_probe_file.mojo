# =============================================================================
# test_probe_file.mojo -- the file a Mac probe leaves for the next report: `write_probe` and `read_probe`.
# =============================================================================
#
# The port of `PROBE_FILE`, `MAX_PROBE_FILE_BYTES`, `read_probe` and `write_probe` of crates/hostkeeper-daemon/src/maintenance_hook/
# probe.rs (lines 52-54 and 294-316). Rust tests for them live in the Mac's probe tests, which test_probe_kind.mojo ports; these tests write and read the file with `write_probe` and `read_probe` alone. Every directory is below the test's temporary directory.
#
# Deviation from the Rust: the text of a file that does not decode is the text of komira's decoder, not prost's; the tests assert
# the kind and that the size text is not given.
#
# Tests:
#   * test_the_file_has_its_name_and_its_bound -- the name `maintenance-probe.pb` and 8192 bytes. Catches a file name or bound the
#     Mac's probe (`probe_kind`) would not find.
#   * test_a_probe_written_is_read_back_the_same -- every field, a step with an exit code, one without and a cut output, comes
#     back byte for byte (compared by their encoding). Catches a field lost on the way.
#   * test_writing_again_replaces_the_file_and_leaves_no_staging_file -- the second probe is the one read, the directory holds the
#     file alone, and a staging file an earlier crash left is replaced. Catches a write in place, which a reader could see half done.
#   * test_a_file_of_exactly_the_bound_is_read -- a probe encoding to 8192 bytes is read. Catches a bound off by one.
#   * test_a_file_over_the_bound_is_refused_with_its_size -- 8193 bytes are refused with `8193 bytes, more than 8192`. Catches a file
#     read whole that a probe never writes.
#   * test_a_missing_file_is_not_found -- the error of the missing file is `NOT_FOUND`. Catches a missing file read as an empty probe.
#   * test_a_file_that_does_not_decode_is_refused -- bytes that are no message give an `OTHER` error and not the size text. Catches
#     garbage read as an empty probe.
#   * test_writing_into_a_missing_directory_fails -- the error is `NOT_FOUND` and nothing is made. Catches a write that makes the
#     directory of the state it does not own.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import encode_proto

from runtime_paths import test_tmpdir

from hostkeeper_proto.agent_maintenance import MaintenanceProbe, MaintenanceProbeStep
from hostkeeper_steps._sys import IoError, join, list_names, write_atomic
from hostkeeper_steps.fakes import scratch as make_scratch

from hostkeeper_daemon_maintenance.probe_file import MAX_PROBE_FILE_BYTES, PROBE_FILE, read_probe, write_probe


def _dir(name: String) raises -> String:
    return make_scratch(test_tmpdir(), name)


def _probe(run_id: String) -> MaintenanceProbe:
    var steps = List[MaintenanceProbeStep]()
    steps.append(MaintenanceProbeStep("prepare", Optional[Int32](Int32(0)), "ok", False))
    steps.append(MaintenanceProbeStep("check", Optional[Int32](Int32(-1)), "stopped", True))
    steps.append(MaintenanceProbeStep("signalled", Optional[Int32](), "", False))
    return MaintenanceProbe(run_id, UInt64(1_800_000_000), steps^)


def _probe_of_size(total: Int) raises -> MaintenanceProbe:
    """A probe whose encoding is `total` bytes (a long run id; between 130 and 16000 bytes, where the id's length is a two-byte
    varint)."""
    var n = total
    var probe = MaintenanceProbe(String("a") * n, UInt64(0), List[MaintenanceProbeStep]())
    while len(encode_proto(probe)) > total:
        n -= 1
        probe = MaintenanceProbe(String("a") * n, UInt64(0), List[MaintenanceProbeStep]())
    return probe^


# Proves the file is named `maintenance-probe.pb` and its bound is 8192 bytes. Catches a name or a bound the Mac's hook would not find.
def test_the_file_has_its_name_and_its_bound() raises:
    assert_equal(PROBE_FILE, "maintenance-probe.pb")
    assert_equal(MAX_PROBE_FILE_BYTES, 8192)


# Proves a probe written is read back the same, field by field, with an exit code, a negative one, none and a cut output. Catches a
# field lost on the way.
def test_a_probe_written_is_read_back_the_same() raises:
    var dir = _dir("probe_file_round_trip")
    var path = join(dir, PROBE_FILE)
    var probe = _probe("run-1")
    write_probe(path, probe)
    var back = read_probe(path)
    assert_equal(encode_proto(back), encode_proto(probe))
    assert_equal(back.run_id, "run-1")
    assert_equal(back.probed_unix, 1_800_000_000)
    assert_equal(len(back.steps), 3)
    assert_equal(back.steps[1].exit_code.value(), -1)
    assert_true(back.steps[1].cut)
    assert_false(Bool(back.steps[2].exit_code))


# Proves a second write replaces the file (the second probe is the one read), the directory holds the file alone, and a staging file
# an earlier crash left is overwritten, not kept. Catches a write in place, which a reader could see half done, and a staging file
# left behind.
def test_writing_again_replaces_the_file_and_leaves_no_staging_file() raises:
    var dir = _dir("probe_file_replace")
    var path = join(dir, PROBE_FILE)
    write_atomic(dir, PROBE_FILE + ".tmp", "left by a crash".as_bytes())
    write_probe(path, _probe("run-1"))
    write_probe(path, _probe("run-2"))
    assert_equal(read_probe(path).run_id, "run-2")
    var names = list_names(dir)
    assert_equal(len(names), 1)
    assert_equal(names[0], PROBE_FILE)


# Proves a probe that encodes to exactly 8192 bytes is read. Catches a bound off by one.
def test_a_file_of_exactly_the_bound_is_read() raises:
    var dir = _dir("probe_file_bound")
    var path = join(dir, PROBE_FILE)
    var probe = _probe_of_size(MAX_PROBE_FILE_BYTES)
    assert_equal(len(encode_proto(probe)), MAX_PROBE_FILE_BYTES)
    write_probe(path, probe)
    assert_equal(read_probe(path).run_id, probe.run_id)


# Proves a file of 8193 bytes is refused with `8193 bytes, more than 8192`, whatever its content. Catches a file read whole that a
# probe never writes.
def test_a_file_over_the_bound_is_refused_with_its_size() raises:
    var dir = _dir("probe_file_over")
    var path = join(dir, PROBE_FILE)
    write_probe(path, _probe_of_size(MAX_PROBE_FILE_BYTES + 1))
    var kind = -1
    var message = String()
    try:
        _ = read_probe(path)
    except e:
        kind = e.kind
        message = e.message.copy()
    assert_equal(kind, IoError.OTHER)
    assert_equal(message, "8193 bytes, more than 8192")


# Proves the error of a missing file is `NOT_FOUND`. Catches a missing file read as an empty probe.
def test_a_missing_file_is_not_found() raises:
    var dir = _dir("probe_file_missing")
    var kind = -1
    try:
        _ = read_probe(join(dir, PROBE_FILE))
    except e:
        kind = e.kind
    assert_equal(kind, IoError.NOT_FOUND)


# Proves bytes that are no message give an `OTHER` error that is not the size text. Catches garbage read as an empty probe.
def test_a_file_that_does_not_decode_is_refused() raises:
    var dir = _dir("probe_file_garbage")
    var garbage = List[UInt8]()
    for _ in range(40):
        garbage.append(UInt8(0xFF))
    write_atomic(dir, PROBE_FILE, garbage)
    var kind = -1
    var message = String()
    try:
        _ = read_probe(join(dir, PROBE_FILE))
    except e:
        kind = e.kind
        message = e.message.copy()
    assert_equal(kind, IoError.OTHER)
    assert_true(message.byte_length() > 0)
    assert_false("more than" in message)


# Proves a write into a directory that is not there fails with `NOT_FOUND` and makes nothing. Catches a write that makes the directory
# of a state it does not own.
def test_writing_into_a_missing_directory_fails() raises:
    var dir = _dir("probe_file_nodir")
    var path = join(join(dir, "absent"), PROBE_FILE)
    var kind = -1
    try:
        write_probe(path, _probe("run-1"))
    except e:
        kind = e.kind
    assert_equal(kind, IoError.NOT_FOUND)
    assert_equal(len(list_names(dir)), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
