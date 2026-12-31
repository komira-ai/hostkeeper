# =============================================================================
# test_repository_stage_fill.mojo -- the stage of a repository version: what the order's checks, the fill, `target.json` and the
# seal leave when each of them fails.
# =============================================================================
#
# The port of the failure arms of `fill_sealed`, `stage_failed`'s caller and `Repository::stage` of crates/hostkeeper-daemon/src/
# repository.rs (lines 456 to 575) that crates/hostkeeper-daemon/src/repository_tests.rs does not run (it runs the installer's own
# failures and a version on the host for another entry): a sealed version whose `target.json` cannot be read, a fill that leaves
# `target.json` unwritable, a package store that refuses, a packages directory that cannot be opened, a staged tree that cannot be
# sealed, and a pin that is no SHA-256.
#
# Deviations from the Rust:
#   * The fill is a `StageFill` of the test (`Scripted`), not the installer's `stage`, so a stage is run on the host's repository
#     installer parts with no package manager: it leaves what the test says and nothing else. `fill_sealed` is called with the
#     parts of a daemon on a host (`Repository.parts()`).
#   * The Rust `Fill(StageFailure)` always carries its failure; `_reply_of`'s arm for a caller error with no failure in the slot is
#     a Mojo path (the failure is a text through `stage_filled`), and is called here with an empty slot.
#   * A packages directory with a `..` in it is what makes the sealing of a published version fail: its path is no plain one.
#
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.daemon import Sha256Hex
from hostkeeper_config.names import Version
from hostkeeper_hook import Verdict
from hostkeeper_install.repository_outcome import Failure, Reason
from hostkeeper_install.version_fill import CallerError, FillError
from hostkeeper_install.version_fs import HostFs
from hostkeeper_placed.rig import there
from hostkeeper_proto.release import Target
from hostkeeper_steps._sys import join, mkdir, real_path, unlink_if_there, write_private
from hostkeeper_steps.artifact import ArtifactError, Staged

from hostkeeper_daemon.packages import PackageError
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.repository_parts import RepositoryParts
from hostkeeper_daemon.repository_stage import FailureSlot, StageFill, _reply_of, fill_sealed, pin_digest
from hostkeeper_daemon.repository_verdict import StageFailure, StageFetchFailed
from hostkeeper_daemon.target import TargetError, read as read_target, to_json
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_mirror_push import repeat
from hostkeeper_daemon.testing_orders import d


comptime _NO_SPACE = "no space left on the device"


struct Scripted(StageFill, Copyable, Movable):
    """A fill that leaves what its `mode` says: nothing, a directory where `target.json` goes, or the refusal of a package store."""

    comptime NOTHING = 0
    comptime TARGET_IN_THE_WAY = 1
    comptime NO_SPACE = 2
    var mode: Int

    def __init__(out self, mode: Int):
        self.mode = mode

    def fill(self, stage: String) raises StageFailure:
        if self.mode == Self.TARGET_IN_THE_WAY:
            try:
                mkdir(join(stage, "target.json"))
            except e:
                raise StageFailure.installer(Failure(Reason.IO_ERROR, String(e)))
        elif self.mode == Self.NO_SPACE:
            raise StageFailure.of_fetch(PackageError.no_space(_NO_SPACE))


def _staged[P: DaemonPorts, W: StageFill](parts: RepositoryParts[P], entry: Target, var work: W) raises -> Staged:
    """The version of `web` at 1.0.0 staged for `entry`; a stage that is refused is an error of the test."""
    var service = name("web")
    var version = Version.parse("1.0.0")
    var digest = Sha256Hex.parse(d()).value().copy()
    try:
        return fill_sealed(parts, service^, version^, digest^, entry, work^, StageFetchFailed())
    except e:
        raise Error("the stage was refused: " + String(e))


def _error[P: DaemonPorts, W: StageFill](parts: RepositoryParts[P], entry: Target, var work: W) raises -> Reply:
    """The reply a stage of `web` at 1.0.0 ends with; a stage that is accepted is an error of the test."""
    var service = name("web")
    var version = Version.parse("1.0.0")
    var digest = Sha256Hex.parse(d()).value().copy()
    try:
        _ = fill_sealed(parts, service^, version^, digest^, entry, work^, StageFetchFailed())
    except e:
        return e^
    raise Error("the stage was accepted")


