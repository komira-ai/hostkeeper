# =============================================================================
# test_fakes_edges.mojo -- the scripted host of the version tests and the scripted Mac of the `macos-pkg` tests, where the
# installer tests do not reach them: what each answers to a call it does not expect, to a package it does not know, and to a
# fault it is told to make.
# =============================================================================
#
# New in the Mojo port (the Rust fakes, tests/support, are not measured and have no test of their own): these hold the fakes to
# the behaviour the ported tests rely on, so a fake that drifts fails here and not in a test about the installer.
#
# Deviations from the Rust: none; there is no Rust test to differ from.
#
# Not ported: nothing.
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError, join, write_atomic

from hostkeeper_install._sys import mkfifo
from hostkeeper_install.fakes import Call, Matcher, NoHook, VersionRig, faulty
from hostkeeper_install.fakes_apt_verbs import read_text, write_text
from hostkeeper_install.fakes_mac import Fault, _octal
from hostkeeper_install.fakes_mac_rig import BOTH, Rig, v1
from hostkeeper_install.outcome import Reason
from hostkeeper_install.tools import Tool, ToolError, last_line


def _say(rig: Rig, tool: Tool, args: List[String]) raises -> String:
    """The last line the fake Mac prints for `tool` run with `args`, and its code before it."""
    var out = rig.mac.run(tool, args, 5)
    return String(out.code.value()) + " " + last_line(out)


# Proves a matcher that names a file-name prefix takes only the calls whose last name starts with it. Catches a matcher that
# takes a call of another name, so a fault meant for one file lands on every file.
def test_a_matcher_with_a_name_prefix_takes_only_the_names_that_start_with_it() raises:
    var matcher = Matcher.of(Call.RENAME).with_name_prefix("x")
    assert_true(matcher.matches(Call(Call.RENAME, "/a/xb")))
    assert_false(matcher.matches(Call(Call.RENAME, "/a/yb")))
    NoHook().on_call(Call(Call.RENAME, "/a/xb"))


# Proves a listing of a service whose directory is a file is an error and no empty listing, and a rename of a path that is not
# there fails with `ENOENT` once the port is told to answer as a Mac does. Catches a listing that hides a real error, or a Mac's
# rename of nothing that succeeds.
def test_the_version_rig_reports_what_is_not_a_missing_directory_and_the_macs_rename_of_nothing() raises:
    var rig = VersionRig.new(test_tmpdir(), "edge_fakes")
    write_atomic(rig.packages, "tierstore", "not a directory".as_bytes())
    var kind = -1
    try:
        _ = rig.listing()
    except e:
        kind = e.kind
    assert_equal(kind, IoError.NOT_A_DIRECTORY)
    var host = faulty(rig.host())
    host.mac_rename()
    var errno = 0
    try:
        host.rename("absent", "other")
    except e:
        errno = e.errno
    assert_equal(errno, 2)


