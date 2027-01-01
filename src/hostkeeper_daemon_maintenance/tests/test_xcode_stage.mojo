# =============================================================================
# test_xcode_stage.mojo -- the stage of the `xcode` kind: each Xcode of the order fetched, checked and expanded in the staging directory.
# =============================================================================
#
# The port of the cases of crates/hostkeeper-daemon/src/maintenance_hook/xcode/{stage_tests,stage_signature_tests,stage_hook_tests}.rs that
# carry the stage's behaviour, over a scratch root, `FakeStore` and `FakePrograms`.
#
# Tests:
#   test_an_order_that_names_no_valid_archive_is_deferred -- no entries is a no-op; a bad SHA-256, version, build or size and an archive
#       named twice defer `xcode_order_invalid`. Catches an archive fetched by a path the order did not name properly.
#   test_an_archive_is_fetched_checked_expanded_and_staged -- the happy path: the store is read once from byte 0, the three programs run
#       in order in their directories with their arguments and deadlines, the app is left at `<staging>/<sha256>/Xcode.app`, and the
#       archive and expansion are gone. Catches a stage that leaves its archive or expansion, or runs a program in the wrong directory.
#   test_an_xcode_installed_or_staged_already_is_not_fetched_again -- an installed one runs nothing; a staged one runs `codesign` alone.
#       Catches a refetch of what is on the volume.
#   test_a_partial_archive_is_resumed_from_the_bytes_it_holds -- the store is read from the length of the partial file. Catches a
#       restart from zero that discards what was fetched.
#   test_a_broken_connection_is_resumed_up_to_eight_times -- truncated reads resume with the bytes given; the ninth connection is not
#       made and the deferral is `xcode_fetch_failed`. Catches an unbounded retry.
#   test_a_fetch_that_cannot_give_the_archive_is_deferred_with_its_reason -- 404, too long, a sink failure, an unusable store and a body
#       that ends early. Catches a deferral with another reason.
#   test_an_archive_that_is_not_the_orders_is_refused_before_it_is_expanded -- a wrong hash and an encrypted archive. Catches an
#       archive expanded that is not the one the order names.
#   test_pkgutil_must_report_apples_own_signature -- non-zero exit, a developer signature, a program that does not start or is killed.
#       Catches an archive expanded that Apple did not sign.
#   test_an_expansion_that_is_not_the_orders_app_is_deferred -- xip failing, no app, two apps, another build, no version list, codesign
#       failing. Catches an app staged that is not the order's.
#   test_the_volume_must_have_the_space_before_anything_is_fetched -- short and unreadable free space. Catches a fetch that fills the
#       volume.
#   test_a_failed_stage_removes_the_staging_directory_and_what_is_not_an_entry -- foreign files in the staging directory are removed,
#       and a failure removes the directory. Catches staging left behind.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import XcodeEntry
from hostkeeper_steps._sys import join, lstat, read_text, write_private

from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.look_plist import HostPlists
from hostkeeper_daemon_maintenance.testing_look import mkdir, put, scratch
from hostkeeper_daemon_maintenance.testing_mac import FixedSpace
from hostkeeper_daemon_maintenance.testing_xcode import (
    FakePrograms,
    ProgramCall,
    apple_report,
    bytes_text,
    chunks_of,
    entry_of,
    version_plist,
)
from hostkeeper_daemon_maintenance.tool_runner import ToolFailure
from hostkeeper_daemon_maintenance.words import words
from hostkeeper_daemon_maintenance.xcode_stage import (
    CODESIGN,
    CODESIGN_SECS,
    FETCH_SECS,
    PKGUTIL,
    PKGUTIL_SECS,
    STAGING,
    XIP,
    XIP_SECS,
    Stage,
)
from hostkeeper_daemon_maintenance.xcode_files import make_dir
from hostkeeper_daemon_maintenance.xcode_store import FakeStore, GetError, StoreError, UnusableStore

comptime GIB: UInt64 = 1024 * 1024 * 1024
comptime APP = "Xcode.app/Contents/version.plist"


def _exists(path: String) -> Bool:
    try:
        return Bool(lstat(path))
    except:
        return False


