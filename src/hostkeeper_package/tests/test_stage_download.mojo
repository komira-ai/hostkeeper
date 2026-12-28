# =============================================================================
# test_stage_download.mojo -- the one download loop that fills a staging file: counted and hashed as the bytes arrive, a
# cap, a deadline, a network that fails and a disk that fails.
# =============================================================================
#
# The port of the download half of crates/hostkeeper-package/src/stage_tests.rs, with the same names:
# a_download_holds_the_bytes_their_digest_and_their_count, the_cap_stops_the_transfer_at_the_header_or_the_first_byte_over,
# a_write_that_fails_stops_the_transfer_with_its_error,
# the_deadline_is_checked_on_every_chunk_and_at_the_end, a_network_error_or_an_unexplained_stop_is_a_fault and
# the_first_reason_to_stop_is_kept. The files and the directory are test_stage_files.mojo.
#
# A Rust closure that serves a URL (`Serve`) is a value of `hostkeeper_package.fakes.Serve`: the well-behaved adapter
# (`Serve.bytes`) or a script of what the adapter does to the sink (`Serve.script`), whose record (`Call.given`,
# `Call.accepted`) a test reads where Rust reads a `Cell`. The clock is the manual `FakeClock` of hostkeeper_steps (it starts
# at 1000 seconds), and a stamp of it is `stamp_at`.
#
# New in the Mojo port: a transfer of exactly the cap, the request the job gives the fetcher (its credential and origin),
# a staging directory that is missing, a quota that is not a full disk, and the multi-chunk hash.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_package.fakes import (
    ENOSPC,
    EACCES,
    EDQUOT,
    EROFS,
    Act,
    FailingWriter,
    FakeFetcher,
    Serve,
    bytes_of,
    sha256_hex,
    stamp_at,
)
from hostkeeper_package.ports import Got, NetError, Request, Url
from hostkeeper_package.stage import (
    CONNECT_TIMEOUT_SECS,
    PREFIX,
    Fault,
    Job,
    PlainWriter,
    StageWriter,
    download,
    is_full,
)
from hostkeeper_package._sys import IoError, join, list_names, read_text
from hostkeeper_steps.fakes import FakeClock, scratch

comptime URL = "https://releases.example/svc/svc-1.tar.zst"


def _job(fetcher: FakeFetcher, clock: FakeClock, dir: String, request: Request) -> Job[FakeFetcher, FakeClock]:
    """A job for `request` into `dir`, with 10 bytes and a deadline 100 s from the clock's now."""
    return Job(fetcher.copy(), clock.copy(), dir, request.copy(), UInt64(10), stamp_at(clock, clock.mono_secs() + 100))


def _plain_job(fetcher: FakeFetcher, clock: FakeClock, dir: String) -> Job[FakeFetcher, FakeClock]:
    return _job(fetcher, clock, dir, Request.plain(Url.new(URL)))


def _staging_files(dir: String) raises -> List[String]:
    """The names in `dir` that a staging file has."""
    var out = List[String]()
    var names = list_names(dir)
    for i in range(len(names)):
        if names[i].startswith(PREFIX):
            out.append(names[i].copy())
    return out^


def _fault_raw[W: StageWriter](dir: String, fetcher: FakeFetcher, clock: FakeClock, writer: W) raises -> Fault:
    """The fault `download` ends with. Raises when it downloads."""
    try:
        _ = download(_plain_job(fetcher, clock, dir), writer.copy())
    except e:
        return e.copy()
    raise Error("taken: the download of " + URL + " did not fault")


def _fault_of[W: StageWriter](dir: String, fetcher: FakeFetcher, clock: FakeClock, writer: W) raises -> Fault:
    """The fault `download` ends with; no staging file may be left."""
    var fault = _fault_raw(dir, fetcher, clock, writer)
    assert_equal(len(_staging_files(dir)), 0, "a staging file is left")
    return fault^


def _fetcher(clock: FakeClock, var serve: Serve) -> FakeFetcher:
    var fetcher = FakeFetcher(clock.copy())
    fetcher.route(URL, serve^)
    return fetcher^


