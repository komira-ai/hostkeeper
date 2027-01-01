# =============================================================================
# xcode_stage.mojo -- the stage of the `xcode` kind: each Xcode of the order fetched, checked and expanded while the Mac still serves.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/xcode/stage.rs (docs/design/maintenance-updates.md, section 2.4 step 1).
# While the Mac still serves, each Xcode of the run's order that is not installed is fetched from the coordinator's store, checked, its
# signature checked, expanded and verified in a staging directory on the volume of `/Applications`, `STAGING`. Nothing is written to
# `/Applications/Xcode-<version>.app`: the move there is the drained host's `cutover`.
#
# For each entry of the order (`Maintain.xcodes`: version, build, size, SHA-256), in order:
#
#  1. Checked. The SHA-256 must be 64 lower-case hex characters (it names the one path the store is read by, `/v1/xcode/<sha256>`,
#     and the entry's staging directory), the version digits and dots and the build letters and digits, each 1 to 16 bytes, the size
#     above 0.
#  2. Passed over when `/Applications/Xcode-<version>.app` is installed with that version and build.
#  3. Re-verified when it is staged already, `<staging>/<sha256>/Xcode.app` (only a verified app is put there): its build and its
#     code signature are checked again (steps 10 and 11); `pkgutil` does not run, since the archive is gone by then.
#  4. Space. Before anything is fetched, the volume must have free, for each entry to fetch, what is left of its archive to fetch and
#     `EXPANSION_FACTOR` times its size for the expansion; short is deferred `free_space_short`.
#  5. Fetched into `<staging>/<sha256>/Xcode.xip` from the store, from the byte the file already holds: a copy an interrupted hook left
#     there is resumed with a range, and so is a connection that broke (cut short, refused, or past its deadline), up to
#     `MAX_FETCH_ATTEMPTS` connections in all. A 404 is `xcode_not_in_store`.
#  6. Size and SHA-256. The file must be exactly the order's size with the order's SHA-256, or it is refused `xcode_archive_mismatch`
#     before `xip` runs.
#  7. Format. An Apple Encrypted Archive (`AEA1`) is deferred `xcode_archive_encrypted`.
#  8. Apple's signature. `/usr/sbin/pkgutil --check-signature <archive>` in `<staging>/<sha256>` must exit 0, and its report must be
#     Apple's own (`xcode_signature`); anything else, or a `pkgutil` that cannot run or is killed, is deferred
#     `xcode_archive_not_apple`.
#  9. Expanded by `xip --expand <archive>` in `<staging>/<sha256>/expand`; the archive is removed after, and the expansion must hold
#     exactly one app.
# 10. Build. The app's `Contents/version.plist` must name the order's version (`CFBundleShortVersionString`) and build
#     (`ProductBuildVersion`).
# 11. Signature. `codesign --verify --deep --strict <app>` must exit 0. The app is then renamed `<staging>/<sha256>/Xcode.app`.
#
# The staging directory is taken only when it is a directory of the process's user (root) that nobody else can read or write; anything
# else in its place is removed without being followed, and the directory made again, mode 0700. Whatever is in the staging directory and
# is not an entry of the order is removed first. An order naming one archive twice is deferred `xcode_order_invalid`. Any step that does
# not succeed is `KindError.deferred` (the host never left service) and the whole staging directory is removed. Each program runs by its
# absolute path with `PROGRAM_PATH` as its environment, killed at its deadline.
#
# Deviations from the Rust:
#   * the programs run through `Programs` (`xcode_programs`), the store through `Store` (`xcode_store`), the free space through
#     `FreeSpace` and the property lists through `Plists`; the clock the Rust stamps its deadlines with is not needed;
#   * the size sums are saturating `UInt64`, not `u128`;
#   * the entry's archive is hashed by `xcode_files.hash_file` over komira's `Sha256` (no cryptography is written here).
#
# Not ported: nothing of the file but `HostStore` (see `xcode_store`).
# =============================================================================

from hostkeeper_install._text import lines, trim
from hostkeeper_proto.agent_maintenance import XcodeEntry
from hostkeeper_release.grammar import is_sha256
from hostkeeper_steps._sys import IoError, join, list_names, lstat, rename

from libc.path_calls import FileKind