struct Rig(Movable):
    var dir: String
    var store: FakeStore
    var programs: FakePrograms

    def __init__(out self, name: String) raises:
        self.dir = scratch(name)
        mkdir(self.dir, "/Applications")
        self.store = FakeStore()
        self.programs = FakePrograms()

    def stage(self, free: UInt64) -> Stage[FakeStore, FakePrograms, FixedSpace, HostPlists]:
        return Stage[FakeStore, FakePrograms, FixedSpace, HostPlists](
            self.store.copy(), self.programs.copy(), FixedSpace(free), HostPlists(HostRoot.at(self.dir)), HostRoot.at(self.dir)
        )

    def path(self, host: String) -> String:
        return HostRoot.at(self.dir).path(host)

    def good_programs(self, version: String, build: String):
        self.programs.then(String(PKGUTIL), 0, apple_report(), "")
        self.programs.then_making(
            String(XIP), "", words(String(APP)), words(version_plist(version, build))
        )
        self.programs.then(String(CODESIGN), 0, "", "")


def _data() -> List[UInt8]:
    return bytes_text("an Xcode archive, a few bytes long, with a made-up body")


def _run(rig: Rig, entries: List[XcodeEntry], free: UInt64 = 100 * GIB) raises -> Optional[KindError]:
    var stage = rig.stage(free)
    try:
        stage.run(entries)
    except e:
        return Optional[KindError](e^)
    return None


def _one(entry: XcodeEntry) -> List[XcodeEntry]:
    var out = List[XcodeEntry]()
    out.append(entry.copy())
    return out^


def _expect(got: Optional[KindError], reason: String, detail: String) raises:
    assert_true(Bool(got))
    assert_true(got.value().is_deferred)
    assert_equal(got.value().reason, reason)
    assert_equal(got.value().detail, detail)


def _expect_reason(got: Optional[KindError], reason: String) raises:
    assert_true(Bool(got))
    assert_true(got.value().is_deferred)
    assert_equal(got.value().reason, reason)


# Proves no entries is a no-op and that a bad SHA-256, version, build or size and an archive named twice defer `xcode_order_invalid`.
# Catches an archive fetched by a path the order did not name properly.
def test_an_order_that_names_no_valid_archive_is_deferred() raises:
    var rig = Rig("xcode_stage_order")
    assert_false(Bool(_run(rig, List[XcodeEntry]())))
    var good = entry_of(_data(), "16.4", "16F6")
    var bad = List[XcodeEntry]()
    bad.append(XcodeEntry("16.4", "16F6", 10, "ABC"))
    bad.append(XcodeEntry("16.4!", "16F6", 10, good.sha256))
    bad.append(XcodeEntry("", "16F6", 10, good.sha256))
    bad.append(XcodeEntry("16.4", "16-F6", 10, good.sha256))
    bad.append(XcodeEntry("16.4", "", 10, good.sha256))
    bad.append(XcodeEntry("16.4", "16F6", 0, good.sha256))
    bad.append(XcodeEntry("1234567890123456.4", "16F6", 10, good.sha256))
    for i in range(len(bad)):
        _expect_reason(_run(rig, _one(bad[i])), "xcode_order_invalid")
    var twice = List[XcodeEntry]()
    twice.append(good.copy())
    twice.append(good.copy())
    _expect(
        _run(rig, twice),
        "xcode_order_invalid",
        "the order names the archive " + good.sha256 + " twice",
    )
    assert_equal(len(rig.programs.calls()), 0)
    assert_equal(len(rig.store.reads()), 0)