# Proves the bytes the fetcher gives are in the staging file, and its SHA-256 and size are theirs, the fetcher was asked
# once, with the connect time and a deadline 100 seconds on, and the file is gone when the download is destroyed. Catches a
# download whose file or digest is wrong.
def test_a_download_holds_the_bytes_their_digest_and_their_count() raises:
    var dir = scratch(test_tmpdir(), "stage_download")
    var clock = FakeClock()
    var fetcher = _fetcher(clock, Serve.bytes(bytes_of("ten bytes!"), True, 4))
    var got = download(_plain_job(fetcher, clock, dir), PlainWriter())
    assert_equal(got.sha256, sha256_hex(bytes_of("ten bytes!")))
    assert_equal(got.size, UInt64(10))
    assert_equal(read_text(got.file.path()), "ten bytes!")
    var calls = fetcher.calls()
    assert_equal(len(calls), 1)
    assert_equal(calls[0].url, URL)
    assert_equal(calls[0].limit.connect_timeout_secs, CONNECT_TIMEOUT_SECS)
    assert_equal(CONNECT_TIMEOUT_SECS, UInt64(30))
    assert_true(calls[0].limit.deadline == stamp_at(clock, 1100))
    assert_equal(calls[0].given, UInt64(10))
    _ = got^
    assert_equal(len(_staging_files(dir)), 0)


# Proves the SHA-256 of a body that came in many chunks is the SHA-256 of the whole, and a transfer of exactly the cap is
# accepted. Catches a digest of the last chunk only and a cap that is off by one.
def test_a_transfer_of_exactly_the_cap_is_accepted_and_hashed_whole() raises:
    var dir = scratch(test_tmpdir(), "stage_exact")
    var clock = FakeClock()
    var body = bytes_of("0123456789")
    var fetcher = _fetcher(clock, Serve.bytes(body.copy(), True, 3))
    var got = download(_plain_job(fetcher, clock, dir), PlainWriter())
    assert_equal(got.size, UInt64(10))
    assert_equal(got.sha256, sha256_hex(body))
    assert_equal(read_text(got.file.path()), "0123456789")
    _ = got^

    var unannounced = _fetcher(clock, Serve.bytes(body.copy(), False, 10))
    var again = download(_plain_job(unannounced, clock, dir), PlainWriter())
    assert_equal(again.size, UInt64(10))
    assert_equal(again.sha256, sha256_hex(body))


# Proves the job's request is the fetcher's: its URL, its credential, and nothing is added. Catches a download that asks
# for the URL alone and loses the credential and the origin of the store.
def test_the_request_of_the_job_is_given_to_the_fetcher() raises:
    var dir = scratch(test_tmpdir(), "stage_request")
    var clock = FakeClock()
    var fetcher = _fetcher(clock, Serve.bytes(bytes_of("abc"), True, 4))
    var request = Request(
        Url.new(URL),
        Optional[String]("Basic c2VjcmV0"),
        "https://releases.example:443",
        UInt32(3),
        True,
    )
    var got = download(_job(fetcher, clock, dir, request), PlainWriter())
    var calls = fetcher.calls()
    assert_equal(len(calls), 1)
    assert_equal(calls[0].url, URL)
    assert_equal(calls[0].authorization.value(), "Basic c2VjcmV0")
    _ = got^


# Proves an announced length over the cap stops the transfer before any byte, and so does the first chunk that passes it,
# with exactly that many bytes given. Catches a cap checked after the download, or not at all.
def test_the_cap_stops_the_transfer_at_the_header_or_the_first_byte_over() raises:
    var dir = scratch(test_tmpdir(), "stage_cap_head")
    var clock = FakeClock()
    var announced = _fetcher(clock, Serve.bytes(bytes_of("eleven byte"), True, 4))
    var fault = _fault_of(dir, announced, clock, PlainWriter())
    assert_true(fault.kind == Fault.TOO_LARGE)
    assert_equal(announced.calls()[0].given, UInt64(0))

    var body = scratch(test_tmpdir(), "stage_cap_body")
    var streamed = _fetcher(clock, Serve.bytes(bytes_of(String("7") * 30), False, 4))
    var over = _fault_of(body, streamed, clock, PlainWriter())
    assert_true(over.kind == Fault.TOO_LARGE)
    assert_equal(streamed.calls()[0].given, UInt64(12))


