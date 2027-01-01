# =============================================================================
# test_xcode_get.mojo -- `GET /v1/xcode/<sha256>`: what a host is served and refused, and the ranges it may ask for (xcode_get.mojo)
# =============================================================================
#
# Ports `a_host_is_served_the_whole_archive`, `a_range_is_answered_with_exactly_those_bytes`, `an_open_range_resumes_a_broken_copy`,
# `a_suffix_range_is_the_last_bytes`, `a_range_past_the_end_is_unsatisfiable`, `an_empty_archive_has_no_satisfiable_range`,
# `a_range_that_is_not_understood_is_ignored`, `an_if_range_that_is_not_the_tag_makes_the_range_ignored`,
# `a_method_other_than_get_is_refused`, `a_caller_that_is_no_host_is_forbidden`, `a_denied_host_is_refused`,
# `a_host_of_a_group_that_keeps_no_xcode_is_forbidden`, `an_unknown_or_malformed_name_is_a_404`,
# `a_record_that_cannot_be_read_is_a_server_error`, `a_file_that_cannot_be_opened_is_answered_by_why` and
# `a_file_that_ends_early_ends_the_body_with_an_error` of crates/hostkeeper-coordinator/src/xcode_get_tests.rs.
#
# Not ported: `the_body_holds_the_connection_until_it_ends` (`ConnectionWaits` is an HTTP/2 transport concern: step H11's),
# `the_range_grammar_takes_one_decimal_range`, `a_range_is_resolved_against_the_size_at_its_edges` and
# `headers_with_no_understood_range_ask_for_the_whole_file` (the grammar is komira's `FileBody`'s, whose own tests hold it; the
# behaviour at its edges is asserted through the route in `a_range_that_is_not_understood_is_ignored` and the 416 tests). The log lines
# of the Rust tests are not read (the logger has no capture here); the answers are.
# Differences: the host is the `Admission` the transport resolved, given as an argument; a body is read from the `FileBody` of the answer.
#
# New: `test_a_range_read_of_a_stored_archive` (the step's required test: `Range bytes=a-b` through the route and `FileBody`: 206, the
# `Content-Range` and exactly those bytes).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from http_core.codec.types import HttpMethod, HttpRequest
from hostkeeper_wire import HostId, Identity, RoleName

from hostkeeper_coordinator_enrollment.identity import Admission
from hostkeeper_coordinator_groups.testing import FakeEnrolled
from hostkeeper_coordinator_xcode.testing_xcode import bytes_of
from hostkeeper_coordinator_xcode.testing_service import Farm, FarmXcode, stored
from hostkeeper_coordinator_xcode.testing_store import Scratch, make_dir, remove_file, write_text, faulty_over, FaultyFs
from hostkeeper_coordinator_xcode.xcode_fs import RealFs, join
from hostkeeper_coordinator_xcode.xcode_get import XcodeServed, xcode_get
from hostkeeper_coordinator_xcode.xcode_known import MemoryReleases, NoXcodeStore
from hostkeeper_coordinator_xcode.xcode_state import Xcode
from hostkeeper_coordinator_xcode.xcode_store import Archive, PREFIX, XcodeStore

def pairs(name: String, value: String) -> List[Tuple[String, String]]:
    """The one header `name: value`."""
    var out = List[Tuple[String, String]]()
    out.append((name.copy(), value.copy()))
    return out^


def pairs2(a: String, x: String, b: String, y: String) -> List[Tuple[String, String]]:
    """The two headers `a: x` and `b: y`."""
    var out = pairs(a, x)
    out.append((b.copy(), y.copy()))
    return out^


comptime SIZE = 150_000
"""The size of the archive: more than two chunks of the body."""


def pattern(size: Int) -> List[UInt8]:
    """`size` bytes, each of them its position modulo 251."""
    var out = List[UInt8](capacity=size)
    for n in range(size):
        out.append(UInt8(n % 251))
    return out^


