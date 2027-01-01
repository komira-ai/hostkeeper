# =============================================================================
# test_xcode_kind.mojo -- the `xcode` kind as a maintenance kind, and the store, program and file helpers under it.
# =============================================================================
#
# Tests:
#   test_the_kind_stages_applies_and_verifies_an_order -- `prepare` stages an Xcode through the store and programs, `cutover` moves and
#       applies it, `verify` checks it, `restart` is none and `after_reboot` is `unsupported_kind` for xcode. Catches a kind whose step
#       reaches another's work or that claims a reboot.
#   test_the_kind_of_a_host_defers_a_fetch_it_has_no_store_for -- `xcode_kind_at_host` defers `xcode_fetch_failed` for an archive it must
#       fetch. Catches a host build that claims to have fetched an archive.
#   test_the_store_says_what_failed -- the text of each `GetError`, `StoreError` and `Got`, and a fake store with no answer left.
#       Catches a message that loses the reason.
#   test_a_host_program_runs_in_its_directory_with_a_fixed_environment -- `ProcessPrograms` runs `pwd` in the directory given, and
#       `env` shows only the fixed PATH; a missing program is a spawn failure. Catches a program run in the daemon's directory or with the
#       daemon's environment.
#   test_the_file_helpers_never_follow_a_link -- `remove_path` removes a link and not its target, a trusted directory is the user's
#       alone, and a file is hashed and its head read. Catches a removal through a link.
# =============================================================================

from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import XcodeEntry
from hostkeeper_steps._sys import chmod, join, lstat, symlink

from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.hook_kind import Cutover, KindError, MaintenanceKind
from hostkeeper_daemon_maintenance.hook_params import Kind, MaintainParams, maintain_of
from hostkeeper_daemon_maintenance.look_plist import HostPlists
from hostkeeper_daemon_maintenance.mac_tools import XCODE_SELECT
from hostkeeper_daemon_maintenance.testing_look import mkdir, put, scratch
from hostkeeper_daemon_maintenance.testing_mac import FixedSpace
from hostkeeper_daemon_maintenance.testing_xcode import (
    FakePrograms,
    apple_report,
    bytes_text,
    chunks_of,
    entry_of,
    version_plist,
)
from hostkeeper_daemon_maintenance.tool_runner import ToolFailure
from hostkeeper_daemon_maintenance.words import words
from hostkeeper_daemon_maintenance.xcode_apply import Apply, XCODEBUILD
from hostkeeper_daemon_maintenance.xcode_files import hash_file, head_of, is_trusted, make_dir, remove_path
from hostkeeper_daemon_maintenance.xcode_kind import XcodeKind, xcode_kind_at_host
from hostkeeper_daemon_maintenance.xcode_programs import ProcessPrograms
from hostkeeper_daemon_maintenance.xcode_stage import CODESIGN, PKGUTIL, STAGING, XIP, Stage
from hostkeeper_daemon_maintenance.xcode_store import (
    FakeStore,
    GetError,
    Got,
    StoreError,
    StoreRead,
    UnusableStore,
)


def _exists(path: String) -> Bool:
    try:
        return Bool(lstat(path))
    except:
        return False


def _params(entries: List[Entry], default: String) raises -> MaintainParams:
    var order = maintain_of("run-1", [Kind.xcode().wire()])
    order.xcodes = entries.copy()
    order.xcode_default = default.copy()
    return MaintainParams.new(order^)


comptime Entry = XcodeEntry