# Proves the fake Mac says what it was asked wrongly: a package it does not know raises, a job it never saw has no state, and a
# verb, an argument list or a path it does not model is a `FAKE MISUSE` exit 99 (or the installer's own refusal of a path that is
# no `.pkg`). Catches a fake that answers success to a call the tests never meant to make.
def test_the_fake_mac_answers_a_call_it_does_not_model_with_a_misuse() raises:
    var rig = Rig("edge-misuse")
    rig.mac.add(v1())
    var unknown = False
    try:
        _ = rig.mac.pkg_named("nobody")
    except e:
        unknown = String(e) == "the fake Mac knows no package nobody"
    assert_true(unknown)
    assert_false(Bool(rig.mac.enabled("never-seen")))
    assert_equal(_say(rig, Tool.PKGUTIL, ["--frobnicate"]), "99 FAKE MISUSE: the fake pkgutil does not know --frobnicate")
    assert_equal(_say(rig, Tool.PKGUTIL, ["--only-files", "--files", "no.such" + ".id"]), "1 No receipt for 'no.such" + ".id' found at '/'.")
    assert_equal(_say(rig, Tool.PKGUTIL, ["--forget", "no.such" + ".id"]), "1 No receipt for 'no.such" + ".id' found at '/'.")
    assert_equal(
        _say(rig, Tool.LAUNCHCTL, ["bootstrap", "system/svc"]), "99 FAKE MISUSE: the fake launchctl does not know bootstrap"
    )
    assert_equal(
        _say(rig, Tool.LSBOM, ["-x", "y", "z"]), "99 FAKE MISUSE: lsbom must list path, mode, uid, gid"
    )
    assert_equal(
        _say(rig, Tool.INSTALLER, ["-pkg", "x.pkg"]),
        "99 FAKE MISUSE: installer must run with -allowUntrusted -pkg <path> -target /",
    )
    var args: List[String] = ["-allowUntrusted", "-pkg", "x.pkg", "-target", "/"]
    assert_equal(_say(rig, Tool.INSTALLER, args), "99 FAKE MISUSE: installer ran without the installer lock held")
    var held = rig.lock().try_hold()
    assert_true(Bool(held))
    var bad: List[String] = ["-allowUntrusted", "-pkg", "x.txt", "-target", "/"]
    assert_equal(
        _say(rig, Tool.INSTALLER, bad), "1 installer: Error - the package path specified was invalid: 'x.txt'."
    )
    var path = join(rig.downloads, "other.pkg")
    write_text(path, "not a fake package")
    var other: List[String] = ["-allowUntrusted", "-pkg", path, "-target", "/"]
    assert_equal(_say(rig, Tool.INSTALLER, other), "99 FAKE MISUSE: not a fake package: " + path)
    _ = held^


# Proves a fault that writes a file leaves it, and one whose file cannot be written is a tool that could not run. Catches a fault
# that changes nothing of the host, or one that hides its own failure.
def test_a_fault_that_writes_a_file_leaves_it_and_one_that_cannot_is_a_spawn_error() raises:
    var rig = Rig("edge-faults")
    var target = join(rig.base, "made-by-a-fault")
    rig.mac.fault(Tool.LAUNCHCTL, ["enable"], Fault.make_file(target))
    _ = rig.mac.run(Tool.LAUNCHCTL, ["enable", "system/svc"], 5)
    assert_equal(read_text(target), "x")
    rig.mac.fault(Tool.LAUNCHCTL, ["disable"], Fault.make_file(join(rig.base, "no-such-dir/file")))
    var kind = -1
    try:
        _ = rig.mac.run(Tool.LAUNCHCTL, ["disable", "system/svc"], 5)
    except e:
        kind = e.kind
    assert_equal(kind, ToolError.SPAWN)


# Proves a component with no payload is refused by stage as a package of an invalid shape, a snapshot of a host with a fifo says
# so, a refused stage is an error of the rig, and a mode of zero is written as `0`. Catches a package with no payload staged, or
# a snapshot that hides a fifo.
def test_the_fake_macs_packages_and_the_rigs_snapshot_say_what_they_hold() raises:
    var rig = Rig("edge-pkgs")
    var bare = v1()
    bare.has_payload = False
    rig.mac.add(bare^)
    var tried = rig.try_stage(rig.order_run("1.0", BOTH()), "svc-1.0")
    assert_true(Bool(tried.failure))
    assert_true(tried.failure.value().reason() == Reason.MANIFEST_INVALID)
    var refused = False
    try:
        _ = rig.stage(rig.order_run("1.0", BOTH()), "svc-1.0")
    except e:
        refused = String(e).startswith("stage refused: ")
    assert_true(refused)
    rig.mkdir("/Library", 0o755)
    mkfifo(rig.real("/Library/pipe"), 0o600)
    assert_true(rig.snapshot().find("/Library/pipe ").or_else(-1) >= 0)
    assert_true(rig.snapshot().find(" other\n").or_else(-1) >= 0)
    assert_equal(_octal(0), "0")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