struct Set(Movable):
    """A farm whose group `keeps` keeps one Xcode and whose group `drops` keeps none, with the enrolled hosts `m1` (in `keeps`),
    `m2` (in `drops`) and `m3` (in none), and a store holding one archive."""

    var farm: Farm
    var archive: Archive
    var bytes: List[UInt8]

    def __init__(out self) raises:
        self.farm = Farm(1 << 30)
        self.farm.world.enrolled.enroll("m1", "mac", "keeps")
        self.farm.world.enrolled.enroll("m2", "mac", "drops")
        self.farm.world.enrolled.enroll("m3", "mac", "")
        self.farm.group_keeping("keeps", 1)
        self.farm.group_keeping("drops", 0)
        self.bytes = pattern(SIZE)
        self.archive = stored(self.farm.xcode.store.value(), "27.2", "27B52", self.bytes)

    def path(self) -> String:
        return String(PREFIX) + self.archive.sha256

    def ask(mut self, who: Admission, method: HttpMethod, path: String, headers: List[Tuple[String, String]]) raises -> XcodeServed:
        var req = HttpRequest(method, path)
        for i in range(len(headers)):
            req.headers[headers[i][0].copy()] = headers[i][1].copy()
        return xcode_get(self.farm.world.rig.c.core, self.farm.world.enrolled, self.farm.xcode, who, req)

    def get(mut self, headers: List[Tuple[String, String]] = List[Tuple[String, String]]()) raises -> Got:
        """`GET` of the archive with `headers`, from the host `m1`."""
        return Got(self.ask(host("m1"), HttpMethod.get(), self.path(), headers))

    def ranged(mut self, range: String) raises -> Got:
        """`GET` of the archive with the `Range` header `range`."""
        return self.get(pairs("range", range))


struct Got(Movable):
    """An answer and the bytes its `FileBody` gives."""

    var status: Int
    var headers: Dict[String, String]
    var body: List[UInt8]
    var failed: Bool
    var had_body: Bool

    def __init__(out self, var served: XcodeServed):
        self.status = Int(served.response.status)
        self.headers = served.response.headers.copy()
        self.body = served.response.body.copy()
        self.failed = False
        self.had_body = Bool(served.body)
        if served.body:
            var file = served.body.take()
            try:
                while file.remaining() > 0:
                    self.body.extend(file._read_next())
            except:
                self.failed = True

    def header(self, name: String) -> String:
        var found = self.headers.get(name)
        return found.value().copy() if found else String()

    def has(self, name: String) -> Bool:
        return Bool(self.headers.get(name))


def host(name: String) raises -> Admission:
    """The admission of the approved host `name`, as an updater's certificate names it."""
    return Admission(
        Admission.ADMITTED, Optional[Identity](Identity(HostId.parse(name), RoleName.parse("mac"))), False
    )


def text(bytes: List[UInt8]) -> String:
    return String(unsafe_from_utf8=bytes)


def _slice(bytes: List[UInt8], first: Int, end: Int) -> List[UInt8]:
    var out = List[UInt8](capacity=end - first)
    for i in range(first, end):
        out.append(bytes[i])
    return out^