# Proves `prepare` stages through the store and programs, `cutover` moves and applies, `verify` checks, `restart` is none and
# `after_reboot` is unsupported. Catches a kind whose step reaches another's work or that claims a reboot.
def test_the_kind_stages_applies_and_verifies_an_order() raises:
    var dir = scratch("xcode_kind_run")
    mkdir(dir, "/Applications")
    var data = bytes_text("an Xcode archive for the kind")
    var entry = entry_of(data, "16.4", "16F6")
    var store = FakeStore()
    store.then_body(chunks_of(data, 8))
    var programs = FakePrograms()
    programs.then(String(PKGUTIL), 0, apple_report(), "")
    programs.then_making(
        String(XIP),
        "",
        words("Xcode.app/Contents/version.plist", "Xcode.app/" + String(XCODEBUILD)),
        words(version_plist("16.4", "16F6"), "#!xcodebuild"),
    )
    programs.then(String(CODESIGN), 0, "", "")
    var kind = XcodeKind[FakeStore, FakePrograms, FixedSpace, HostPlists](
        Stage[FakeStore, FakePrograms, FixedSpace, HostPlists](
            store.copy(),
            programs.copy(),
            FixedSpace(1_000_000_000_000),
            HostPlists(HostRoot.at(dir)),
            HostRoot.at(dir),
        ),
        Apply[FakePrograms, HostPlists](programs.copy(), HostPlists(HostRoot.at(dir)), HostRoot.at(dir)),
    )
    var list = List[Entry]()
    list.append(entry.copy())
    var params = _params(list, "16.4")
    kind.prepare(params)
    var x4 = "/Applications/Xcode-16.4.app/" + String(XCODEBUILD)
    programs.then(x4, 0, "", "")
    programs.then(x4, 0, "", "")
    programs.then(String(XCODE_SELECT), 0, "", "")
    assert_equal(kind.cutover(params), Cutover.applied("16.4"))
    assert_false(kind.restart(params))
    programs.then(x4, 0, "Build version 16F6\n", "")
    programs.then(x4, 0, "", "")
    programs.then(String(XCODE_SELECT), 0, "/Applications/Xcode-16.4.app/Contents/Developer\n", "")
    kind.verify(params)
    var raised = Optional[KindError]()
    try:
        _ = kind.after_reboot(params)
    except e:
        raised = Optional[KindError](e^)
    assert_true(Bool(raised))
    assert_equal(raised.value(), KindError.unsupported(Kind.xcode()))


# Proves the host's kind defers `xcode_fetch_failed` for an archive it must fetch. Catches a host build that claims to have fetched.
def test_the_kind_of_a_host_defers_a_fetch_it_has_no_store_for() raises:
    var kind = xcode_kind_at_host()
    var entry = entry_of(bytes_text("x"), "16.4", "16F6")
    var list = List[Entry]()
    list.append(XcodeEntry("16.4!", "16F6", 1, entry.sha256))
    var refused = Optional[KindError]()
    var params = _params(list, "")
    try:
        kind.prepare(params)
    except e:
        refused = Optional[KindError](e^)
    assert_true(Bool(refused))
    assert_equal(refused.value().reason, "xcode_order_invalid")


# Proves the text of each store failure and that a fake store with no answer left is unusable. Catches a message that loses the reason.
def test_the_store_says_what_failed() raises:
    assert_equal(String(GetError.link("no route")), "no route")
    assert_equal(String(GetError.too_long(9, 5)), "the body is 9 bytes, more than the 5 the call takes")
    assert_equal(String(GetError.truncated()), "the connection ended before the whole body came")
    assert_equal(String(GetError.deadline()), "the call took longer than its bound")
    assert_equal(String(GetError.sink("full")), "the sink refused the body: full")
    assert_equal(String(GetError.other("answered 500")), "answered 500")
    assert_true(GetError.link("a") != GetError.link("b"))
    assert_equal(String(StoreError.unusable("why")), "the coordinator cannot be reached: why")
    assert_equal(String(StoreError.of_get(GetError.truncated())), "the connection ended before the whole body came")
    assert_true(StoreError.unusable("a") != StoreError.unusable("b"))
    assert_equal(String(Got.body(7)), "Body(7)")
    assert_equal(String(Got.not_found()), "NotFound")
    assert_true(Got.body(1) != Got.not_found())
    assert_true(StoreRead("/a", 1, 2, 3) == StoreRead("/a", 1, 2, 3))
    assert_true(StoreRead("/a", 1, 2, 3) != StoreRead("/a", 1, 2, 4))
    var rig = scratch("xcode_kind_store")
    var entry = entry_of(bytes_text("x"), "16.4", "16F6")
    var stage = Stage[FakeStore, FakePrograms, FixedSpace, HostPlists](
        FakeStore(), FakePrograms(), FixedSpace(1_000_000_000), HostPlists(HostRoot.at(rig)), HostRoot.at(rig)
    )
    mkdir(rig, "/Applications")
    var list = List[Entry]()
    list.append(entry.copy())
    var got = Optional[KindError]()
    try:
        stage.run(list)
    except e:
        got = Optional[KindError](e^)
    assert_equal(got.value().reason, "xcode_fetch_failed")
    assert_true(got.value().detail.endswith("the coordinator cannot be reached: the fake has no answer"))