from hostkeeper_daemon_maintenance.collect import APPLICATIONS
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.look_mac import FreeSpace
from hostkeeper_daemon_maintenance.look_plist import Plists, string_of
from plist import PlistValue
from hostkeeper_daemon_maintenance.texts import sat_add_u64, sat_sub_u64
from hostkeeper_daemon_maintenance.tool_runner import ToolFailure, ToolOutput
from hostkeeper_daemon_maintenance.xcode_files import (
    REASON_STAGING_FAILED,
    FileSink,
    head_of,
    hash_file,
    is_real_dir,
    is_trusted,
    make_dir,
    open_archive,
    remove_path,
    staging_failed,
)
from hostkeeper_daemon_maintenance.xcode_programs import Programs
from hostkeeper_daemon_maintenance.xcode_signature import parse, verdict
from hostkeeper_daemon_maintenance.xcode_store import GetError, Got, Store, StoreError
from hostkeeper_daemon_maintenance.words import words

comptime STAGING = "/Applications/.hostkeeper-staging"
"""The staging directory, on the volume of `/Applications`, so that the move into place is a rename."""
comptime STORE_PREFIX = "/v1/xcode/"
"""The prefix of the store's path of an archive; the SHA-256 follows."""
comptime ARCHIVE = "Xcode.xip"
"""The name of the archive in an entry's staging directory."""
comptime EXPAND = "expand"
"""The name of the directory `xip` expands into."""
comptime STAGED_APP = "Xcode.app"
"""The name of the verified app in an entry's staging directory."""
comptime XIP = "/usr/bin/xip"
"""The program that expands an archive."""
comptime CODESIGN = "/usr/bin/codesign"
"""The program that checks the expanded app's code signature."""
comptime PKGUTIL = "/usr/sbin/pkgutil"
"""The program that checks Apple's signature on the archive before it is expanded."""
comptime EXPANSION_FACTOR: UInt64 = 3
"""How many times its size an archive's expansion is taken to need free."""
comptime MAX_FETCH_ATTEMPTS: Int = 8
"""The most connections one archive is fetched over, in one stage."""
comptime FETCH_SECS: UInt64 = 4 * 3600
"""Seconds one connection to the store may take: tens of GB over the LAN."""
comptime XIP_SECS: UInt64 = 2 * 3600
"""Seconds `xip --expand` may take."""
comptime PKGUTIL_SECS: UInt64 = 3600
"""Seconds `pkgutil --check-signature` may take."""
comptime CODESIGN_SECS: UInt64 = 3600
"""Seconds `codesign --verify` may take."""
comptime AEA_MAGIC = "AEA1"
"""The first bytes of an Apple Encrypted Archive."""
comptime MAX_NAME: Int = 16
"""The most bytes of a version or a build."""
comptime VERSION_KEY = "CFBundleShortVersionString"
"""The key of the app's version in `Contents/version.plist`."""
comptime BUILD_KEY = "ProductBuildVersion"
"""The key of the app's build in `Contents/version.plist`."""

comptime REASON_ORDER_INVALID = "xcode_order_invalid"
"""An entry of the order whose SHA-256, version, build or size the stage does not take."""
comptime REASON_INSTALLED_UNREADABLE = "xcode_installed_unreadable"
"""The version list of an installed Xcode that could not be read."""
comptime REASON_FREE_SPACE_UNREADABLE = "free_space_unreadable"
"""The free space of the volume of `/Applications` that could not be read."""
comptime REASON_FREE_SPACE_SHORT = "free_space_short"
"""Less free space than the archives to fetch and their expansions need."""
comptime REASON_NOT_IN_STORE = "xcode_not_in_store"
"""An archive the store does not hold (404)."""
comptime REASON_FETCH_FAILED = "xcode_fetch_failed"
"""A read of the store that failed, and was not resumed or could be resumed no more."""
comptime REASON_ARCHIVE_MISMATCH = "xcode_archive_mismatch"
"""An archive whose size or SHA-256 is not the order's."""
comptime REASON_ARCHIVE_ENCRYPTED = "xcode_archive_encrypted"
"""An Apple Encrypted Archive, which the stage does not expand."""
comptime REASON_ARCHIVE_NOT_APPLE = "xcode_archive_not_apple"
"""An archive whose `pkgutil --check-signature` failed or does not report Apple's own signature."""
comptime REASON_EXPAND_FAILED = "xcode_expand_failed"
"""An `xip --expand` that failed, or made other than one app."""
comptime REASON_BUILD_MISMATCH = "xcode_build_mismatch"
"""An app whose version or build is not the order's, or whose version list cannot be read."""
comptime REASON_SIGNATURE_INVALID = "xcode_signature_invalid"
"""An app `codesign --verify` refuses."""


