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
