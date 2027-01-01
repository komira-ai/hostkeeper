# =============================================================================
# xcode_check.mojo -- the archive check of the `probe` kind: the Mac checks an Xcode archive the coordinator's store holds, and installs nothing.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/xcode/check.rs (docs/design/maintenance-updates.md; `hk xcode add` and `hk
# xcode verify` from a Linux box, where Apple's tools do not exist).
#
# The order of a probe run names the archive in `Maintain.xcodes`: exactly one entry, valid as the stage (`xcode_stage`) takes entries.
# Without an entry the probe is the plain probe (`probe_kind`) and this module does nothing but remove what an earlier check left.
#
# `prepare`, while the Mac still serves (`ArchiveCheck.prepare`). Whatever is at `CHECK_DIR` (on the volume of `/Applications`) is
# removed without being followed, and the directory made again, mode 0700, empty; it is taken only when it is a directory of the
# process's user that nobody else can read or write. The volume must have free the archive's size and `EXPANSION_FACTOR` times its size
# (`free_space_short`, `free_space_unreadable`). The archive is fetched from the store into `<CHECK_DIR>/Xcode.xip` as the stage fetches
# it (resumed within the one prepare, up to `MAX_FETCH_ATTEMPTS` connections), and its size, SHA-256 and format are checked as the stage
# checks them (`xcode_not_in_store`, `xcode_fetch_failed`, `xcode_archive_mismatch`, `xcode_archive_encrypted`, `xcode_staging_failed`).
# More than one entry, or an entry the stage refuses, is `xcode_order_invalid`. Each failure is `KindError.deferred` and removes
# `CHECK_DIR`.
#
# `cutover`, on the drained Mac (`ArchiveCheck.steps`): the probe's steps are these, each program run as the stage runs its own, each
# output the non-empty lines of its standard output then its standard error, trimmed and joined by `; `, cut to the probe's bound:
#
# 1. `sw_vers` and 2. `uname -sm`, 60 s each, in `CHECK_DIR`: recorded, and never fail the check; `not run: ...` with no exit code
#    when `CHECK_DIR` is not the check's.
# 3. `pkgutil --check-signature <archive>` in `CHECK_DIR`: must exit 0 and report Apple's own signature (`xcode_signature`);
#    `xcode_archive_not_apple` otherwise. Its output is then `APPLE_SIGNED`, or why the report is not Apple's.
# 4. `xip --expand <archive>` in `<CHECK_DIR>/expand`, once the volume still has `EXPANSION_FACTOR` times the archive's size free
#    (`free_space_short` or `free_space_unreadable`, not checked, otherwise): `xcode_expand_failed` on a non-zero exit.
# 5. `app`, no program: the names of the `.app` directories xip made, or `none`; not exactly one is `xcode_expand_failed`.
# 6. `version`, no program: `<CFBundleShortVersionString> <ProductBuildVersion>` of the app's `Contents/version.plist`; a file or key
#    that is not there, or another version or build than the entry's, is `xcode_build_mismatch`; a file that cannot be read is
#    `xcode_staging_failed`, not checked.
# 7. `codesign --verify --deep --strict <app>`: `xcode_signature_invalid` on a non-zero exit.
# 8. `verdict`, always last: `pass` with exit 0; `<reason>: <detail>` with exit 1 for an archive a step refused (the steps after it do
#    not run); with no exit code, `xcode_check_unfinished: <detail>` for a program that did not start, was killed at its deadline or was
#    ended by a signal (its own step has no exit code and says which), `free_space_short: <detail>` or `free_space_unreadable:
#    <detail>` for a volume short of the expansion, `xcode_staging_failed: <detail>` for a file of the check that could not be read,
#    written or made, or an archive that is gone (then no program of steps 3 to 7 runs), or `xcode_order_invalid: <detail>` for an order
#    that does not name one valid archive (the same).
#
# The steps stop at the first refusal of steps 3 to 7. Whatever happened, `CHECK_DIR` is removed after the steps, so the check leaves
# nothing in `/Applications`. A run that ends after the prepare and before the cutover leaves the archive there until the Mac's next
# probe, whose prepare removes it, with an archive or without. It installs nothing: no program of the check is given a password, and
# every file it makes is under `CHECK_DIR`.
#
# Deviations from the Rust:
#   * `ArchiveCheck` implements `probe_kind.ArchiveSteps` (`present` is true); the stage it checks with is `xcode_stage.Stage`;
#   * a program's failure to run is the `Ran` of `run_program` (`error`, `timed_out`, a code of none), from which `_executed` says what the
#     Rust's `execute` says; the step output of a program killed at its deadline names its seconds;
#   * the free space is `FreeSpace.free_bytes` and the sums saturate at 2^64 (the Rust's are `u128`).
#
# Not ported: nothing of the file.
# =============================================================================

