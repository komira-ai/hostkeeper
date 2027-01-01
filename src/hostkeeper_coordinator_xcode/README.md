# hostkeeper_coordinator_xcode

The coordinator's Xcode releases in Mojo: the port of the list of Xcode releases, the release the alerts wait for, the checks of
the flags that name them, the store of the archives and the routes that take an archive from the operator and serve it to a host, of the Rust crate `hostkeeper-coordinator`, step H12 of [the design page](../../docs/design/mojo-hostkeeper.md).
The Rust crate stays the one a release ships; this package is built and tested beside it. Each name is imported from the module that
defines it (`from hostkeeper_coordinator_xcode.xcode_feed import parse`).

- The releases: `xcode_version` (`XcodeVersion`: a version ordered by its numbers, `XcodeId`, `Channel`, `XcodeRelease`,
  `VersionError`), `kept_release` (`KeptRelease`: a release as the stores keep it, with its JSON, and `KeptError`).
- The list: `xcode_feed` (`parse`: the releases of the Xcode Releases site's `data.json`, `waiting`: the release the alerts wait for
  the store to hold, `waiting_message`: the alert's text, `FeedUrl`: the list's address, `FeedError`, `FeedUrlError`, `Parsed`, and
  the constants `FEED_EVERY_SECS`, `MAX_FEED_BYTES`, `FEED_WITHIN_SECS`).
- The list kept and what is held: `xcode_known` (`KnownReleases`: the list read last, replaced whole by each read that succeeds,
  `MemoryReleases`, `XcodeHeld`: the releases the store holds, `NoXcodeStore`, `KnownError`), `xcode_state` (`Xcode[K, H, F]`: the
  list's address, the list kept, what is held and the store; `release_waiting`), `xcode_rows` (`PgReleases[C]`: the list as the rows
  of `xcode_releases`, over the coordinator store's Postgres).
- The job `xcode-feed`: `xcode_read` (`read_xcode_feed`: the list read over an `Origin`, parsed and kept; `xcode_feed_job`: that read,
  then the prune and the lapse, as one tick the caller drives, and `FeedJobRan`: what the tick did, with the warning a failed read
  leaves).
- The operator's calls: `xcode_service` (`xcode_list` and `xcode_remove` of `Xcode.List` and `Xcode.Remove`, raising `XcodeRefused`
  with the number of the `XcodeRefusal`; `xcode_taken`, `subject_of`, `archive_proto`, `upload_proto`), `xcode_keep` (the keep of the
  groups, `xcode_keep_largest` and `xcode_keep_of`, the prune of the store to it, `prune_xcode_store`, and the lapse of the partial
  uploads, `lapse_xcode_uploads`).
- The routes (handlers over komira's `HttpRequest` and `HttpResponse`; the transport resolves the `Caller`, whether a client
  certificate came, and for a host's read its `Admission`): `upload_body` (`UploadBody`: the body of a request read a frame at a time,
  `StreamedBody` over komira's `RequestBodyReader`, `BodyFailed`), `xcode_upload` (what the two uploads share: `Refusal` and its
  codes, `Stop`, `Done`, the checks of the path and query, `receive`, `commit`), `xcode_put` (`xcode_put`: `PUT /v1/xcode/<sha256>`,
  whole, or a part when `Content-Range` is present), `xcode_put_range` (`content_range`, `Range`, the part of a resumed upload and
  `xcode_upload_query`: `GET .../upload`), `xcode_get` (`xcode_get`: a host's `GET /v1/xcode/<sha256>`, answered with komira's
  `FileBody`: whole, a range or a 416, and `XcodeServed`).