# Proves a version that is not on the host is staged, sealed and published with its entry beside it, and one that is there for the
# same entry is found and not filled again: the first stage leaves `web/1.0.0` with a `target.json` that is the entry (its JSON
# equal) and a seal, and answers the real path of the version; the second, with a fill that would refuse, answers the same path.
# Catches a stage that leaves no entry beside the version, or one that fills a version already sealed for the entry.
def test_a_version_is_staged_with_its_entry_beside_it_and_found_the_second_time() raises:
    var farm = StdHost.new("repository-stage-fresh")
    var daemon = farm.daemon()
    var parts = daemon.ctx.repository().parts.copy()
    var entry = farm.entry("web", "1.0.0")
    var staged = _staged(parts, entry, Scripted(Scripted.NOTHING))
    var dir = farm.version_dir("web", "1.0.0")
    assert_equal(staged.dir(), real_path(dir))
    var sealed = read_target(dir)
    assert_true(Bool(sealed), "target.json is beside the version")
    assert_equal(to_json(sealed.value()), to_json(entry))
    assert_true(there(join(farm.packages_dir, "web/1.0.0.seal")), "the version is sealed")
    var again = _staged(parts, entry, Scripted(Scripted.NO_SPACE))
    assert_equal(again.dir(), staged.dir())
    _ = farm.state  # the host's directory goes with its last use: keep it until here


def _read_error(dir: String) raises -> String:
    """The text of the error of reading the `target.json` of `dir`; a file that reads is an error of the test."""
    try:
        _ = read_target(dir)
    except e:
        return String(e)
    raise Error("target.json was read")


# Proves a version on the host sealed for the order's package whose `target.json` cannot be read ends the stage `release_unreadable`
# with the reader's own words: the file is made no entry and the version sealed again (so the digest agrees), and the second stage
# is refused with the text reading the file gives. Catches a version whose entry is unreadable taken for the order's, or its
# failure reported as a change of entry.
def test_a_version_on_the_host_whose_entry_cannot_be_read_is_release_unreadable() raises:
    var farm = StdHost.new("repository-stage-unreadable")
    var daemon = farm.daemon()
    var parts = daemon.ctx.repository().parts.copy()
    var entry = farm.entry("web", "1.0.0")
    _ = _staged(parts, entry, Scripted(Scripted.NOTHING))
    farm.open_up()
    var dir = farm.version_dir("web", "1.0.0")
    _ = unlink_if_there(join(dir, "target.json"))
    write_private(join(dir, "target.json"), String("{").as_bytes())
    farm.seal("web", "1.0.0", d())
    var reply = _error(parts, entry, Scripted(Scripted.NOTHING))
    assert_equal(reply, Reply.refused(Refusal.RELEASE_UNREADABLE, _read_error(dir)))
    _ = farm.state  # the host's directory goes with its last use: keep it until here


# Proves a fill that leaves `target.json` unwritable (a directory is in its place) ends the stage `release_unreadable` and leaves
# no version: the reply is refused with the text of the write's error, which names `target.json`, and `web/1.0.0` is not on the
# host. Catches a stage that publishes a version with no entry beside it.
def test_a_stage_whose_entry_cannot_be_written_publishes_nothing() raises:
    var farm = StdHost.new("repository-stage-unwritable")
    var daemon = farm.daemon()
    var parts = daemon.ctx.repository().parts.copy()
    var reply = _error(parts, farm.entry("web", "1.0.0"), Scripted(Scripted.TARGET_IN_THE_WAY))
    assert_true(reply.kind == Reply.REFUSED, String(reply))
    assert_true(reply.refusal() == Optional(Refusal.RELEASE_UNREADABLE), String(reply))
    assert_true(reply.detail.startswith("target.json"), reply.detail)
    assert_false(there(farm.version_dir("web", "1.0.0")), "no version is published")
    _ = farm.state  # the host's directory goes with its last use: keep it until here


# Proves a package store's refusal while filling is the order's refusal with the store's token and text: a store that has no space
# ends the stage refused with the token of `PackageError.no_space` and its words, and no version is published. Catches a refusal of
# the store taken for a failure of the installer, or one that is dropped.
def test_a_package_store_that_refuses_ends_the_stage_with_its_token() raises:
    var farm = StdHost.new("repository-stage-no-space")
    var daemon = farm.daemon()
    var parts = daemon.ctx.repository().parts.copy()
    var refusal = PackageError.no_space(_NO_SPACE)
    var reply = _error(parts, farm.entry("web", "1.0.0"), Scripted(Scripted.NO_SPACE))
    assert_equal(reply, Reply.refused(refusal.refusal(), String(refusal)))
    assert_false(there(farm.version_dir("web", "1.0.0")), "no version is published")
    _ = farm.state  # the host's directory goes with its last use: keep it until here