def deferred(reason: String, detail: String) -> KindError:
    """A deferral for `reason`."""
    return KindError.deferred(reason, detail)


def entry_host_dir(entry: XcodeEntry) -> String:
    """The staging directory of `entry`, as the host names it."""
    return String(STAGING) + "/" + entry.sha256


def _is_name(text: String, digits: Bool, dots: Bool, letters: Bool) -> Bool:
    var n = text.byte_length()
    if n < 1 or n > MAX_NAME:
        return False
    for b in text.as_bytes():
        var ok = False
        if (b >= 48 and b <= 57) and (digits or letters):
            ok = True
        if b == 46 and dots:
            ok = True
        if ((b >= 65 and b <= 90) or (b >= 97 and b <= 122)) and letters:
            ok = True
        if not ok:
            return False
    return True


def is_version(text: String) -> Bool:
    """Whether `text` is a version the stage and the apply take: 1 to 16 digits and dots."""
    return _is_name(text, True, True, False)


def is_valid_entry(entry: XcodeEntry) -> Bool:
    """Whether `entry` is one step 1 of the module's header takes."""
    return is_sha256(entry.sha256) and is_version(entry.version) and _is_name(entry.build, False, False, True) and entry.size > 0


def check_entry(entry: XcodeEntry) raises KindError:
    """Step 1 of the module's header."""
    if not is_valid_entry(entry):
        raise deferred(
            String(REASON_ORDER_INVALID),
            "an Xcode of the order has a SHA-256, version, build or size the stage does not take",
        )


struct Ran(Copyable, Movable):
    """How a program ended: its exit code, whether it was killed at its deadline, its output, or why it did not start."""

    var code: Optional[Int]
    var timed_out: Bool
    var stdout: String
    var stderr: String
    var error: Optional[String]

    def __init__(
        out self, code: Optional[Int], timed_out: Bool, stdout: String, stderr: String, error: Optional[String]
    ):
        self.code = code
        self.timed_out = timed_out
        self.stdout = stdout.copy()
        self.stderr = stderr.copy()
        self.error = error.copy()


def run_program[
    P: Programs
](programs: P, program: String, args: List[String], cwd: String, secs: UInt64) -> Ran:
    """Runs `program` with `args` in `cwd`, killed after `secs`."""
    try:
        var out = programs.run(program, args, cwd, secs)
        return Ran(out.code, False, out.stdout_text(), out.stderr_text(), None)
    except failure:
        if failure.kind == ToolFailure.TIMED_OUT:
            return Ran(None, True, String(), String(), None)
        return Ran(None, False, String(), String(), Optional[String](failure.why))


def ended_detail(ran: Ran, what: String) -> String:
    """What to say of the program `what` whose run `ran` did not exit 0: how it ended, then the first line of its standard error
    when it has one."""
    var ended = String("was ended by a signal")
    if ran.timed_out:
        ended = "was killed at its deadline"
    elif ran.code:
        ended = "exited " + String(ran.code.value())
    var all = lines(ran.stderr)
    if len(all) > 0:
        var first = trim(all[0])
        if first.byte_length() > 0:
            return what + " " + ended + ": " + first
    return what + " " + ended


def program_ok(ran: Ran, what: String, reason: String) raises KindError:
    """Fails `reason` unless the program that `ran` exited 0."""
    if ran.error:
        raise deferred(reason, what + " could not start: " + ran.error.value())
    if ran.timed_out or not ran.code or ran.code.value() != 0:
        raise deferred(reason, ended_detail(ran, what))


def _mismatch(entry: XcodeEntry, found: String) -> KindError:
    return deferred(
        String(REASON_ARCHIVE_MISMATCH),
        found + "; the order names " + String(entry.size) + " bytes with SHA-256 " + entry.sha256,
    )