- The flags' values: `config_xcode` (`feed_url_text`, `feed_of`, `parse_max_bytes`, `MaxBytesError`).
- The store (`--xcode-dir`): `xcode_store` (`XcodeStore[F]`: the archives named by their SHA-256 with their records, the upload
  files, the commit and the removal, the notes of a version taken, the reservation of a version and the change lock; `Record`,
  `Archive`, `Taken`, `Held`, `StoreError`, `kept`: the archives that stay and those that go, `Digesting`: the SHA-256 of an upload,
  `sweep`, `remove_quietly`, `DEFAULT_MAX_BYTES`, `STALE_UPLOAD`), `xcode_partial` (the partial uploads of the store as functions
  over it: `upload`, `uploads`, `begin_upload`, `append_upload`, `remove_upload`, `lapse`, and the lock of one, `lock_upload` and
  `UploadLock` with its `refresh` and `release`, `LockError`, `LOCK_STALE`), `xcode_fs` (`StoreFs`: the file calls the store makes,
  `RealFs` over komira's `libc`, `FsError`, `StoreFile`, `write_whole`).
- Tests: `testing_put` (a farm with a store and the list, a body of scripted frames with a failure or a stall, the requests of an
  upload and the answers as text), `testing_service` (a coordinator of the groups' world that keeps archives in a scratch directory, the archives a test stores
  and the entry a removal makes), `testing_xcode` (builders and the reader of the list's fixture), `testing_store` (a scratch directory, the file calls a test
  makes on it, and `FaultyFs`: the real file calls with a refused write and a lock replaced between its read and its judgement).

There is no cryptographic code here: the SHA-256 of an upload is komira's `crypto`.

A list is read, and the release the alerts wait for is the newest release (never a beta) that the store holds none as new as:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_coordinator_xcode.testing_xcode import bytes_of
from hostkeeper_coordinator_xcode.xcode_feed import parse, waiting, waiting_message
from hostkeeper_coordinator_xcode.xcode_version import XcodeId, XcodeVersion

var list = bytes_of(
    '[{"version": {"number": "27.2", "build": "27B52", "release": {"release": true}}, "requires": "26.6"},'
    ' {"version": {"number": "27.3", "build": "27C1", "release": {"beta": 1}}, "requires": "26.6"}]'
)
var parsed = parse(list)
assert_equal(len(parsed.releases), 2)
var release = waiting(parsed.releases, List[XcodeId]())
assert_true(Bool(release))
assert_equal(String(release.value().id.version), "27.2")
assert_true(waiting_message(release.value()).endswith("`hk xcode add 27.2`"))
var held = List[XcodeId]()
held.append(XcodeId(XcodeVersion.parse("27.2"), "27B52"))
assert_true(not waiting(parsed.releases, held))
```

A store opens on a directory that exists, keeps an archive as two files named by its digest, and refuses a second upload of a
version while one is in progress:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from std.tempfile import mkdtemp

from hostkeeper_coordinator_xcode.xcode_fs import RealFs
from hostkeeper_coordinator_xcode.xcode_store import Digesting, XcodeStore, bytes_of

var store = XcodeStore[RealFs].open(RealFs(), mkdtemp(), 1024, 1_800_000_000)
assert_equal(len(store.archives()), 0)
assert_true(store.reserve("27.2"))
assert_false(store.reserve("27.2"))
store.release("27.2")
var digest = Digesting()
digest.feed(bytes_of("abc"))
assert_equal(digest^.finish(), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
```

The list is read from an origin and kept, the release waiting is named, and the store is asked what it holds:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_coordinator_groups.testing_repositories import FakeOrigin
from hostkeeper_coordinator_xcode.testing_xcode import bytes_of
from hostkeeper_coordinator_xcode.xcode_feed import FeedUrl
from hostkeeper_coordinator_xcode.xcode_fs import RealFs
from hostkeeper_coordinator_xcode.xcode_known import MemoryReleases, NoXcodeStore
from hostkeeper_coordinator_xcode.xcode_read import read_xcode_feed
from hostkeeper_coordinator_xcode.xcode_state import Xcode

var xcode = Xcode[MemoryReleases, NoXcodeStore, RealFs](MemoryReleases(), NoXcodeStore()).with_feed(
    Optional[FeedUrl](FeedUrl.parse("https://origin.test/data.json"))
)
var origin = FakeOrigin()
origin.serve(
    "/data.json",
    bytes_of('[{"version": {"number": "27.2", "build": "27B52", "release": {"release": true}}, "requires": "26.6"}]'),
)
assert_equal(read_xcode_feed(xcode, origin), 1)
assert_equal(String(xcode.release_waiting().value().id.build), "27B52")
```

An upload is cut off, asked how much of it is held, resumed from there, and read back in a range by a host of a group that keeps Xcode:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from http_core.codec.types import HttpMethod, HttpRequest
from hostkeeper_wire import HostId, Identity, RoleName

from hostkeeper_coordinator_enrollment.identity import Admission
from hostkeeper_coordinator_groups.text_bytes import text_of
from hostkeeper_coordinator_xcode.testing_put import (
    ARCHIVE,
    ScriptedBody,
    SIZE,
    part_body,
    part_request,
    put_farm,
    query_of,
    ranged,
    send_as_operator,
    sha_of,
)
from hostkeeper_coordinator_xcode.xcode_get import xcode_get

var farm = put_farm()
var sha = sha_of(ARCHIVE)
var cut = ScriptedBody().data(String(String(ARCHIVE)[byte=:12])).fail()
assert_equal(send_as_operator(farm, ranged(sha, "27.2", "27B52", 0, SIZE, SIZE), cut).status, 400)
var probe = ScriptedBody()
assert_equal(send_as_operator(farm, query_of(sha), probe).body, '{"received":12,"size":29,"state":"partial"}')
var rest = part_body(12, SIZE)
assert_equal(send_as_operator(farm, part_request(12, SIZE), rest).status, 201)

farm.world.enrolled.enroll("m1", "mac", "keeps")
farm.group_keeping("keeps", 1)
var host = Admission(Admission.ADMITTED, Optional[Identity](Identity(HostId.parse("m1"), RoleName.parse("mac"))), False)
var req = HttpRequest(HttpMethod.get(), "/v1/xcode/" + sha)
req.headers["range"] = "bytes=4-9"
var served = xcode_get(farm.world.rig.c.core, farm.world.enrolled, farm.xcode, host, req)
assert_equal(Int(served.response.status), 206)
assert_equal(served.response.headers["content-range"], "bytes 4-9/29")
var file = served.body.take()
assert_equal(text_of(file._read_next()), String(String(ARCHIVE)[byte=4:10]))
```

The flags' values are checked as the start checks them: an address of the list is empty or an `https://` address of a file, a limit of
bytes is a number of at least 1, and a file is written so that a reader sees the old one or the whole new one:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_coordinator_xcode.config_xcode import feed_of, feed_url_text, parse_max_bytes, MaxBytesError
from hostkeeper_coordinator_xcode.testing_store import Scratch, exists, read_text
from hostkeeper_coordinator_xcode.xcode_fs import RealFs, dir_of, join, write_whole
from hostkeeper_coordinator_xcode.xcode_store import bytes_of

assert_equal(feed_url_text(""), "")
assert_equal(feed_url_text("https://origin.test/data.json"), "https://origin.test/data.json")
assert_false(Bool(feed_of("")))
assert_false(Bool(feed_of("http://origin.test/data.json")))
var feed = feed_of("https://origin.test/data.json")
assert_equal(feed.value().base(), "https://origin.test")
assert_equal(feed.value().file(), "data.json")
assert_equal(parse_max_bytes("1024"), UInt64(1024))
var refusal = String()
try:
    _ = parse_max_bytes("0")
except e:
    refusal = e.text
assert_equal(refusal, "0 is not in 1..=18446744073709551615")

assert_equal(join("store", "a.xip"), "store/a.xip")
assert_equal(join("store/", "a.xip"), "store/a.xip")
assert_equal(dir_of("store/a.xip"), "store")
assert_equal(dir_of("a.xip"), ".")
assert_equal(dir_of("/a.xip"), "/")
var scratch = Scratch()
var fs = RealFs()
var path = join(scratch.path, "record.json")
write_whole(fs, path, bytes_of("{}"))
write_whole(fs, path, bytes_of('{"a":1}'))
assert_equal(read_text(path), '{"a":1}')
assert_false(exists(path + ".new"))
```

The checks of a request that the whole upload and the upload that resumes share: the path and query name an archive, the answers are
JSON, and a body is copied into a file of the store as it arrives, hashed, and committed once the store has been asked again what it
holds:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from http_core.codec.types import HttpMethod
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.text_bytes import text_of
from hostkeeper_coordinator_xcode.testing_put import (
    ARCHIVE,
    ROOMY,
    ScriptedBody,
    good_push,
    path_of,
    put_farm,
    puts,
    request_for,
    sha_of,
    whole,
)
from hostkeeper_coordinator_xcode.testing_xcode import id
from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_xcode.xcode_upload import (
    ALREADY_HELD,
    BAD_REQUEST,
    NOT_FOUND,
    NOT_LISTED,
    STORE_FAILED,
    TOO_LARGE,
    UNAUTHORIZED,
    Stop,
    commit,
    declared,
    digits,
    json_reply,
    listed,
    operator_of,
    receive,
    refusal_reply,
    stays,
    stop_reply,
    store_failed,
    unheld,
    wanted_of,
)
from hostkeeper_coordinator_xcode.xcode_version import XcodeId

assert_equal(Int(json_reply(202, '{"received":5}').status), 202)
assert_equal(text_of(json_reply(202, '{"received":5}').body), '{"received":5}')
assert_equal(Int(refusal_reply(NOT_FOUND).status), 404)
assert_equal(text_of(refusal_reply(NOT_FOUND).body), '{"error":"not_found"}')
assert_equal(Int(stop_reply(Stop.refused(TOO_LARGE)).status), 413)
assert_equal(text_of(stop_reply(Stop.offset(12)).body), '{"error":"offset_mismatch","received":12}')
assert_equal(store_failed("the disk is full").refusal, STORE_FAILED)
assert_equal(digits("29").value(), UInt64(29))
assert_false(Bool(digits("+29")))
assert_false(Bool(digits("")))

var farm = put_farm()
var sha = sha_of(ARCHIVE)
var operator = operator_of(caller())
assert_equal(operator.name(), "operator")
var refused = False
try:
    _ = operator_of(Caller.anonymous())
except stop:
    refused = True
    assert_equal(stop.refusal, UNAUTHORIZED)
assert_true(refused)

var req = good_push(ARCHIVE)
var asked = wanted_of(req)
var wanted_upload = asked.take()
assert_equal(wanted_upload.sha256, sha)
assert_true(wanted_upload.id == id("27.2", "27B52"))
assert_false(Bool(wanted_of(request_for(HttpMethod.put(), path_of(sha)))))
assert_false(Bool(declared(req)))
req.headers["content-length"] = "29"
assert_equal(declared(req).value(), UInt64(29))

listed(farm.xcode.known, wanted_upload.id)
var unknown = good_push(ARCHIVE)
unknown.query_string = "version=27.9&build=27Z1"
refused = False
try:
    var other_asked = wanted_of(unknown)
    var unlisted_upload = other_asked.take()
    listed(farm.xcode.known, unlisted_upload.id)
except stop:
    refused = True
    assert_equal(stop.refusal, NOT_LISTED)
assert_true(refused)
unheld(farm.xcode.store.value(), wanted_upload)
stays(farm.world.rig.c.core, farm.xcode.store.value(), List[XcodeId](), wanted_upload)

var made = farm.xcode.store.value().upload_file(sha)
var body = whole(ARCHIVE)
var hashed = receive(body, made.file, ROOMY)
made.file.sync()
assert_equal(hashed.bytes(), UInt64(29))
assert_equal(hashed^.finish(), sha)
var stored_record = commit(farm.world.rig.c.core, farm.xcode, List[XcodeId](), operator, wanted_upload, UInt64(29), made.path)
assert_equal(stored_record.sha256, sha)
assert_equal(stored_record.by, "operator")
assert_equal(len(puts(farm)), 1)

refused = False
try:
    unheld(farm.xcode.store.value(), wanted_upload)
except stop:
    refused = True
    assert_equal(stop.refusal, ALREADY_HELD)
assert_true(refused)
var long_body = whole(ARCHIVE)
var other = farm.xcode.store.value().upload_file(sha_of("x"))
refused = False
try:
    _ = receive(long_body, other.file, UInt64(5))
except stop:
    refused = True
    assert_equal(stop.refusal, TOO_LARGE)
assert_true(refused)
var broken = ScriptedBody().fail()
refused = False
try:
    _ = receive(broken, other.file, ROOMY)
except stop:
    refused = True
    assert_equal(stop.refusal, BAD_REQUEST)
assert_true(refused)
```

The upload of an archive as the route answers it, in one request, and in parts: the first part is cut off where the body stops, the
partial upload is read back, and the last part commits the archive and forgets the partial upload:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.text_bytes import text_of
from hostkeeper_coordinator_xcode.testing_put import (
    ARCHIVE,
    good_push,
    part_body,
    put_farm,
    query_of,
    sha_of,
    whole,
)
from hostkeeper_coordinator_xcode.xcode_partial import (
    UploadRecord,
    append_upload,
    begin_upload,
    lock_upload,
    upload,
    upload_path,
)
from hostkeeper_coordinator_xcode.xcode_put import xcode_put
from hostkeeper_coordinator_xcode.xcode_put_range import (
    content_range,
    forget,
    hash_file,
    locked,
    part,
    receive_part,
    xcode_upload_query,
)
from hostkeeper_coordinator_xcode.xcode_put_range import parse as parse_range
from hostkeeper_coordinator_xcode.xcode_partial import LockError
from hostkeeper_coordinator_xcode.xcode_upload import BAD_REQUEST, Done, PARTIAL_LOCKED, wanted_of
from hostkeeper_coordinator_xcode.xcode_version import XcodeId

var farm = put_farm()
var sha = sha_of(ARCHIVE)
var no_ids = List[XcodeId]()
var pushed = whole(ARCHIVE)
var response = xcode_put(farm.world.rig.c.core, farm.xcode, caller(), False, no_ids, good_push(ARCHIVE), pushed)
assert_equal(Int(response.status), 201)
assert_equal(
    text_of(response.body), '{"build":"27B52","sha256":"' + sha + '","size":29,"version":"27.2"}'
)

var first_parsed = parse_range("bytes 0-11/29")
var first_range = first_parsed.take()
assert_equal(first_range.len(), UInt64(12))
assert_equal(String(first_range), "bytes 0-11/29")
assert_false(Bool(parse_range("bytes 5-4/29")))
assert_false(Bool(parse_range("0-11/29")))
var head = good_push(ARCHIVE)
assert_false(Bool(content_range(head)))
head.headers["content-range"] = "bytes 0-11/29"
var from_header = content_range(head)
assert_true(from_header.value() == first_range)
head.headers["content-range"] = "bytes 0-40/29"
var refused = False
try:
    _ = content_range(head)
except stop:
    refused = True
    assert_equal(stop.refusal, BAD_REQUEST)
assert_true(refused)

var resumed = put_farm()
var operator = caller().operator()
var asked_for = wanted_of(good_push(ARCHIVE))
var wanted = asked_for.take()
var first = part_body(0, 12)
var due = part(resumed.world.rig.c.core, resumed.xcode, no_ids, operator, wanted, first_range, first)
assert_equal(due.kind, Done.DUE)
assert_equal(due.received, UInt64(12))
var asked = xcode_upload_query(resumed.xcode, caller(), False, query_of(sha))
assert_equal(text_of(asked.body), '{"received":12,"size":29,"state":"partial"}')
var last = part_body(12, 29)
var last_parsed = parse_range("bytes 12-28/29")
var last_range = last_parsed.take()
var finished = part(resumed.world.rig.c.core, resumed.xcode, no_ids, operator, wanted, last_range, last)
assert_equal(finished.kind, Done.STORED)
assert_equal(finished.archive.value().sha256, sha)
assert_false(Bool(upload(resumed.xcode.store.value(), sha)))
asked = xcode_upload_query(resumed.xcode, caller(), False, query_of(sha))
assert_equal(text_of(asked.body), '{"received":29,"size":29,"state":"held"}')

var writing = put_farm()
var lock = lock_upload(writing.xcode.store.value(), sha)
begin_upload(writing.xcode.store.value(), sha, UploadRecord("27.2", "27B52", UInt64(29), "operator"))
var file = append_upload(writing.xcode.store.value(), sha)
var block = part_body(0, 12)
assert_equal(receive_part(block, file, lock, writing.xcode.store.value(), UInt64(12)), UInt64(12))
file.sync()
var path = upload_path(writing.xcode.store.value(), sha)
var hashed = hash_file(writing.xcode.store.value(), path, lock)
assert_equal(hashed.bytes(), UInt64(12))
assert_equal(hashed^.finish(), sha_of(String(String(ARCHIVE)[byte=:12])))
var too_long = part_body(0, 12)
refused = False
try:
    _ = receive_part(too_long, file, lock, writing.xcode.store.value(), UInt64(5))
except stop:
    refused = True
    assert_equal(stop.refusal, BAD_REQUEST)
assert_true(refused)
assert_equal(locked(LockError.held()).refusal, PARTIAL_LOCKED)
forget(writing.xcode.store.value(), sha)
assert_false(Bool(upload(writing.xcode.store.value(), sha)))
lock^.release(writing.xcode.store.value())
```

The partial uploads of a store: the names of their files, the text of a lock, a lock taken and refreshed and released, the record and
the bytes received so far, and the lapse of what was last written more than a day before:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_coordinator_xcode.testing_store import START, Scratch, exists, names, open_real, sha, written_ago
from hostkeeper_coordinator_xcode.xcode_partial import (
    LockError,
    UploadRecord,
    append_upload,
    begin_upload,
    is_writing,
    lapse,
    lock_path,
    lock_text,
    lock_upload,
    parse_lock,
    remove_upload,
    upload,
    upload_file_of,
    upload_path,
    upload_record_path,
    uploads,
    zero_padded,
)
from hostkeeper_coordinator_xcode.xcode_store import bytes_of

assert_equal(zero_padded(42, 5), "00042")
assert_equal(lock_text("writer-1", 7), "writer-1 00000000000000000007\n")
var read = parse_lock(bytes_of(lock_text("writer-1", 7)))
var text = read.take()
assert_equal(text.owner, "writer-1")
assert_equal(text.written, UInt64(7))
assert_false(Bool(parse_lock(bytes_of("no-space"))))

var scratch = Scratch()
var store = open_real(scratch.path)
var digest = sha("a")
assert_equal(upload_path(store, digest), scratch.path + "/.partial-" + digest)
assert_equal(upload_file_of(store, digest), upload_path(store, digest))
assert_equal(upload_record_path(store, digest), upload_path(store, digest) + ".json")
assert_equal(lock_path(store, digest), upload_path(store, digest) + ".lock")
assert_false(Bool(upload(store, digest)))

var lock = lock_upload(store, digest)
assert_true(is_writing(store, digest))
var held = False
try:
    _ = lock_upload(store, digest)
except e:
    held = e.kind == LockError.HELD
assert_true(held)
begin_upload(store, digest, UploadRecord("27.2", "27B52", UInt64(5), "ci-ops"))
var file = append_upload(store, digest)
file.write_all(bytes_of("he"))
file.sync()
lock.refresh(store)
var stored = upload(store, digest)
var found = stored.take()
assert_equal(found.received, UInt64(2))
assert_equal(found.record.version, "27.2")
assert_equal(len(uploads(store)), 1)
lock^.release(store)
assert_false(is_writing(store, digest))
assert_false(exists(lock_path(store, digest)))

written_ago(upload_path(store, digest), UInt64(2 * 24 * 60 * 60))
written_ago(upload_record_path(store, digest), UInt64(2 * 24 * 60 * 60))
assert_equal(len(lapse(store, START)), 2)
begin_upload(store, digest, UploadRecord("27.2", "27B52", UInt64(5), "ci-ops"))
remove_upload(store, digest)
assert_equal(len(names(scratch.path)), 0)
```

Which archives a store keeps, in the order it lists them, and what it removes of its own files (`sweep` takes the entries of a
directory and the time, so that no test waits for a day):

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_coordinator_xcode.testing_store import START, Scratch, archive, exists, names, sha, write_text
from hostkeeper_coordinator_xcode.xcode_fs import FsEntry, RealFs
from hostkeeper_coordinator_xcode.xcode_store import (
    Archive,
    hex,
    kept,
    remove_quietly,
    sorted_archives,
    sweep,
)
from hostkeeper_coordinator_xcode.xcode_version import XcodeId

var bytes = List[UInt8]()
bytes.append(0)
bytes.append(255)
bytes.append(10)
assert_equal(hex(bytes), "00ff0a")

var all = List[Archive]()
all.append(archive("27.1", "27A10", "a"))
all.append(archive("27.3", "27C30", "c"))
all.append(archive("27.2", "27B20", "b"))
var ordered = sorted_archives(all.copy())
assert_equal(String(ordered[0].id.version), "27.3")
assert_equal(String(ordered[2].id.version), "27.1")
var plan = kept(all, 1, List[XcodeId]())
assert_equal(len(plan.stays), 1)
assert_equal(plan.stays[0].sha256, sha("c"))
assert_equal(len(plan.goes), 2)
var installed = List[XcodeId]()
installed.append(all[0].id.copy())
assert_equal(len(kept(all, 1, installed).stays), 2)

var scratch = Scratch()
var fs = RealFs()
var upload = ".upload-old"
var partial = ".partial-" + sha("a")
write_text(scratch.at(upload), "x")
write_text(scratch.at(partial), "y")
write_text(scratch.at("archive.xip"), "z")
var entries = List[FsEntry]()
entries.append(FsEntry(upload, 0))
entries.append(FsEntry(partial, 0))
entries.append(FsEntry("archive.xip", 0))
var removed = sweep(fs, scratch.path, entries, START)
assert_equal(len(removed), 2)
assert_equal(removed[0], partial)
assert_equal(removed[1], upload)
assert_equal(len(names(scratch.path)), 1)
remove_quietly(fs, scratch.at("missing"))
remove_quietly(fs, scratch.at("archive.xip"))
assert_false(exists(scratch.at("archive.xip")))
```

The operator's calls over a coordinator that keeps archives: `Xcode.List` answers the archives newest first, `Xcode.Remove` audits
and removes one, the refusals are the numbers of the `XcodeRefusal`, and the archives and uploads are the messages the calls answer:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_proto.xcode import ListXcodeRequest, XcodeRefusal
from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_store.errors import OpsError as Ops_Error
from hostkeeper_coordinator_xcode.testing_service import Farm, remove_of
from hostkeeper_coordinator_xcode.xcode_partial import Upload, UploadRecord
from hostkeeper_coordinator_xcode.xcode_service import (
    XcodeRefused,
    archive_proto,
    ops_refusal,
    subject_of,
    upload_proto,
    xcode_list,
    xcode_remove,
    xcode_taken,
)

var farm = Farm()
var older = farm.add("27.1", "27A10")
var newer = farm.add("27.2", "27B20")
var listed = xcode_list(farm.world.rig.c.core, farm.xcode, caller(), ListXcodeRequest())
assert_true(listed.configured)
assert_equal(len(listed.archives), 2)
assert_equal(listed.archives[0].sha256, newer.sha256)
assert_equal(subject_of(newer), "Xcode 27.2 (27B20) " + newer.sha256)
var archive_msg = archive_proto(newer)
assert_equal(archive_msg.version, "27.2")
assert_equal(archive_msg.build, "27B20")
assert_equal(archive_msg.size_bytes, newer.size)
var partial = upload_proto(Upload(older.sha256, UploadRecord("27.3", "27C30", UInt64(200), "ci-dev"), UInt64(5), UInt64(1_800_000_000)))
assert_equal(partial.version, "27.3")
assert_equal(partial.received_bytes, UInt64(5))
assert_equal(partial.size_bytes, UInt64(200))
assert_equal(partial.started_by, "ci-dev")

var refusal = 0
try:
    _ = xcode_list(farm.world.rig.c.core, farm.xcode, Caller.anonymous(), ListXcodeRequest())
except refused:
    refusal = refused.number
assert_equal(refusal, XcodeRefusal.XCODE_REFUSAL_UNAUTHORIZED)
assert_equal(ops_refusal(Ops_Error(Ops_Error.AUDIT_UNAVAILABLE)).number, XcodeRefusal.XCODE_REFUSAL_AUDIT_UNAVAILABLE)
assert_equal(ops_refusal(Ops_Error(Ops_Error.IO)).number, XcodeRefusal.XCODE_REFUSAL_STORE_FAILED)

assert_equal(len(xcode_taken(farm.xcode)), 0)
farm.xcode.store.value().note_taken("27.2", "27B20", "27B21")
assert_equal(len(xcode_taken(farm.xcode)), 1)
var removed = xcode_remove(farm.world.rig.c.core, farm.xcode, caller(), remove_of(newer.sha256, "superseded"))
assert_equal(removed.entry.value().reason.value(), "superseded")
assert_true(farm.files_gone(newer))
assert_equal(len(farm.held()), 1)
assert_equal(len(farm.removals()), 1)
```

The job `xcode-feed` over a coordinator whose group keeps one release: the list is read from the origin, the store is pruned to the
release kept (each prune audited), and a failing origin leaves a warning and prunes nothing more. The group of a host says how many
releases the host's group keeps:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_coordinator_groups.testing_repositories import FakeOrigin
from hostkeeper_coordinator_xcode.testing_service import Farm
from hostkeeper_coordinator_xcode.testing_xcode import bytes_of
from hostkeeper_coordinator_xcode.xcode_feed import FeedUrl
from hostkeeper_coordinator_xcode.xcode_keep import (
    lapse_xcode_uploads,
    membership_of,
    prune_xcode_store,
    xcode_keep_largest,
    xcode_keep_of,
)
from hostkeeper_coordinator_xcode.xcode_read import xcode_feed_job
from hostkeeper_coordinator_xcode.xcode_version import XcodeId

var farm = Farm()
farm.xcode.feed = Optional[FeedUrl](FeedUrl.parse("https://origin.test/data.json"))
assert_equal(xcode_keep_largest(farm.world.rig.c.core), UInt32(0))
farm.world.enrolled.enroll("m1", "mac", "keeps")
farm.group_keeping("keeps", 1)
assert_equal(xcode_keep_largest(farm.world.rig.c.core), UInt32(1))
assert_equal(xcode_keep_of(farm.world.rig.c.core, farm.world.enrolled, "m1"), UInt32(1))
assert_equal(xcode_keep_of(farm.world.rig.c.core, farm.world.enrolled, "stranger"), UInt32(0))
var membership = membership_of(farm.world.enrolled, "m1")
var member = membership.take()
assert_equal(member[0].as_str(), "keeps")
assert_false(member[1])
assert_false(Bool(membership_of(farm.world.enrolled, "stranger")))

var oldest = farm.add("27.1", "27A10")
var newest = farm.add("27.3", "27C30")
assert_equal(len(lapse_xcode_uploads(farm.world.rig.c.core, farm.xcode)), 0)
var origin = FakeOrigin()
origin.serve(
    "/data.json",
    bytes_of('[{"version": {"number": "27.3", "build": "27C30", "release": {"release": true}}, "requires": "26.6"}]'),
)
var ran_job = xcode_feed_job(farm.world.rig.c.core, farm.xcode, origin, List[XcodeId]())
assert_false(Bool(ran_job.read))
assert_equal(ran_job.url, "https://origin.test/data.json")
assert_equal(len(ran_job.pruned), 1)
assert_equal(ran_job.pruned[0], oldest.sha256)
assert_false(Bool(ran_job.warning()))
assert_equal(farm.held()[0], newest.sha256)

var down = FakeOrigin()
down.answer_status("/data.json", 500)
var failed_job = xcode_feed_job(farm.world.rig.c.core, farm.xcode, down, List[XcodeId]())
assert_true(Bool(failed_job.read))
assert_true(failed_job.warning().value().startswith("the list of Xcode releases could not be read"))
assert_equal(len(prune_xcode_store(farm.world.rig.c.core, farm.xcode, List[XcodeId]())), 0)
```

`PgReleases` (the list as the rows of `xcode_releases`) needs a Postgres server, which an example here does not have; its tests
(`tests/test_pg_xcode_rows.mojo`) start one.