from hostkeeper_proto.agent_maintenance import MaintenanceProbeStep, XcodeEntry
from hostkeeper_steps._sys import join, lstat

from libc.path_calls import FileKind, FileStat
from plist import PlistValue

from hostkeeper_daemon_maintenance.collect import APPLICATIONS
from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.look_mac import FreeSpace
from hostkeeper_daemon_maintenance.look_plist import Plists, string_of
from hostkeeper_daemon_maintenance.probe_kind import ArchiveSteps, STEP_DEADLINE_SECS, bounded, joined
from hostkeeper_daemon_maintenance.texts import sat_add_u64
from hostkeeper_daemon_maintenance.words import words
from hostkeeper_daemon_maintenance.xcode_files import is_trusted, make_dir, remove_path, staging_failed
from hostkeeper_daemon_maintenance.xcode_programs import Programs
from hostkeeper_daemon_maintenance.xcode_signature import parse, verdict
from hostkeeper_daemon_maintenance.xcode_stage import (
    ARCHIVE,
    BUILD_KEY,
    CODESIGN,
    CODESIGN_SECS,
    EXPAND,
    EXPANSION_FACTOR,
    PKGUTIL,
    PKGUTIL_SECS,
    REASON_ARCHIVE_NOT_APPLE,
    REASON_BUILD_MISMATCH,
    REASON_EXPAND_FAILED,
    REASON_FREE_SPACE_SHORT,
    REASON_FREE_SPACE_UNREADABLE,
    REASON_ORDER_INVALID,
    REASON_SIGNATURE_INVALID,
    REASON_STAGING_FAILED,
    VERSION_KEY,
    XIP,
    XIP_SECS,
    Ran,
    Stage,
    apps_in,
    check_archive,
    check_entry,
    deferred,
    ended_detail,
    not_one_app,
    run_program,
)
from hostkeeper_daemon_maintenance.xcode_store import Store

comptime CHECK_DIR = "/Applications/.hostkeeper-check"
"""The check's directory, on the volume of `/Applications`: the archive and its expansion, removed after the check."""
comptime SW_VERS = "/usr/bin/sw_vers"
"""The program of step 1."""
comptime UNAME = "/usr/bin/uname"
"""The program of step 2."""
comptime APPLE_SIGNED = "signed Apple Software, its chain ending at Apple Root CA"
"""The output of step 3 for an archive Apple signed."""
comptime PASS = "pass"
"""The output of the verdict of a check no step refused."""
comptime REASON_CHECK_UNFINISHED = "xcode_check_unfinished"
"""A program of the check that did not start, was killed at its deadline or was ended by a signal."""


struct Stop(Copyable, Movable, Writable):
    """Why the steps stopped: an archive a step refused (exit 1), or a check that could not finish (no exit code)."""

    var refused: Bool
    var reason: String
    var detail: String

    def __init__(out self, refused: Bool, reason: String, detail: String):
        self.refused = refused
        self.reason = reason.copy()
        self.detail = detail.copy()

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.reason, ": ", self.detail)


def _not_checked(error: KindError) -> Stop:
    return Stop(False, error.reason, error.detail)


def _refused(error: KindError) -> Stop:
    return Stop(True, error.reason, error.detail)


def _step(name: String, code: Optional[Int32], text: String) -> MaintenanceProbeStep:
    var kept = bounded(text)
    return MaintenanceProbeStep(name, code, kept[0], kept[1])


def _unready(dir: String) -> String:
    return dir + " is not a directory only this process's user can write"


struct Executed(Copyable, Movable):
    """One program of the check: its step, and how it ended (`ran` is none for one that did not finish)."""

    var step: MaintenanceProbeStep
    var ran: Optional[Ran]
    var unfinished: String

    def __init__(out self, var step: MaintenanceProbeStep, var ran: Optional[Ran], unfinished: String):
        self.step = step^
        self.ran = ran^
        self.unfinished = unfinished.copy()


def _one(entries: List[XcodeEntry]) raises KindError -> XcodeEntry:
    """The one entry of an order that names a single archive."""
    if len(entries) != 1:
        raise deferred(
            String(REASON_ORDER_INVALID), "a probe checks one archive; the order names " + String(len(entries))
        )
    check_entry(entries[0])
    return entries[0].copy()


def _last(stopped: Optional[Stop]) -> MaintenanceProbeStep:
    if not stopped:
        return _step("verdict", Optional[Int32](0), String(PASS))
    var stop = stopped.value().copy()
    if stop.refused:
        return _step("verdict", Optional[Int32](1), stop.reason + ": " + stop.detail)
    return _step("verdict", None, stop.reason + ": " + stop.detail)