# Proves the happy path: one read of the store from byte 0, the three programs in their directories with their arguments and deadlines,
# the app left staged and the archive and expansion gone. Catches a stage that leaves its archive or expansion, or runs a program in the
# wrong directory.
def test_an_archive_is_fetched_checked_expanded_and_staged() raises:
    var rig = Rig("xcode_stage_happy")
    var data = _data()
    var entry = entry_of(data, "16.4", "16F6")
    rig.store.then_body(chunks_of(data, 7))
    rig.good_programs("16.4", "16F6")
    assert_false(Bool(_run(rig, _one(entry))))
    var entry_dir = rig.path(String(STAGING) + "/" + entry.sha256)
    assert_equal(read_text(join(entry_dir, "Xcode.app/Contents/version.plist")), version_plist("16.4", "16F6"))
    assert_false(_exists(join(entry_dir, "Xcode.xip")))
    assert_false(_exists(join(entry_dir, "expand")))
    var reads = rig.store.reads()
    assert_equal(len(reads), 1)
    assert_equal(reads[0].path, "/v1/xcode/" + entry.sha256)
    assert_equal(Int(reads[0].first), 0)
    assert_equal(Int(reads[0].max_bytes), len(data))
    assert_equal(Int(reads[0].deadline_secs), Int(FETCH_SECS))
    var archive = join(entry_dir, "Xcode.xip")
    var calls = rig.programs.calls()
    assert_equal(len(calls), 3)
    assert_true(calls[0] == ProgramCall(String(PKGUTIL), words("--check-signature", archive), entry_dir, PKGUTIL_SECS))
    assert_true(calls[1] == ProgramCall(String(XIP), words("--expand", archive), join(entry_dir, "expand"), XIP_SECS))
    assert_true(
        calls[2]
        == ProgramCall(
            String(CODESIGN),
            words("--verify", "--deep", "--strict", join(entry_dir, "expand/Xcode.app")),
            rig.path(STAGING),
            CODESIGN_SECS,
        )
    )


# Proves an Xcode installed with its build runs nothing and one staged and verified runs `codesign` alone. Catches a refetch of what is
# on the volume.
def test_an_xcode_installed_or_staged_already_is_not_fetched_again() raises:
    var rig = Rig("xcode_stage_present")
    var entry = entry_of(_data(), "16.4", "16F6")
    put(rig.dir, "/Applications/Xcode-16.4.app/Contents/version.plist", version_plist("16.4", "16F6"))
    assert_false(Bool(_run(rig, _one(entry))))
    assert_equal(len(rig.programs.calls()), 0)
    assert_equal(len(rig.store.reads()), 0)
    var other = entry_of(bytes_text("another archive"), "16.5", "16G1")
    var staged = String(STAGING) + "/" + other.sha256 + "/Xcode.app/Contents/version.plist"
    # A staged app is checked again; the staging directory is the user's alone, so it is made as the stage makes it.
    make_dir(rig.path(STAGING))
    put(rig.dir, staged, version_plist("16.5", "16G1"))
    rig.programs.then(String(CODESIGN), 0, "", "")
    var order = List[XcodeEntry]()
    order.append(entry.copy())
    order.append(other.copy())
    assert_false(Bool(_run(rig, order)))
    assert_equal(len(rig.programs.calls()), 1)
    assert_equal(len(rig.store.reads()), 0)


# Proves a partial archive an interrupted stage left is resumed from the bytes it holds. Catches a restart from zero that discards what
# was fetched.
def test_a_partial_archive_is_resumed_from_the_bytes_it_holds() raises:
    var rig = Rig("xcode_stage_resume")
    var data = _data()
    var entry = entry_of(data, "16.4", "16F6")
    make_dir(rig.path(STAGING))
    var dir = rig.path(String(STAGING) + "/" + entry.sha256)
    make_dir(dir)
    var head = List[UInt8]()
    for i in range(10):
        head.append(data[i])
    write_private(join(dir, "Xcode.xip"), head)
    var tail = List[UInt8]()
    for i in range(10, len(data)):
        tail.append(data[i])
    var parts = List[List[UInt8]]()
    parts.append(tail^)
    rig.store.then_body(parts^)
    rig.good_programs("16.4", "16F6")
    assert_false(Bool(_run(rig, _one(entry))))
    var reads = rig.store.reads()
    assert_equal(len(reads), 1)
    assert_equal(Int(reads[0].first), 10)
    assert_equal(Int(reads[0].max_bytes), len(data) - 10)