def check_archive(entry: XcodeEntry, path: String) raises KindError:
    """Steps 6 and 7: the archive at `path` is the order's size and SHA-256, and not encrypted."""
    var hashed = hash_file(path)
    # The order's SHA-256 names the order's bytes, so a match is the order's size too.
    if hashed.digest != entry.sha256:
        raise _mismatch(entry, "the archive is " + String(hashed.size) + " bytes with SHA-256 " + hashed.digest)
    var head = head_of(path, 4)
    var magic = String(AEA_MAGIC)
    if len(head) == 4 and head == List[UInt8](magic.as_bytes()):
        raise deferred(
            String(REASON_ARCHIVE_ENCRYPTED),
            "Xcode "
            + entry.version
            + " ("
            + entry.build
            + ") is an Apple Encrypted Archive, which this stage does not expand",
        )


def apps_in(expand: String) raises KindError -> List[String]:
    """The names of the `.app` directories in `expand`, sorted."""
    var names: List[String]
    try:
        names = list_names(expand)
    except e:
        raise staging_failed(expand, "read", e.message)
    var apps = List[String]()
    for i in range(len(names)):
        if names[i].endswith(".app") and is_real_dir(join(expand, names[i])):
            apps.append(names[i].copy())
    return apps^


def not_one_app(count: Int) -> KindError:
    """The refusal of an expansion that made `count` apps, not one."""
    return deferred(String(REASON_EXPAND_FAILED), "xip --expand made " + String(count) + " apps, not one Xcode")


struct Plan:
    """What the stage does with one entry."""

    comptime INSTALLED: Int = 0
    """Installed with its build: nothing."""
    comptime STAGED: Int = 1
    """Staged and verified by an earlier stage: checked again."""
    comptime FETCH: Int = 2
    """Fetched, with `have` bytes of it already on disk."""


struct Planned(Copyable, Movable):
    var plan: Int
    var have: UInt64

    def __init__(out self, plan: Int, have: UInt64):
        self.plan = plan
        self.have = have


def _times_factor(size: UInt64) -> UInt64:
    var out: UInt64 = 0
    for _ in range(Int(EXPANSION_FACTOR)):
        out = sat_add_u64(out, size)
    return out