# Proves the first write that fails stops the transfer and is the fault, with its error; a full disk is told from the
# others, and a quota that is reached is not a full disk. Catches a write error that is ignored, or reported as something
# else.
def test_a_write_that_fails_stops_the_transfer_with_its_error() raises:
    var dir = scratch(test_tmpdir(), "stage_write")
    var clock = FakeClock()
    var fetcher = _fetcher(clock, Serve.bytes(bytes_of("abc"), True, 4))
    var fault = _fault_of(dir, fetcher, clock, FailingWriter(EACCES))
    assert_true(fault.kind == Fault.STORAGE)
    assert_equal(fault.io.errno, EACCES)
    assert_equal(fault.io.kind, IoError.PERMISSION_DENIED)
    assert_false(is_full(fault.io))
    assert_equal(fetcher.calls()[0].given, UInt64(3))

    assert_true(is_full(IoError.os(ENOSPC)))
    assert_false(is_full(IoError.os(EDQUOT)))
    assert_false(is_full(IoError.os(EROFS)))


# Proves a chunk that arrives after the deadline stops the transfer, and a transfer that ends after it is refused although
# every byte arrived. Catches the deadline read once, or from another clock.
def test_the_deadline_is_checked_on_every_chunk_and_at_the_end() raises:
    var dir = scratch(test_tmpdir(), "stage_deadline")
    var clock = FakeClock()
    var acts = List[Act]()
    acts.append(Act.begin(None))
    acts.append(Act.chunk(bytes_of("a")))
    acts.append(Act.advance(100))
    acts.append(Act.chunk(bytes_of("b")))
    var late = _fetcher(clock, Serve.script(acts^, True))
    var fault = _fault_of(dir, late, clock, PlainWriter())
    assert_true(fault.kind == Fault.DEADLINE)
    var accepted = late.calls()[0].accepted.copy()
    assert_equal(len(accepted), 3)
    assert_true(accepted[0])
    assert_true(accepted[1])
    assert_false(accepted[2])

    var after_last = List[Act]()
    after_last.append(Act.begin(Optional[UInt64](UInt64(2))))
    after_last.append(Act.chunk(bytes_of("a")))
    after_last.append(Act.chunk(bytes_of("b")))
    after_last.append(Act.advance(100))
    var ends_late = _fetcher(clock, Serve.script(after_last^, False))
    var second = _fault_of(dir, ends_late, clock, PlainWriter())
    assert_true(second.kind == Fault.DEADLINE)
    assert_equal(len(_staging_files(dir)), 0)


# Proves a network error is a fault and an adapter's claim that the sink stopped it is not believed when the sink did not:
# both are faults, of their own kinds. Catches a network error turned into success.
def test_a_network_error_or_an_unexplained_stop_is_a_fault() raises:
    var dir = scratch(test_tmpdir(), "stage_net")
    var clock = FakeClock()
    var refused = _fetcher(clock, Serve.net(NetError.connect()))
    assert_true(_fault_of(dir, refused, clock, PlainWriter()).kind == Fault.NET)
    var claims = _fetcher(clock, Serve.stopped())
    assert_true(_fault_of(dir, claims, clock, PlainWriter()).kind == Fault.UNEXPLAINED)
    var status = _fetcher(clock, Serve.status(503))
    assert_true(_fault_of(dir, status, clock, PlainWriter()).kind == Fault.NET)


# Proves an adapter that keeps calling the sink after it stopped gets `Stop` again, and the fault is the first reason (the
# cap, not the write error of a chunk sent after it). Catches a later reason replacing the first.
def test_the_first_reason_to_stop_is_kept() raises:
    var dir = scratch(test_tmpdir(), "stage_first")
    var clock = FakeClock()
    var acts = List[Act]()
    acts.append(Act.begin(Optional[UInt64](UInt64(11))))
    acts.append(Act.chunk(bytes_of("x")))
    var fetcher = _fetcher(clock, Serve.script(acts^, False))
    var fault = _fault_of(dir, fetcher, clock, FailingWriter(EACCES))
    assert_true(fault.kind == Fault.TOO_LARGE)
    var accepted = fetcher.calls()[0].accepted.copy()
    assert_equal(len(accepted), 2)
    assert_false(accepted[0])
    assert_false(accepted[1])


# Proves a staging directory that is missing is a storage fault of its own kind before any request. Catches a download that
# asks the network first and finds the disk after.
def test_a_missing_directory_is_a_storage_fault_before_any_request() raises:
    var dir = scratch(test_tmpdir(), "stage_missing")
    var clock = FakeClock()
    var fetcher = _fetcher(clock, Serve.bytes(bytes_of("abc"), True, 4))
    var fault = _fault_raw(join(dir, "absent"), fetcher, clock, PlainWriter())
    assert_true(fault.kind == Fault.STORAGE)
    assert_equal(fault.io.kind, IoError.NOT_FOUND)
    assert_equal(len(fetcher.calls()), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