# Proves truncated reads resume with the bytes given and the ninth connection is not made: `xcode_fetch_failed`. Catches an unbounded
# retry.
def test_a_broken_connection_is_resumed_up_to_eight_times() raises:
    var rig = Rig("xcode_stage_retry")
    var data = _data()
    var entry = entry_of(data, "16.4", "16F6")
    for i in range(7):
        var one = List[UInt8]()
        one.append(data[i])
        var parts = List[List[UInt8]]()
        parts.append(one^)
        rig.store.then_failure(parts^, StoreError.of_get(GetError.truncated()))
    var rest = List[UInt8]()
    for i in range(7, len(data)):
        rest.append(data[i])
    var last = List[List[UInt8]]()
    last.append(rest^)
    rig.store.then_body(last^)
    rig.good_programs("16.4", "16F6")
    assert_false(Bool(_run(rig, _one(entry))))
    var reads = rig.store.reads()
    assert_equal(len(reads), 8)
    for i in range(8):
        assert_equal(Int(reads[i].first), i)
    var again = Rig("xcode_stage_retry_out")
    for _ in range(8):
        again.store.then_failure(List[List[UInt8]](), StoreError.of_get(GetError.deadline()))
    var got = _run(again, _one(entry))
    _expect(
        got,
        "xcode_fetch_failed",
        "/v1/xcode/" + entry.sha256 + " from byte 0, connection 8: the call took longer than its bound",
    )
    assert_equal(len(again.store.reads()), 8)
    assert_false(_exists(again.path(STAGING)))


# Proves a 404, a body too long, a sink failure, an unusable store, a failure that is not resumable and a body that ends early each
# defer with their own reason. Catches a deferral with another reason.
def test_a_fetch_that_cannot_give_the_archive_is_deferred_with_its_reason() raises:
    var data = _data()
    var entry = entry_of(data, "16.4", "16F6")
    var path = "/v1/xcode/" + entry.sha256
    var rig = Rig("xcode_stage_404")
    rig.store.then_not_found()
    _expect(_run(rig, _one(entry)), "xcode_not_in_store", "the store holds no archive " + path)
    var big = Rig("xcode_stage_long")
    big.store.then_failure(List[List[UInt8]](), StoreError.of_get(GetError.too_long(99, 5)))
    _expect_reason(_run(big, _one(entry)), "xcode_archive_mismatch")
    var sink = Rig("xcode_stage_sink")
    sink.store.then_failure(List[List[UInt8]](), StoreError.of_get(GetError.sink("no space")))
    _expect(_run(sink, _one(entry)), "xcode_staging_failed", "cannot write " + sink.path(String(STAGING) + "/" + entry.sha256 + "/Xcode.xip") + ": no space")
    var other = Rig("xcode_stage_other")
    other.store.then_failure(List[List[UInt8]](), StoreError.of_get(GetError.other("the coordinator answered 500")))
    _expect(
        _run(other, _one(entry)),
        "xcode_fetch_failed",
        path + " from byte 0, connection 1: the coordinator answered 500",
    )
    var short = Rig("xcode_stage_short")
    var half = List[UInt8]()
    for i in range(5):
        half.append(data[i])
    var parts = List[List[UInt8]]()
    parts.append(half^)
    short.store.then_body(parts^)
    _expect_reason(_run(short, _one(entry)), "xcode_archive_mismatch")
    var unwired = Rig("xcode_stage_unwired")
    var stage = Stage[UnusableStore, FakePrograms, FixedSpace, HostPlists](
        UnusableStore(), unwired.programs.copy(), FixedSpace(100 * GIB), HostPlists(HostRoot.at(unwired.dir)), HostRoot.at(unwired.dir)
    )
    var seen = Optional[KindError]()
    var order = _one(entry)
    try:
        stage.run(order)
    except e:
        seen = Optional[KindError](e^)
    _expect(
        seen,
        "xcode_fetch_failed",
        path + " from byte 0, connection 1: the coordinator cannot be reached: this build has no client of the coordinator's Xcode store",
    )