def _false() -> String:
    """The path of `false`: a Mac keeps it in `/usr/bin`, Linux in `/bin`."""
    comptime if CompilationTarget.is_macos():
        return "/usr/bin/false"
    else:
        return "/bin/false"


# Proves `ProcessPrograms` runs in the directory given with only the fixed PATH, and that a missing program is a spawn failure.
# Catches a program run in the daemon's directory or with the daemon's environment.
def test_a_host_program_runs_in_its_directory_with_a_fixed_environment() raises:
    var dir = scratch("xcode_kind_programs")
    var programs = ProcessPrograms()
    var here = programs.run("/bin/pwd", List[String](), dir, 30)
    assert_equal(here.code.value(), 0)
    assert_true(here.stdout_text().strip().endswith("xcode_kind_programs"))
    var env = programs.run("/usr/bin/env", List[String](), dir, 30)
    assert_true("PATH=/usr/bin:/bin:/usr/sbin:/sbin" in env.stdout_text())
    assert_false("HOME=" in env.stdout_text())
    var bad = programs.run(_false(), List[String](), dir, 30)
    assert_equal(bad.code.value(), 1)
    var failure = Optional[ToolFailure]()
    try:
        _ = programs.run("/no/such/program", List[String](), dir, 30)
    except e:
        failure = Optional[ToolFailure](e^)
    assert_true(Bool(failure))
    assert_equal(failure.value().kind, ToolFailure.SPAWN)


# Proves `remove_path` removes a link and not its target, a trusted directory is the user's alone, and a file is hashed and its head
# read. Catches a removal through a link.
def test_the_file_helpers_never_follow_a_link() raises:
    var dir = scratch("xcode_kind_files")
    put(dir, "/target/file", "x")
    symlink(join(dir, "target"), join(dir, "link"))
    remove_path(join(dir, "link"))
    assert_false(_exists(join(dir, "link")))
    assert_true(_exists(join(dir, "target/file")))
    remove_path(join(dir, "target"))
    assert_false(_exists(join(dir, "target")))
    remove_path(join(dir, "never_there"))
    var private = join(dir, "private")
    make_dir(private)
    assert_true(is_trusted(private))
    chmod(private, 0o770)
    assert_false(is_trusted(private))
    assert_false(is_trusted(join(dir, "never_there")))
    put(dir, "/file", "abc")
    assert_false(is_trusted(join(dir, "file")))
    var hashed = hash_file(join(dir, "file"))
    assert_equal(Int(hashed.size), 3)
    assert_equal(hashed.digest, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    assert_equal(head_of(join(dir, "file"), 2), bytes_text("ab"))
    assert_equal(head_of(join(dir, "file"), 10), bytes_text("abc"))
    var missing = Optional[KindError]()
    try:
        _ = hash_file(join(dir, "never_there"))
    except e:
        missing = Optional[KindError](e^)
    assert_equal(missing.value().reason, "xcode_staging_failed")
    var failed = Optional[KindError]()
    try:
        make_dir(join(dir, "no/parent/here"))
    except e:
        failed = Optional[KindError](e^)
    assert_equal(failed.value().reason, "xcode_staging_failed")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