struct Stage[S: Store, P: Programs, F: FreeSpace, L: Plists](Copyable, Movable):
    """The stage of the `xcode` kind, over its ports."""

    var store: Self.S
    var programs: Self.P
    var space: Self.F
    """The free space of the volume of `/Applications`."""
    var plists: Self.L
    """The property lists of the host's files under `root`."""
    var root: HostRoot

    def __init__(out self, var store: Self.S, var programs: Self.P, var space: Self.F, var plists: Self.L, var root: HostRoot):
        self.store = store^
        self.programs = programs^
        self.space = space^
        self.plists = plists^
        self.root = root^

    def run(self, entries: List[XcodeEntry]) raises KindError:
        """Stages each Xcode of `entries`; on any failure removes the staging directory. `KindError.deferred`, naming the step and
        the entry."""
        if len(entries) == 0:
            return
        try:
            self._stage(entries)
        except failure:
            # What cannot be removed now is removed by the next stage, which removes whatever is not an entry of its order; the
            # deferral says what failed.
            try:
                remove_path(self.root.path(STAGING))
            except:
                pass
            raise failure^

    def _stage(self, entries: List[XcodeEntry]) raises KindError:
        for at in range(len(entries)):
            check_entry(entries[at])
            for earlier in range(at):
                if entries[earlier].sha256 == entries[at].sha256:
                    raise deferred(
                        String(REASON_ORDER_INVALID), "the order names the archive " + entries[at].sha256 + " twice"
                    )
        var staging = self.root.path(STAGING)
        if is_trusted(staging):
            self._remove_others(entries)
        else:
            remove_path(staging)
        var plans = List[Planned]()
        for i in range(len(entries)):
            plans.append(self._plan(entries[i]))
        self._check_space(entries, plans)
        for i in range(len(entries)):
            if plans[i].plan == Plan.STAGED:
                self._verify(entries[i], entry_host_dir(entries[i]) + "/" + String(STAGED_APP))
            elif plans[i].plan == Plan.FETCH:
                self._fetch_and_expand(entries[i], plans[i].have)

    def _entry_dir(self, entry: XcodeEntry) -> String:
        return self.root.path(entry_host_dir(entry))

    def _remove_others(self, entries: List[XcodeEntry]) raises KindError:
        """Removes from the (trusted) staging directory what is not the directory of an entry."""
        var staging = self.root.path(STAGING)
        var names: List[String]
        try:
            names = list_names(staging)
        except e:
            raise staging_failed(staging, "read", e.message)
        for i in range(len(names)):
            var kept = False
            for j in range(len(entries)):
                if names[i] == entries[j].sha256:
                    kept = True
            if not kept:
                remove_path(join(staging, names[i]))

    def _version_matches(self, host_path: String, entry: XcodeEntry, reason: String) raises KindError -> Optional[Bool]:
        """Whether the version list at `host_path` names the entry's version and build; none when there is no list."""
        var found: Optional[PlistValue]
        try:
            found = self.plists.dictionary(host_path)
        except detail:
            raise deferred(reason, detail)
        if not found:
            return None
        var version = string_of(found.value(), VERSION_KEY)
        var build = string_of(found.value(), BUILD_KEY)
        return Optional[Bool](
            Bool(version) and Bool(build) and version.value() == entry.version and build.value() == entry.build
        )

    def _plan(self, entry: XcodeEntry) raises KindError -> Planned:
        """What to do with `entry`: installed, staged, or fetched from what is on disk."""
        var installed = String(APPLICATIONS) + "/Xcode-" + entry.version + ".app/Contents/version.plist"
        var matches = self._version_matches(installed, entry, String(REASON_INSTALLED_UNREADABLE))
        if matches and matches.value():
            return Planned(Plan.INSTALLED, 0)
        var dir = self._entry_dir(entry)
        if is_real_dir(join(dir, STAGED_APP)):
            return Planned(Plan.STAGED, 0)
        # A file an interrupted stage left is resumed; one longer than the archive is not it.
        var have: UInt64 = 0
        try:
            var found = lstat(join(dir, ARCHIVE))
            if found and found.value().kind == FileKind.REGULAR and UInt64(found.value().size) <= entry.size:
                have = UInt64(found.value().size)
        except:
            have = 0
        return Planned(Plan.FETCH, have)

    def _check_space(self, entries: List[XcodeEntry], plans: List[Planned]) raises KindError:
        """Fails `free_space_short` unless the volume has what the entries to fetch need."""
        var needed: UInt64 = 0
        for i in range(len(entries)):
            if plans[i].plan == Plan.FETCH:
                needed = sat_add_u64(needed, sat_add_u64(entries[i].size - plans[i].have, _times_factor(entries[i].size)))
        if needed == 0:
            return
        var free: UInt64
        try:
            free = self.space.free_bytes()
        except detail:
            raise deferred(String(REASON_FREE_SPACE_UNREADABLE), detail)
        if free < needed:
            raise deferred(
                String(REASON_FREE_SPACE_SHORT),
                String(free)
                + " bytes are free on the volume of "
                + String(APPLICATIONS)
                + "; staging needs "
                + String(needed),
            )

    def _fetch_and_expand(self, entry: XcodeEntry, have: UInt64) raises KindError:
        """Steps 5 to 11 of the module's header for `entry`, `have` bytes of whose archive are on disk."""
        var dir = self._entry_dir(entry)
        var staging = self.root.path(STAGING)
        make_dir(staging)
        if not is_trusted(staging):
            raise deferred(
                String(REASON_STAGING_FAILED),
                staging + " is not a directory only this process's user can write",
            )
        make_dir(dir)
        var expand = join(dir, EXPAND)
        remove_path(expand)
        var archive = join(dir, ARCHIVE)
        self.fetch(entry, archive, have)
        check_archive(entry, archive)
        self._check_apple_signature(archive, dir)
        make_dir(expand)
        var ran = run_program(self.programs, XIP, words("--expand", archive), expand, XIP_SECS)
        program_ok(ran, "xip --expand", String(REASON_EXPAND_FAILED))
        remove_path(archive)
        var apps = apps_in(expand)
        if len(apps) != 1:
            raise not_one_app(len(apps))
        var app = join(expand, apps[0])
        self._verify(entry, entry_host_dir(entry) + "/" + String(EXPAND) + "/" + apps[0])
        var staged = join(dir, STAGED_APP)
        try:
            rename(app, staged)
        except e:
            raise staging_failed(app, "rename", e.message)
        remove_path(expand)

    def _check_apple_signature(self, archive: String, cwd: String) raises KindError:
        """Step 8: `pkgutil --check-signature` on `archive`, run in `cwd`, exits 0 and reports Apple's own signature."""
        var ran = run_program(self.programs, PKGUTIL, words("--check-signature", archive), cwd, PKGUTIL_SECS)
        var what = String("pkgutil --check-signature")
        program_ok(ran, what, String(REASON_ARCHIVE_NOT_APPLE))
        try:
            verdict(parse(ran.stdout))
        except why:
            raise deferred(
                String(REASON_ARCHIVE_NOT_APPLE),
                what + " does not report Apple's own signature on the archive: " + String(why),
            )

    def fetch(self, entry: XcodeEntry, archive: String, have0: UInt64) raises KindError:
        """Fetches the archive of `entry` into `archive`, from its byte `have0` on: what the file holds past `have0` (none, or all
        of a file that was not a part of the archive) is cut."""
        var path = String(STORE_PREFIX) + entry.sha256
        var sink = open_archive(archive, have0)
        var have = have0
        var attempts = 0
        while have < entry.size:
            attempts += 1
            var before = sink.given
            var got = Optional[Got]()
            var failure = Optional[StoreError]()
            try:
                got = Optional[Got](self.store.get_from(path, have, entry.size - have, FETCH_SECS, sink))
            except error:
                failure = Optional[StoreError](error^)
            have += sink.given - before
            if got:
                if not got.value().found:
                    raise deferred(String(REASON_NOT_IN_STORE), "the store holds no archive " + path)
                if have != entry.size:
                    raise _mismatch(entry, "the store's archive ended at " + String(have) + " bytes")
                continue
            var error = failure.value().copy()
            if error.kind == StoreError.GET:
                if error.get.kind == GetError.TOO_LONG:
                    raise _mismatch(entry, "the store's archive is " + String(have + error.get.length) + " bytes")
                if error.get.kind == GetError.SINK:
                    raise staging_failed(archive, "write", error.get.text)
                var again = (
                    error.get.kind == GetError.TRUNCATED
                    or error.get.kind == GetError.DEADLINE
                    or error.get.kind == GetError.LINK
                )
                if again and attempts < MAX_FETCH_ATTEMPTS:
                    continue
            raise deferred(
                String(REASON_FETCH_FAILED),
                path + " from byte " + String(have) + ", connection " + String(attempts) + ": " + String(error),
            )
        try:
            sink.sync()
        except e:
            raise staging_failed(archive, "sync", e.message)

    def _verify(self, entry: XcodeEntry, app: String) raises KindError:
        """Steps 10 and 11 for the app at the host's path `app`."""
        var host_path = app + "/Contents/version.plist"
        var found: Optional[PlistValue]
        try:
            found = self.plists.dictionary(host_path)
        except detail:
            raise deferred(String(REASON_BUILD_MISMATCH), detail)
        if not found:
            raise deferred(String(REASON_BUILD_MISMATCH), host_path + " is missing")
        var version = string_of(found.value(), VERSION_KEY)
        var build = string_of(found.value(), BUILD_KEY)
        if not version or not build or version.value() != entry.version or build.value() != entry.build:
            var seen_version = String("<none>")
            if version:
                seen_version = version.value()
            var seen_build = String("<none>")
            if build:
                seen_build = build.value()
            raise deferred(
                String(REASON_BUILD_MISMATCH),
                "the app is Xcode "
                + seen_version
                + " ("
                + seen_build
                + "); the order names Xcode "
                + entry.version
                + " ("
                + entry.build
                + ")",
            )
        var ran = run_program(
            self.programs,
            CODESIGN,
            words("--verify", "--deep", "--strict", self.root.path(app)),
            self.root.path(STAGING),
            CODESIGN_SECS,
        )
        program_ok(ran, "codesign --verify", String(REASON_SIGNATURE_INVALID))