# Proves a body whose SHA-256 is not the order's and an Apple Encrypted Archive are refused before `xip` runs. Catches an archive
# expanded that is not the one the order names.
def test_an_archive_that_is_not_the_orders_is_refused_before_it_is_expanded() raises:
    var data = _data()
    var entry = entry_of(data, "16.4", "16F6")
    var wrong = bytes_text("an Xcode archive, a few bytes long, with a made-up bodY")
    var rig = Rig("xcode_stage_hash")
    rig.store.then_body(chunks_of(wrong, 64))
    var got = _run(rig, _one(entry))
    _expect_reason(got, "xcode_archive_mismatch")
    assert_true(got.value().detail.startswith("the archive is " + String(len(wrong)) + " bytes with SHA-256 "))
    assert_equal(len(rig.programs.calls()), 0)
    var encrypted = bytes_text("AEA1 the encrypted archive body")
    var enc_entry = entry_of(encrypted, "16.4", "16F6")
    var enc = Rig("xcode_stage_aea")
    enc.store.then_body(chunks_of(encrypted, 100))
    _expect(
        _run(enc, _one(enc_entry)),
        "xcode_archive_encrypted",
        "Xcode 16.4 (16F6) is an Apple Encrypted Archive, which this stage does not expand",
    )
    assert_equal(len(enc.programs.calls()), 0)


# Proves `pkgutil` must exit 0 and report Apple's own signature. Catches an archive expanded that Apple did not sign.
def test_pkgutil_must_report_apples_own_signature() raises:
    var data = _data()
    var entry = entry_of(data, "16.4", "16F6")
    var a = Rig("xcode_stage_pk1")
    a.store.then_body(chunks_of(data, 64))
    a.programs.then(String(PKGUTIL), 1, "", "bad things\nsecond")
    _expect(_run(a, _one(entry)), "xcode_archive_not_apple", "pkgutil --check-signature exited 1: bad things")
    var b = Rig("xcode_stage_pk2")
    b.store.then_body(chunks_of(data, 64))
    b.programs.then(String(PKGUTIL), 0, apple_report().replace("signed Apple Software", "signed by a developer"), "")
    var got = _run(b, _one(entry))
    _expect_reason(got, "xcode_archive_not_apple")
    assert_true("does not report Apple's own signature on the archive: its status is" in got.value().detail)
    var c = Rig("xcode_stage_pk3")
    c.store.then_body(chunks_of(data, 64))
    c.programs.then_failure(String(PKGUTIL), ToolFailure.spawn("no such file"))
    _expect(_run(c, _one(entry)), "xcode_archive_not_apple", "pkgutil --check-signature could not start: no such file")
    var d = Rig("xcode_stage_pk4")
    d.store.then_body(chunks_of(data, 64))
    d.programs.then_failure(String(PKGUTIL), ToolFailure.timed_out())
    _expect(_run(d, _one(entry)), "xcode_archive_not_apple", "pkgutil --check-signature was killed at its deadline")
    var e = Rig("xcode_stage_pk5")
    e.store.then_body(chunks_of(data, 64))
    e.programs.then_signaled(String(PKGUTIL))
    _expect(_run(e, _one(entry)), "xcode_archive_not_apple", "pkgutil --check-signature was ended by a signal")