struct ArchiveCheck[S: Store, P: Programs, F: FreeSpace, L: Plists](ArchiveSteps, Copyable, Movable):
    """The archive check of the probe, over the stage's ports."""

    var stage: Stage[Self.S, Self.P, Self.F, Self.L]

    def __init__(out self, var stage: Stage[Self.S, Self.P, Self.F, Self.L]):
        self.stage = stage^

    def present(self) -> Bool:
        return True

    def prepare(self, xcodes: List[XcodeEntry]) raises KindError:
        """Fetches the archive the order names into `CHECK_DIR` while the Mac still serves; removes what an earlier check left when
        the order names none."""
        if len(xcodes) == 0:
            # A plain probe removes what a check whose run ended before its cutover left; what cannot be removed now is removed by
            # the next probe.
            try:
                remove_path(self.stage.root.path(CHECK_DIR))
            except:
                pass
            return
        try:
            self._fetch(xcodes)
        except failure:
            # What cannot be removed now is removed by the next prepare or the cutover; the deferral says what failed.
            try:
                remove_path(self.stage.root.path(CHECK_DIR))
            except:
                pass
            raise failure^

    def _fetch(self, entries: List[XcodeEntry]) raises KindError:
        var entry = _one(entries)
        var dir = self.stage.root.path(CHECK_DIR)
        remove_path(dir)
        self._space_for(sat_add_u64(entry.size, _times_factor(entry.size)), "the check")
        make_dir(dir)
        if not is_trusted(dir):
            raise deferred(String(REASON_STAGING_FAILED), _unready(dir))
        var archive = join(dir, ARCHIVE)
        self.stage.fetch(entry, archive, 0)
        check_archive(entry, archive)

    def _space_for(self, needed: UInt64, who: String) raises KindError:
        var free: UInt64
        try:
            free = self.stage.space.free_bytes()
        except detail:
            raise deferred(String(REASON_FREE_SPACE_UNREADABLE), String(detail))
        if free < needed:
            raise deferred(
                String(REASON_FREE_SPACE_SHORT),
                String(free)
                + " bytes are free on the volume of "
                + String(APPLICATIONS)
                + "; "
                + who
                + " needs "
                + String(needed),
            )

    def steps(self, xcodes: List[XcodeEntry]) -> List[MaintenanceProbeStep]:
        """The steps that check the archive, in place of the probe's own, and the removal of what `prepare` fetched."""
        var dir = self.stage.root.path(CHECK_DIR)
        var steps = List[MaintenanceProbeStep]()
        if is_trusted(dir):
            steps.append(self._execute("sw_vers", SW_VERS, List[String](), dir, STEP_DEADLINE_SECS).step.copy())
            steps.append(self._execute("uname", UNAME, words("-sm"), dir, STEP_DEADLINE_SECS).step.copy())
        else:
            steps.append(_step("sw_vers", None, "not run: " + _unready(dir)))
            steps.append(_step("uname", None, "not run: " + _unready(dir)))
        var stopped = Optional[Stop]()
        try:
            self._checked(xcodes, steps)
        except stop:
            stopped = Optional[Stop](stop^)
        steps.append(_last(stopped))
        # The steps are the answer; what cannot be removed now is removed by the next prepare.
        try:
            remove_path(dir)
        except:
            pass
        return steps^

    def _checked(self, entries: List[XcodeEntry], mut steps: List[MaintenanceProbeStep]) raises Stop:
        var entry: XcodeEntry
        try:
            entry = _one(entries)
        except error:
            raise _not_checked(error)
        var dir = self.stage.root.path(CHECK_DIR)
        var archive = join(dir, ARCHIVE)
        var expand = join(dir, EXPAND)
        _present(dir, archive)
        self._pkgutil(archive, dir, steps)
        # The archive is on the volume; its expansion needs the rest, which the drain may have taken since the prepare: a volume
        # short of it is the Mac's, not the archive's.
        try:
            self._space_for(_times_factor(entry.size), "the check")
            remove_path(expand)
            make_dir(expand)
        except error:
            raise _not_checked(error)
        var xip = self._execute("xip", XIP, words("--expand", archive), expand, XIP_SECS)
        steps.append(xip.step.copy())
        _exited(xip, "xip --expand", REASON_EXPAND_FAILED)
        var apps: List[String]
        try:
            apps = apps_in(expand)
        except error:
            raise _not_checked(error)
        var names = String("none")
        if len(apps) > 0:
            names = String()
            for i in range(len(apps)):
                if i > 0:
                    names += ", "
                names += apps[i]
        steps.append(_step("app", None, names))
        if len(apps) != 1:
            raise _refused(not_one_app(len(apps)))
        self._version(entry, apps[0], steps)
        var codesign = self._execute(
            "codesign", CODESIGN, words("--verify", "--deep", "--strict", join(expand, apps[0])), dir, CODESIGN_SECS
        )
        steps.append(codesign.step.copy())
        _exited(codesign, "codesign --verify", REASON_SIGNATURE_INVALID)

    def _pkgutil(self, archive: String, cwd: String, mut steps: List[MaintenanceProbeStep]) raises Stop:
        var what = String("pkgutil --check-signature")
        var done = self._execute("pkgutil", PKGUTIL, words("--check-signature", archive), cwd, PKGUTIL_SECS)
        if not done.ran or done.ran.value().code.value() != 0:
            steps.append(done.step.copy())
            _exited(done, what, REASON_ARCHIVE_NOT_APPLE)
        try:
            verdict(parse(done.ran.value().stdout))
        except why:
            var kept = bounded(String(why))
            steps.append(MaintenanceProbeStep("pkgutil", done.step.exit_code, kept[0], kept[1]))
            raise Stop(True, String(REASON_ARCHIVE_NOT_APPLE), what + ": " + String(why))
        steps.append(MaintenanceProbeStep("pkgutil", done.step.exit_code, String(APPLE_SIGNED), False))

    def _version(self, entry: XcodeEntry, app: String, mut steps: List[MaintenanceProbeStep]) raises Stop:
        var host_path = String(CHECK_DIR) + "/" + String(EXPAND) + "/" + app + "/Contents/version.plist"
        var found: Optional[PlistValue]
        try:
            found = self.stage.plists.dictionary(host_path)
        except why:
            steps.append(_step("version", None, String(why)))
            raise Stop(False, String(REASON_STAGING_FAILED), String(why))
        if not found:
            var why = host_path + " is missing"
            steps.append(_step("version", None, why))
            raise Stop(True, String(REASON_BUILD_MISMATCH), why)
        var version = string_of(found.value(), VERSION_KEY)
        var build = string_of(found.value(), BUILD_KEY)
        var output: String
        if version and build:
            output = version.value() + " " + build.value()
        elif not version:
            output = "version.plist has no " + String(VERSION_KEY)
        else:
            output = "version.plist has no " + String(BUILD_KEY)
        steps.append(_step("version", None, output))
        if not (version and build and version.value() == entry.version and build.value() == entry.build):
            raise Stop(
                True,
                String(REASON_BUILD_MISMATCH),
                "the app is Xcode "
                + version.or_else("<none>")
                + " ("
                + build.or_else("<none>")
                + "); the order names Xcode "
                + entry.version
                + " ("
                + entry.build
                + ")",
            )

    def _execute(
        self, name: String, program: String, args: List[String], cwd: String, secs: UInt64
    ) -> Executed:
        var ran = run_program(self.stage.programs, program, args, cwd, secs)
        if ran.error:
            var why = program + " could not start: " + ran.error.value()
            return Executed(_step(name, None, why), None, why)
        if ran.timed_out:
            var why = program + " was killed at its deadline of " + String(secs) + "s"
            return Executed(_step(name, None, why), None, why)
        if not ran.code:
            var why = program + " was ended by a signal"
            return Executed(_step(name, None, why), None, why)
        var text = joined(words(ran.stdout, ran.stderr))
        return Executed(_step(name, Optional[Int32](Int32(ran.code.value())), text), Optional[Ran](ran^), String())


def _times_factor(size: UInt64) -> UInt64:
    var out: UInt64 = 0
    for _ in range(Int(EXPANSION_FACTOR)):
        out = sat_add_u64(out, size)
    return out


def _exited(done: Executed, what: String, reason: String) raises Stop:
    """Ends the steps unless `done` exited 0: not finished when it did not run to its end, refused with `reason` otherwise."""
    if not done.ran:
        raise Stop(False, String(REASON_CHECK_UNFINISHED), done.unfinished)
    if done.ran.value().code.value() != 0:
        raise Stop(True, reason, ended_detail(done.ran.value(), what))


def _present(dir: String, archive: String) raises Stop:
    """Ends the steps unless `dir` is the check's and holds the archive as a file."""
    if not is_trusted(dir):
        raise Stop(False, String(REASON_STAGING_FAILED), _unready(dir))
    var found: Optional[FileStat]
    try:
        found = lstat(archive)
    except e:
        raise _not_checked(staging_failed(archive, "read", e.message))
    if not found:
        raise _not_checked(staging_failed(archive, "read", "no such file or directory"))
    if found.value().kind != FileKind.REGULAR:
        raise Stop(False, String(REASON_STAGING_FAILED), archive + " is not a file")