def _same(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _json(code: String) -> String:
    return '{"error":"' + code + '"}'


# Proves: a host of a group that keeps Xcode is answered the whole archive: 200, the exact bytes, `Content-Length` of the file,
# `Accept-Ranges: bytes`, `ETag` the quoted SHA-256 and `Content-Type: application/octet-stream`, and no `Content-Range`.
# Catches: a body that is cut at a chunk, a missing length or validator, an archive served under the wrong type.
def test_a_host_is_served_the_whole_archive() raises:
    var set = Set()
    var got = set.get()
    assert_equal(got.status, 200)
    assert_true(_same(got.body, set.bytes))
    assert_equal(got.header("content-length"), String(SIZE))
    assert_equal(got.header("accept-ranges"), "bytes")
    assert_equal(got.header("etag"), '"' + set.archive.sha256 + '"')
    assert_equal(got.header("content-type"), "application/octet-stream")
    assert_false(got.has("content-range"))


# Proves: a range is answered with exactly those bytes: 206, `Content-Range: bytes <first>-<last>/150000`, the length of the part, the
# tag and the bytes of the archive at those positions, for the first byte, the last byte, a part across the edge of a chunk and a
# last that is past the end (which is the end).
# Catches: a part that starts or ends a byte off, a chunk edge that loses or repeats a byte, and a missing `Content-Range`.
def test_a_range_is_answered_with_exactly_those_bytes() raises:
    var set = Set()
    var cases = List[Tuple[Int, Int]]()
    cases.append((0, 0))
    cases.append((1000, 1999))
    cases.append((65_000, 66_999))
    cases.append((1, 140_000))
    cases.append((SIZE - 1, SIZE - 1))
    cases.append((149_000, SIZE - 1))
    for i in range(len(cases)):
        var first = cases[i][0]
        var last = cases[i][1]
        var got = set.ranged("bytes=" + String(first) + "-" + String(last))
        var what = String(first) + "-" + String(last)
        assert_equal(got.status, 206, what)
        assert_equal(got.header("content-range"), "bytes " + what + "/" + String(SIZE))
        assert_equal(got.header("content-length"), String(last - first + 1), what)
        assert_equal(got.header("accept-ranges"), "bytes", what)
        assert_equal(got.header("etag"), '"' + set.archive.sha256 + '"', what)
        assert_true(_same(got.body, _slice(set.bytes, first, last + 1)), what)
    var past = set.ranged("bytes=149000-999999999")
    assert_equal(past.status, 206)
    assert_equal(past.header("content-range"), "bytes 149000-149999/150000")
    assert_true(_same(past.body, _slice(set.bytes, 149_000, SIZE)))


# Proves: a copy that broke after 90 000 bytes is resumed with `Range: bytes=90000-`: 206, the tail, `Content-Range: bytes
# 90000-149999/150000`, and the broken part joined to the tail is the whole archive, whose SHA-256 is its name.
# Catches: a resume that repeats or skips a byte, a copy that no longer matches its digest.
def test_an_open_range_resumes_a_broken_copy() raises:
    var set = Set()
    var tail = set.ranged("bytes=90000-")
    assert_equal(tail.status, 206)
    assert_equal(tail.header("content-range"), "bytes 90000-149999/150000")
    assert_equal(tail.header("content-length"), "60000")
    var joined = _slice(set.bytes, 0, 90_000)
    joined.extend(tail.body.copy())
    assert_true(_same(joined, set.bytes))
    assert_true(_same(tail.body, _slice(set.bytes, 90_000, SIZE)))


# Proves: a suffix range is the last bytes: `bytes=-1000` is 206 with the last 1000 bytes, `bytes=-1` the last byte, and a suffix longer
# than the file is the whole file as a 206 from byte 0.
# Catches: a suffix taken as a start, and one that runs before the first byte.
def test_a_suffix_range_is_the_last_bytes() raises:
    var set = Set()
    var last = set.ranged("bytes=-1000")
    assert_equal(last.status, 206)
    assert_equal(last.header("content-range"), "bytes 149000-149999/150000")
    assert_true(_same(last.body, _slice(set.bytes, 149_000, SIZE)))
    var one = set.ranged("bytes=-1")
    assert_equal(one.header("content-range"), "bytes 149999-149999/150000")
    assert_true(_same(one.body, _slice(set.bytes, SIZE - 1, SIZE)))
    var more = set.ranged("bytes=-200000")
    assert_equal(more.status, 206)
    assert_equal(more.header("content-range"), "bytes 0-149999/150000")
    assert_true(_same(more.body, set.bytes))


# Proves: a range that starts at or past the end, and a suffix of no bytes, are 416 with `Content-Range: bytes */150000`, a
# `Content-Length` of 0 and no body; the last byte is still a 206.
# Catches: a range past the end that is answered with the whole file or with a part that is no part.
def test_a_range_past_the_end_is_unsatisfiable() raises:
    var set = Set()
    var ranges = List[String]()
    ranges.append("bytes=150000-")
    ranges.append("bytes=150000-150010")
    ranges.append("bytes=200000-300000")
    ranges.append("bytes=-0")
    for i in range(len(ranges)):
        var got = set.ranged(ranges[i])
        assert_equal(got.status, 416, ranges[i])
        assert_equal(got.header("content-range"), "bytes */150000", ranges[i])
        assert_equal(got.header("content-length"), "0", ranges[i])
        assert_equal(len(got.body), 0, ranges[i])
        assert_false(got.had_body, ranges[i])
    var last = set.ranged("bytes=149999-")
    assert_equal(last.status, 206)
    assert_true(_same(last.body, _slice(set.bytes, SIZE - 1, SIZE)))


# Proves: an archive of no bytes is 200 with `Content-Length` 0 and no body when the whole is asked, and 416 with `Content-Range: bytes
# */0` for every kind of range.
# Catches: an empty file whose size makes the range arithmetic underflow.
def test_an_empty_archive_has_no_satisfiable_range() raises:
    var set = Set()
    var empty = stored(set.farm.xcode.store.value(), "27.1", "27B1", List[UInt8]())
    var path = String(PREFIX) + empty.sha256
    var none = List[Tuple[String, String]]()
    var whole = Got(set.ask(host("m1"), HttpMethod.get(), path, none))
    assert_equal(whole.status, 200)
    assert_equal(whole.header("content-length"), "0")
    assert_equal(len(whole.body), 0)
    var ranges = List[String]()
    ranges.append("bytes=0-")
    ranges.append("bytes=0-0")
    ranges.append("bytes=-1")
    for i in range(len(ranges)):
        var got = Got(set.ask(host("m1"), HttpMethod.get(), path, pairs("range", ranges[i])))
        assert_equal(got.status, 416, ranges[i])
        assert_equal(got.header("content-range"), "bytes */0", ranges[i])
        assert_equal(len(got.body), 0, ranges[i])


# Proves: a `Range` the route does not understand is ignored and the whole file is answered 200 without a `Content-Range`: several
# ranges, a unit other than `bytes`, a first position past the last, text that is no range, a space, a sign, a number that does not
# fit, a missing `bytes=`, and two `Range` lines (which reach the handler joined).
# Catches: a malformed or unsupported range answered with a part, or refused instead of ignored.
def test_a_range_that_is_not_understood_is_ignored() raises:
    var set = Set()
    var ignored = List[String]()
    for one in [
        "bytes=0-1,5-9", "items=0-5", "bytes=9-3", "bytes=abc", "bytes=1-2-3", "bytes= 1-2", "bytes=1 -2", "bytes=+1-2",
        "bytes=-", "bytes=", "bytes", "0-5", "", "bytes=0-99999999999999999999999", "bytes=99999999999999999999999-",
        "bytes=0-1, bytes=5-9",
    ]:
        ignored.append(String(one))
    for i in range(len(ignored)):
        var got = set.ranged(ignored[i])
        assert_equal(got.status, 200, ignored[i])
        assert_false(got.has("content-range"), ignored[i])
        assert_true(_same(got.body, set.bytes), ignored[i])


# Proves: a `Range` with an `If-Range` equal to the `ETag` is answered as a range (206), and one with an `If-Range` that is another
# tag, a weak tag, an unquoted digest or a date is ignored: the whole file, 200.
# Catches: a resume of a file that is no longer the one the client started, joined without notice.
def test_an_if_range_that_is_not_the_tag_makes_the_range_ignored() raises:
    var set = Set()
    var etag = '"' + set.archive.sha256 + '"'
    var got = set.get(pairs2("range", "bytes=10-19", "if-range", etag))
    assert_equal(got.status, 206)
    assert_equal(got.header("content-range"), "bytes 10-19/150000")
    assert_true(_same(got.body, _slice(set.bytes, 10, 20)))

    var tags = List[String]()
    tags.append('"' + String("0") * 64 + '"')
    tags.append("W/" + etag)
    tags.append(set.archive.sha256.copy())
    tags.append("Wed, 21 Oct 2026 07:28:00 GMT")
    for i in range(len(tags)):
        var again = set.get(pairs2("range", "bytes=10-19", "if-range", tags[i]))
        assert_equal(again.status, 200, tags[i])
        assert_false(again.has("content-range"), tags[i])
        assert_true(_same(again.body, set.bytes), tags[i])


# Proves: a method other than `GET` is 405 `method_not_allowed` with the exact body, from a host that may read, and nothing is served.
# Catches: an archive read, or a body left half answered, by a `HEAD`, `POST`, `PUT` or `DELETE`.
def test_a_method_other_than_get_is_refused() raises:
    var set = Set()
    var methods = List[HttpMethod]()
    methods.append(HttpMethod.post())
    methods.append(HttpMethod.head())
    methods.append(HttpMethod.put())
    methods.append(HttpMethod.delete())
    for i in range(len(methods)):
        var got = Got(set.ask(host("m1"), methods[i], set.path(), List[Tuple[String, String]]()))
        assert_equal(got.status, 405)
        assert_equal(text(got.body), _json("method_not_allowed"))
        assert_false(got.has("etag"))


# Proves: a request with no certificate, and one whose certificate names no host, is 403 `forbidden` with the exact body, and no byte of
# the archive is in the answer.
# Catches: the store read by a caller that is no host.
def test_a_caller_that_is_no_host_is_forbidden() raises:
    var set = Set()
    var nobody = List[Admission]()
    nobody.append(Admission.unknown())
    nobody.append(Admission(Admission.ADMITTED, Optional[Identity](), False))
    for i in range(len(nobody)):
        var got = Got(set.ask(nobody[i], HttpMethod.get(), set.path(), List[Tuple[String, String]]()))
        assert_equal(got.status, 403)
        assert_equal(text(got.body), _json("forbidden"))
        assert_false(got.has("etag"))


# Proves: a host an operator denied is 403 `denied` while it retires and once it retired, whether or not the admission names it.
# Catches: a denied host that keeps downloading Xcode.
def test_a_denied_host_is_refused() raises:
    var set = Set()
    var denied = List[Admission]()
    denied.append(Admission(Admission.DENIED, Optional[Identity](Identity(HostId.parse("m1"), RoleName.parse("mac"))), True))
    denied.append(Admission(Admission.DENIED, Optional[Identity](Identity(HostId.parse("m1"), RoleName.parse("mac"))), False))
    denied.append(Admission(Admission.DENIED, Optional[Identity](), False))
    for i in range(len(denied)):
        var got = Got(set.ask(denied[i], HttpMethod.get(), set.path(), List[Tuple[String, String]]()))
        assert_equal(got.status, 403)
        assert_equal(text(got.body), _json("denied"))


# Proves: a host of a group whose `xcode_keep` is 0, and a host in no group, are each 403 `forbidden` with the exact body, and the
# archive is not served to either, with or without a range.
# Catches: the store read by a Mac of a group that keeps no Xcode.
def test_a_host_of_a_group_that_keeps_no_xcode_is_forbidden() raises:
    var set = Set()
    var names = List[String]()
    names.append("m2")
    names.append("m3")
    for i in range(len(names)):
        for j in range(2):
            var headers = List[Tuple[String, String]]()
            if j == 1:
                headers.append(("range", "bytes=0-9"))
            var got = Got(set.ask(host(names[i]), HttpMethod.get(), set.path(), headers))
            assert_equal(got.status, 403, names[i])
            assert_equal(text(got.body), _json("forbidden"), names[i])
            assert_false(got.has("etag"), names[i])


# Proves: a sha256 the store does not hold, one whose archive was removed, and paths that are no sha256 (upper case, 63 or 65
# characters, a further segment, a trailing slash, no name, `..`, an escape) are each 404 `not_found` with the exact body.
# Catches: a path that reaches another file of the store directory, or a missing archive that is answered as a server failure.
def test_an_unknown_or_malformed_name_is_a_404() raises:
    var set = Set()
    var sha = set.archive.sha256.copy()
    var paths = List[String]()
    paths.append(String(PREFIX) + String("b") * 64)
    paths.append(String(PREFIX) + sha.upper())
    paths.append(String(PREFIX) + String(sha[byte=:63]))
    paths.append(String(PREFIX) + sha + "0")
    paths.append(String(PREFIX) + sha + "/extra")
    paths.append(String(PREFIX) + sha + "/")
    paths.append(String(PREFIX) + sha + ".xip")
    paths.append(String(PREFIX) + sha + ".json")
    paths.append(String(PREFIX))
    paths.append(String(PREFIX) + "..%2f" + sha)
    paths.append(String(PREFIX) + "../" + sha)
    paths.append("/v1/xcode")
    for i in range(len(paths)):
        var got = Got(set.ask(host("m1"), HttpMethod.get(), paths[i], List[Tuple[String, String]]()))
        assert_equal(got.status, 404, paths[i])
        assert_equal(text(got.body), _json("not_found"), paths[i])
    var held = set.farm.xcode.store.value().archive(sha).value().copy()
    _ = set.farm.xcode.store.value().changing()
    set.farm.xcode.store.value().remove(held)
    set.farm.xcode.store.value().done_changing()
    var gone = set.get()
    assert_equal(gone.status, 404)
    assert_equal(text(gone.body), _json("not_found"))


# Proves: a record of the store that cannot be read is 500 `store_failed` with the exact body, and the same host is still served the
# archive whose record is whole.
# Catches: a damaged record answered as a missing archive, or taking the other archives down.
def test_a_record_that_cannot_be_read_is_a_server_error() raises:
    var set = Set()
    var broken = String("a") * 64
    write_text(join(set.farm.dir, broken + ".json"), "not json")
    var got = Got(set.ask(host("m1"), HttpMethod.get(), String(PREFIX) + broken, List[Tuple[String, String]]()))
    assert_equal(got.status, 500)
    assert_equal(text(got.body), _json("store_failed"))
    assert_equal(set.get().status, 200)


# Proves: an archive whose file is gone when it is opened is 404, and one whose file cannot be examined for another reason is 500
# `store_failed`; a route of a coordinator without a store is 404.
# Catches: a file that vanished between the record check and the open answered as a failure of the host, or a failed open left
# unanswered.
def test_a_file_that_cannot_be_opened_is_answered_by_why() raises:
    var set = Set()
    remove_file(set.farm.xcode.store.value().archive_path(set.archive.sha256))
    var gone = set.get()
    assert_equal(gone.status, 404)
    assert_equal(text(gone.body), _json("not_found"))

    var dir = Scratch().at("xcode-open")
    make_dir(dir)
    var faulty = faulty_over(dir, set.farm.xcode.store.value().clock)
    var built = stored(faulty, "27.2", "27B52", bytes_of("hello"))
    faulty.fs.stat_fails_for = faulty.archive_path(built.sha256)
    var xcode = Xcode[MemoryReleases, NoXcodeStore, FaultyFs](MemoryReleases(), NoXcodeStore()).with_store(faulty^)
    var req = HttpRequest(HttpMethod.get(), String(PREFIX) + built.sha256)
    var failed = Got(xcode_get(set.farm.world.rig.c.core, set.farm.world.enrolled, xcode, host("m1"), req))
    assert_equal(failed.status, 500)
    assert_equal(text(failed.body), _json("store_failed"))

    var bare = Xcode[MemoryReleases, NoXcodeStore, RealFs](MemoryReleases(), NoXcodeStore())
    var none = Got(xcode_get(set.farm.world.rig.c.core, set.farm.world.enrolled, bare, host("m1"), req))
    assert_equal(none.status, 404)
    var post = HttpRequest(HttpMethod.post(), String(PREFIX) + built.sha256)
    assert_equal(Got(xcode_get(set.farm.world.rig.c.core, set.farm.world.enrolled, bare, host("m1"), post)).status, 405)


struct Faulty(Movable):
    """A store over `FaultyFs` holding one archive (`hello`), read by the host `m1` of a `Set`'s farm."""

    var xcode: Xcode[MemoryReleases, NoXcodeStore, FaultyFs]
    var built: Archive

    def __init__(out self, set: Set, name: String) raises:
        var dir = Scratch().at(name)
        make_dir(dir)
        var faulty = faulty_over(dir, set.farm.xcode.store.value().clock)
        self.built = stored(faulty, "27.2", "27B52", bytes_of("hello"))
        self.xcode = Xcode[MemoryReleases, NoXcodeStore, FaultyFs](MemoryReleases(), NoXcodeStore()).with_store(faulty^)

    def archive_path(mut self) -> String:
        var sha256 = self.built.sha256.copy()
        return self.xcode.store.value().archive_path(sha256)

    def get(mut self, mut set: Set) raises -> Got:
        var req = HttpRequest(HttpMethod.get(), String(PREFIX) + self.built.sha256)
        return Got(xcode_get(set.farm.world.rig.c.core, set.farm.world.enrolled, self.xcode, host("m1"), req))


# Proves: an archive that is there when the store's record is checked and gone when it is opened is 404 `not_found`, not a failure of
# the store.
# Catches: a file removed between the check and the open (a removal while the host reads) answered as a failure of the disk.
def test_an_archive_removed_between_the_check_and_the_open_is_a_404() raises:
    var set = Set()
    var faulty = Faulty(set, "xcode-vanishes")
    var path = faulty.archive_path()
    faulty.xcode.store.value().fs.stat_fails_for = path
    faulty.xcode.store.value().fs.stat_ok_first = 1
    faulty.xcode.store.value().fs.stat_fails_not_found = True
    var got = faulty.get(set)
    assert_equal(got.status, 404)
    assert_equal(text(got.body), _json("not_found"))
    assert_false(got.had_body)


# Proves: an archive that is there when the store's record is checked and cannot be examined when it is opened is 500 `store_failed`
# with the exact body, and no body follows.
# Catches: a file that cannot be examined answered as an archive, or as a missing one.
def test_an_archive_that_cannot_be_examined_when_opened_is_a_server_error() raises:
    var set = Set()
    var faulty = Faulty(set, "xcode-unexamined")
    var path = faulty.archive_path()
    faulty.xcode.store.value().fs.stat_fails_for = path
    faulty.xcode.store.value().fs.stat_ok_first = 1
    var got = faulty.get(set)
    assert_equal(got.status, 500)
    assert_equal(text(got.body), _json("store_failed"))
    assert_false(got.had_body)


# Proves: an archive whose file the store finds and the host's reader cannot open (it is not on the disk) is 500 `store_failed` with
# the exact body, and no body follows.
# Catches: an open that fails after the route said the archive is held and is left unanswered, or answered with an empty body.
def test_an_archive_that_cannot_be_opened_for_reading_is_a_server_error() raises:
    var set = Set()
    var faulty = Faulty(set, "xcode-unopened")
    var path = faulty.archive_path()
    faulty.xcode.store.value().fs.stat_answers_for = path
    remove_file(path)
    var got = faulty.get(set)
    assert_equal(got.status, 500)
    assert_equal(text(got.body), _json("store_failed"))
    assert_false(got.had_body)


# Proves: a file that ends before the length the route gave (it was cut after it was opened) ends the body with an error after the bytes
# that were there.
# Catches: a short file answered as a complete archive, which a Mac would install as it is.
def test_a_file_that_ends_early_ends_the_body_with_an_error() raises:
    var set = Set()
    var path = set.farm.xcode.store.value().archive_path(set.archive.sha256)
    var served = set.ask(host("m1"), HttpMethod.get(), set.path(), List[Tuple[String, String]]())
    assert_equal(Int(served.response.status), 200)
    write_text(path, text(_slice(set.bytes, 0, 100_000)))
    var file = served.body.take()
    var got = List[UInt8]()
    var failed = False
    try:
        while file.remaining() > 0:
            got.extend(file._read_next())
    except:
        failed = True
    assert_true(failed, "the body ended as complete")
    assert_equal(len(got), 100_000)



# Proves: the step's required behaviour: a stored archive read back with `Range: bytes=a-b` through the route and `FileBody` is 206,
# with `Content-Range: bytes a-b/size` and exactly those bytes; the whole body of the head's `Content-Length` is the part.
# Catches: a range through the route that reads from the start of the file, or answers the bytes of another offset.
def test_a_range_read_of_a_stored_archive() raises:
    var set = Set()
    var got = set.ranged("bytes=70000-70099")
    assert_equal(got.status, 206)
    assert_equal(got.header("content-range"), "bytes 70000-70099/150000")
    assert_equal(len(got.body), 100)
    assert_true(_same(got.body, _slice(set.bytes, 70_000, 70_100)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