# Proves xip failing, no app, two apps, another build, no version list and codesign failing are each deferred. Catches an app staged
# that is not the order's.
def test_an_expansion_that_is_not_the_orders_app_is_deferred() raises:
    var data = _data()
    var entry = entry_of(data, "16.4", "16F6")
    var xip = Rig("xcode_stage_xip")
    xip.store.then_body(chunks_of(data, 64))
    xip.programs.then(String(PKGUTIL), 0, apple_report(), "")
    xip.programs.then(String(XIP), 3, "", "disk full")
    _expect(_run(xip, _one(entry)), "xcode_expand_failed", "xip --expand exited 3: disk full")
    var none = Rig("xcode_stage_noapp")
    none.store.then_body(chunks_of(data, 64))
    none.programs.then(String(PKGUTIL), 0, apple_report(), "")
    none.programs.then(String(XIP), 0, "", "")
    _expect(_run(none, _one(entry)), "xcode_expand_failed", "xip --expand made 0 apps, not one Xcode")
    var two = Rig("xcode_stage_twoapps")
    two.store.then_body(chunks_of(data, 64))
    two.programs.then(String(PKGUTIL), 0, apple_report(), "")
    two.programs.then_making(String(XIP), "", words("A.app/x", "B.app/x"), words("1", "2"))
    _expect(_run(two, _one(entry)), "xcode_expand_failed", "xip --expand made 2 apps, not one Xcode")
    var build = Rig("xcode_stage_build")
    build.store.then_body(chunks_of(data, 64))
    build.programs.then(String(PKGUTIL), 0, apple_report(), "")
    build.programs.then_making(String(XIP), "", words(String(APP)), words(version_plist("16.4", "16F7")))
    var got = _run(build, _one(entry))
    _expect_reason(got, "xcode_build_mismatch")
    assert_equal(got.value().detail, "the app is Xcode 16.4 (16F7); the order names Xcode 16.4 (16F6)")
    var no_list = Rig("xcode_stage_nolist")
    no_list.store.then_body(chunks_of(data, 64))
    no_list.programs.then(String(PKGUTIL), 0, apple_report(), "")
    no_list.programs.then_making(String(XIP), "", words("Xcode.app/other"), words("x"))
    var missing = _run(no_list, _one(entry))
    _expect_reason(missing, "xcode_build_mismatch")
    assert_true(missing.value().detail.endswith("Contents/version.plist is missing"))
    var sign = Rig("xcode_stage_sign")
    sign.store.then_body(chunks_of(data, 64))
    sign.programs.then(String(PKGUTIL), 0, apple_report(), "")
    sign.programs.then_making(String(XIP), "", words(String(APP)), words(version_plist("16.4", "16F6")))
    sign.programs.then(String(CODESIGN), 1, "", "invalid signature")
    _expect(_run(sign, _one(entry)), "xcode_signature_invalid", "codesign --verify exited 1: invalid signature")


# Proves a volume short of three times the archive and its own size, and one whose free space cannot be read, defer before anything is
# fetched. Catches a fetch that fills the volume.
def test_the_volume_must_have_the_space_before_anything_is_fetched() raises:
    var entry = entry_of(_data(), "16.4", "16F6")
    var size = len(_data())
    var rig = Rig("xcode_stage_space")
    var got = _run(rig, _one(entry), UInt64(4 * size - 1))
    _expect(
        got,
        "free_space_short",
        String(4 * size - 1) + " bytes are free on the volume of /Applications; staging needs " + String(4 * size),
    )
    assert_equal(len(rig.store.reads()), 0)
    var unreadable = Rig("xcode_stage_space2")
    var stage = Stage[FakeStore, FakePrograms, FixedSpace, HostPlists](
        unreadable.store.copy(),
        unreadable.programs.copy(),
        FixedSpace(0, Optional[String]("statvfs failed")),
        HostPlists(HostRoot.at(unreadable.dir)),
        HostRoot.at(unreadable.dir),
    )
    var seen = Optional[KindError]()
    var order = _one(entry)
    try:
        stage.run(order)
    except e:
        seen = Optional[KindError](e^)
    _expect(seen, "free_space_unreadable", "statvfs failed")


# Proves files of the staging directory that are no entry of the order are removed, and that a failed stage removes the directory.
# Catches staging left behind.
def test_a_failed_stage_removes_the_staging_directory_and_what_is_not_an_entry() raises:
    var rig = Rig("xcode_stage_clean")
    var entry = entry_of(_data(), "16.4", "16F6")
    make_dir(rig.path(STAGING))
    put(rig.dir, String(STAGING) + "/stale/file", "x")
    put(rig.dir, String(STAGING) + "/removing-15.0/file", "x")
    rig.store.then_not_found()
    _ = _run(rig, _one(entry))
    assert_false(_exists(rig.path(STAGING)))
    var kept = Rig("xcode_stage_clean2")
    var good = entry_of(_data(), "16.4", "16F6")
    make_dir(kept.path(STAGING))
    put(kept.dir, String(STAGING) + "/stale/file", "x")
    kept.store.then_body(chunks_of(_data(), 64))
    kept.good_programs("16.4", "16F6")
    assert_false(Bool(_run(kept, _one(good))))
    assert_false(_exists(kept.path(String(STAGING) + "/stale")))
    assert_true(_exists(kept.path(String(STAGING) + "/" + good.sha256 + "/Xcode.app")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