# Proves the reply to each way `stage_filled` ends: a caller's error with no failure kept for it is `release_unreadable` with the
# error's text; one with the `target.json` failure kept is `release_unreadable` with that failure's text. Catches a reply that
# drops the caller's text or turns a failure of the entry into a stage failure.
def test_the_reply_to_a_caller_error_is_release_unreadable_with_its_text() raises:
    var farm = StdHost.new("repository-stage-reply")
    var daemon = farm.daemon()
    var parts = daemon.ctx.repository().parts.copy()
    var slot = FailureSlot()
    var error = FillError.of_caller(CallerError("an odd refusal"))
    assert_equal(
        _reply_of(parts, name("web"), error, slot, StageFetchFailed()),
        Reply.refused(Refusal.RELEASE_UNREADABLE, "an odd refusal"),
    )
    var bad = TargetError.invalid("a bad entry")
    slot.put(StageFailure.target_error(bad.copy()))
    assert_equal(
        _reply_of(parts, name("web"), error, slot, StageFetchFailed()),
        Reply.refused(Refusal.RELEASE_UNREADABLE, String(bad)),
    )
    _ = farm.state  # the host's directory goes with its last use: keep it until here


# Proves a packages directory that cannot be opened ends the stage `package_io_error` with the open's own words: the directory is
# not there, nothing is staged, and the host gains no file. Catches a stage that goes on over a packages directory it cannot open.
def test_a_packages_directory_that_cannot_be_opened_is_package_io_error() raises:
    var farm = StdHost.new("repository-stage-no-packages")
    var daemon = farm.daemon()
    var parts = daemon.ctx.repository().parts.copy()
    parts.ports.packages_dir = join(farm.rig.dir.path, "no-such-dir")
    var why = String()
    try:
        _ = HostFs.open(parts.ports.packages_dir, parts.ports.owner)
    except e:
        why = String(e)
    assert_true(why.byte_length() > 0, "the directory opens")
    var reply = _error(parts, farm.entry("web", "1.0.0"), Scripted(Scripted.NOTHING))
    assert_equal(reply, Reply.refused(Refusal.PACKAGE_IO_ERROR, why))
    assert_false(there(parts.ports.packages_dir))
    _ = farm.state  # the host's directory goes with its last use: keep it until here


# Proves a published version that cannot be sealed for the daemon ends the stage `release_unreadable`: reached through a path of
# the packages directory with a `..` in it, the version is published, and the daemon's seal of it refuses a path that is not made
# of plain names, with the words of that refusal. Catches a staged version handed on with no seal the daemon took of it.
def test_a_staged_version_whose_path_is_not_plain_is_release_unreadable() raises:
    var farm = StdHost.new("repository-stage-not-plain")
    var daemon = farm.daemon()
    var parts = daemon.ctx.repository().parts.copy()
    var root = farm.packages_dir
    var alias = root + "/../" + String(root[byte = root.rfind("/").or_else(-1) + 1 :])
    parts.ports.packages_dir = alias
    var reply = _error(parts, farm.entry("web", "1.0.0"), Scripted(Scripted.NOTHING))
    var dir = join(join(alias, "web"), "1.0.0")
    assert_equal(reply, Reply.refused(Refusal.RELEASE_UNREADABLE, String(ArtifactError.untrusted(dir))))
    _ = farm.state  # the host's directory goes with its last use: keep it until here


# Proves the pin of an order is read as a SHA-256 before anything is staged: 64 hexadecimal digits are the digest, upper case kept
# in lower case, and text that is no digest is refused `order_invalid` with the text `the entry's digest is no SHA-256`. Catches a
# stage that goes on with a pin it cannot seal the version for.
def test_a_pin_that_is_no_sha256_is_order_invalid() raises:
    assert_equal(pin_digest(repeat("AB", 32)).as_str(), repeat("ab", 32))
    var reply = Reply.finished(Verdict.succeeded(False), Optional[String]())
    try:
        _ = pin_digest("not a digest")
    except e:
        reply = e^
    assert_equal(reply, Reply.refused(Refusal.ORDER_INVALID, "the entry's digest is no SHA-256"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
