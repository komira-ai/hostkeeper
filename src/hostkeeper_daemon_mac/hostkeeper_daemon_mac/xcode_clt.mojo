# =============================================================================
# xcode_clt.mojo -- Apple's Command Line Tools for Xcode on a Mac, looked for and installed headless, as root.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/xcode_clt.rs. A port for each program (`pkgutil`, `xcode-select`, `xcodebuild`,
# `sw_vers` and `softwareupdate`) and a port for the one file the look reads (`FileCheck`).
#
# Look (`CommandLineTools.check`): the tools are present in any of three ways.
#   1. Their receipt: `pkgutil --pkg-info=com.apple.pkg.CLTools_Executables` exits 0, and its `version:` line is the version. Then
#      `xcode-select -p` must exit 0; when it does not, `xcode-select --switch /Library/Developer/CommandLineTools` and
#      `xcode-select -p` again must both exit 0.
#   2. With no receipt (any other exit of `pkgutil`), the tools on disk: the compiler `CLANG` is a file and `xcode-select -p` exits
#      0. The version is empty, since no receipt names it.
#   3. With no receipt and no compiler there, a ready Xcode: the directory `xcode-select -p` names ends with
#      `.app/Contents/Developer`, `xcodebuild -license check` and `xcodebuild -checkFirstLaunchStatus` exit 0, and `xcodebuild
#      -version` exits 0; its first line (`Xcode 16.1`) is the version.
# Anything else is absent.
#
# Install (`CommandLineTools.install`): the marker file `INSTALL_MARKER` is made, never through a link and never truncating a file that
# is there, which makes `softwareupdate` offer the tools; `softwareupdate --list` names them in `* Label: ` lines, as `Command Line
# Tools for Xcode-<version>` or `Command Line Tools for Xcode <version>-<version>` (the last version being the tools'); the label of
# the highest version is installed with `softwareupdate --install <label>`; the marker is removed whatever happened after it was made
# (a removal that fails is said, not an error of the install); then the look must find the tools.
#
# An error names the step, its exit code and the first line of the program's standard error. A listing that exits non-zero, or that
# names no label of the tools, fails with a reason that also says what the Mac was offered: the macOS version and build (`sw_vers`),
# the first line of the listing's standard output and of its standard error that is not blank, and every label that holds `Command
# Line Tools` in any case or, with none, every label it listed; each part cut to its own bound, and the whole to
# `MAX_PREREQUISITE_REASON`.
#
# Deviations from the Rust:
#   * The five programs are one type parameter (`T: Launchctl`, six fields): the host's are `LaunchctlProcess`es of different
#     programs and deadlines, the tests' are `FakeLaunchctl`s. The deadlines are seconds, as `tool_text` has them.
#   * The log the install says its one error line to is a `Say`. `at_host` is a function, not an associated one.
#   * A label is lower-cased for the search of `command line tools` by ASCII letters alone (the phrase is ASCII).
#   * `MAX_PREREQUISITE_REASON` (256, of hostkeeper_link, which is not ported: step H18) is a constant here.
# Not ported: nothing.
# =============================================================================

from libc.at_calls import OpenFlags, at_cwd, openat

from hostkeeper_daemon_mac.say import Say
from hostkeeper_daemon_mac.tool_run import exit_failure, run, run_ok
from hostkeeper_install._text import ascii_lower, lines, trim
from hostkeeper_launchd.launchctl import Launchctl, LaunchctlOutput, LaunchctlProcess
from hostkeeper_package._sys import stat_follow
from hostkeeper_steps._sys import IoError, unlink
from libc.path_calls import FileKind

comptime PKGUTIL = "/usr/sbin/pkgutil"
"""The tool that reads the installed packages."""
comptime XCODE_SELECT = "/usr/bin/xcode-select"
"""The tool that names the developer directory."""
comptime XCODEBUILD = "/usr/bin/xcodebuild"
"""The tool that answers for the Xcode the developer directory names."""
comptime SW_VERS = "/usr/bin/sw_vers"
"""The tool that names the version and build of macOS."""
comptime SOFTWAREUPDATE = "/usr/sbin/softwareupdate"
"""The tool that lists and installs Apple's updates."""
comptime INSTALL_MARKER = "/tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress"
"""The file whose presence makes `softwareupdate` offer the Command Line Tools."""
comptime DEVELOPER_DIR = "/Library/Developer/CommandLineTools"
"""The developer directory the tools install."""
comptime CLANG = "/Library/Developer/CommandLineTools/usr/bin/clang"
"""The compiler the tools install: a file there means the tools are on disk, receipt or not."""
comptime CLT_PACKAGE = "com.apple.pkg.CLTools_Executables"
"""The package the tools are recorded as."""
comptime LOOK_DEADLINE_SECS: UInt64 = 60
"""The longest `pkgutil`, `xcode-select`, `xcodebuild` and `sw_vers` run."""
comptime LIST_DEADLINE_SECS: UInt64 = 15 * 60
"""The longest `softwareupdate --list` runs."""
comptime INSTALL_DEADLINE_SECS: UInt64 = 2 * 60 * 60
"""The longest `softwareupdate --install` runs."""
comptime MAX_PREREQUISITE_REASON: Int = 256
"""The most bytes of a reason the coordinator reads."""

comptime _XCODE_DEVELOPER = ".app/Contents/Developer"
comptime _LABEL_PREFIX = "Command Line Tools for Xcode"
comptime _TOOLS_WORDS = "command line tools"
comptime _NONE_OFFERED = "softwareupdate --list offered no Command Line Tools for Xcode"
comptime _LINE_MAX = 48
comptime _LABEL_MAX = 64
comptime _VERSION_PART_MAX = 16


struct CommandLineToolsError(Copyable, Equatable, Movable, Writable):
    """Why the tools could not be looked for or installed: the step, and why it failed."""

    var text: String

    def __init__(out self, text: String):
        self.text = text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return self.text != other.text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


trait FileCheck(Copyable, Deinitable, Movable):
    """Says whether a file is there, the one thing the look asks of the file system."""

    def is_file(self, path: String) -> Bool:
        """Whether `path` names a regular file, links followed; False for anything else, and for a path that cannot be read."""
        ...


struct HostFiles(FileCheck, Copyable, Movable):
    """The files of the host itself."""

    def __init__(out self):
        pass

    def is_file(self, path: String) -> Bool:
        try:
            return stat_follow(path).kind == FileKind.REGULAR
        except:
            return False


def _run[T: Launchctl](tool: T, what: String, args: List[String]) raises CommandLineToolsError -> LaunchctlOutput:
    try:
        return run(tool, what, args)
    except e:
        raise CommandLineToolsError(e)


def _run_ok[T: Launchctl](tool: T, what: String, args: List[String]) raises CommandLineToolsError -> String:
    try:
        return run_ok(tool, what, args)
    except e:
        raise CommandLineToolsError(e)


def _words(*words: String) -> List[String]:
    var out = List[String]()
    for word in words:
        out.append(String(word))
    return out^


struct CommandLineTools[T: Launchctl, F: FileCheck](Copyable, Movable):
    """The Command Line Tools of a Mac, over a port for each program."""

    var pkgutil: Self.T
    """`pkgutil`, for the receipt."""
    var xcode_select: Self.T
    """`xcode-select`, for the developer directory and its switch."""
    var xcodebuild: Self.T
    """`xcodebuild`, for the selected Xcode's licence, first launch and version."""
    var sw_vers: Self.T
    """`sw_vers`, for the macOS version and build of a failed listing's reason."""
    var list: Self.T
    """`softwareupdate`, for its list."""
    var install_tool: Self.T
    """`softwareupdate`, for its install."""
    var files: Self.F
    """The files the look asks about (`CLANG`)."""
    var marker: String
    """Where the marker file is made."""

    def __init__(
        out self,
        var pkgutil: Self.T,
        var xcode_select: Self.T,
        var xcodebuild: Self.T,
        var sw_vers: Self.T,
        var list: Self.T,
        var install_tool: Self.T,
        var files: Self.F,
        marker: String,
    ):
        self.pkgutil = pkgutil^
        self.xcode_select = xcode_select^
        self.xcodebuild = xcodebuild^
        self.sw_vers = sw_vers^
        self.list = list^
        self.install_tool = install_tool^
        self.files = files^
        self.marker = marker.copy()

    def check(self) raises CommandLineToolsError -> Optional[String]:
        """The version of the tools when they are present, or none when they are not, as the module says. Fails when a program does
        not run, or the package is installed and no developer directory is selected."""
        var info = _run(self.pkgutil, "pkgutil --pkg-info", _words("--pkg-info=" + String(CLT_PACKAGE)))
        if not info.code or info.code.value() != 0:
            return self._without_receipt()
        var version = version_of(info.stdout_text())
        if self._selected("xcode-select -p"):
            return Optional[String](version^)
        _ = _run_ok(self.xcode_select, "xcode-select --switch", _words("--switch", DEVELOPER_DIR))
        if self._selected("xcode-select -p after its switch"):
            return Optional[String](version^)
        raise CommandLineToolsError("xcode-select -p names no developer directory after its switch")

    def _selected(self, what: String) raises CommandLineToolsError -> Optional[String]:
        """The developer directory `xcode-select -p` names when it exits 0 (the first line of its standard output that is not
        blank), or none when it does not."""
        var output = _run(self.xcode_select, what, _words("-p"))
        if output.code and output.code.value() == 0:
            return Optional[String](first_line(output.stdout_text()))
        return Optional[String]()

    def _without_receipt(self) raises CommandLineToolsError -> Optional[String]:
        """The look of a Mac with no receipt: the tools on disk, or a ready Xcode, as the module says."""
        var on_disk = self.files.is_file(CLANG)
        var directory = self._selected("xcode-select -p")
        if not directory:
            return Optional[String]()
        if on_disk:
            return Optional[String](String())
        if not is_xcode(directory.value()):
            return Optional[String]()
        return self._ready_xcode()

    def _ready_xcode(self) raises CommandLineToolsError -> Optional[String]:
        """The version of the selected Xcode when its licence is accepted and its first launch ran, else none."""
        var license = _run(self.xcodebuild, "xcodebuild -license check", _words("-license", "check"))
        if not license.code or license.code.value() != 0:
            return Optional[String]()
        var launched = _run(self.xcodebuild, "xcodebuild -checkFirstLaunchStatus", _words("-checkFirstLaunchStatus"))
        if not launched.code or launched.code.value() != 0:
            return Optional[String]()
        var version = _run(self.xcodebuild, "xcodebuild -version", _words("-version"))
        if not version.code or version.code.value() != 0:
            return Optional[String]()
        return Optional[String](first_line(version.stdout_text()))

    def install[S: Say](self, say: S) raises CommandLineToolsError -> String:
        """Installs the tools, as the module says, and returns their version. Fails for the first step that fails, or when the look
        after the install does not find the tools."""
        _make_marker(self.marker)
        var failure = Optional[CommandLineToolsError]()
        try:
            self._install_label()
        except e:
            failure = Optional[CommandLineToolsError](e^)
        try:
            unlink(self.marker)
        except error:
            if error.kind != IoError.NOT_FOUND:
                say.say(
                    "error: host prerequisites: the install marker of the Command Line Tools could not be removed: "
                    + String(error)
                )
        if failure:
            raise failure.take()
        var found = self.check()
        if found:
            return found.take()
        raise CommandLineToolsError("the Command Line Tools are not installed after softwareupdate")

    def _install_label(self) raises CommandLineToolsError:
        """`softwareupdate --list` and `softwareupdate --install` of the highest label it names; a listing that exits non-zero or
        names none fails with `listing_reason`."""
        var output = _run(self.list, "softwareupdate --list", _words("--list"))
        var listed = output.stdout_text()
        var head: String
        if output.code and output.code.value() == 0:
            var label = highest_label(listed)
            if label:
                _ = _run_ok(self.install_tool, "softwareupdate --install", _words("--install", label.value()))
                return
            head = String(_NONE_OFFERED)
        else:
            head = exit_failure("softwareupdate --list", output, False)
        raise CommandLineToolsError(listing_reason(head, self._macos(), listed, output.stderr_text()))

    def _macos(self) -> String:
        """`macOS <version> <build>` from `sw_vers`, `?` for a part it does not name, or `macOS unknown` when it does not run or
        exits non-zero."""
        try:
            var output = run(self.sw_vers, "sw_vers", List[String]())
            if output.code and output.code.value() == 0:
                var text = output.stdout_text()
                return "macOS " + sw_vers_value(text, "ProductVersion") + " " + sw_vers_value(text, "BuildVersion")
        except:
            pass
        return "macOS unknown"


def at_host() -> CommandLineTools[LaunchctlProcess, HostFiles]:
    """The steps over the Mac's own programs, each bounded by its deadline, its own files, and the marker `INSTALL_MARKER`."""
    return CommandLineTools[LaunchctlProcess, HostFiles](
        LaunchctlProcess(PKGUTIL, LOOK_DEADLINE_SECS * 1000),
        LaunchctlProcess(XCODE_SELECT, LOOK_DEADLINE_SECS * 1000),
        LaunchctlProcess(XCODEBUILD, LOOK_DEADLINE_SECS * 1000),
        LaunchctlProcess(SW_VERS, LOOK_DEADLINE_SECS * 1000),
        LaunchctlProcess(SOFTWAREUPDATE, LIST_DEADLINE_SECS * 1000),
        LaunchctlProcess(SOFTWAREUPDATE, INSTALL_DEADLINE_SECS * 1000),
        HostFiles(),
        INSTALL_MARKER,
    )


def _make_marker(path: String) raises CommandLineToolsError:
    """Makes the marker at `path` through no link: a regular file that is there already is used as it is (it is opened, never
    truncated or written, so a hard link a local user put there to another file changes nothing of that file). Anything else there is
    refused by the open itself: a link (`O_NOFOLLOW`), a directory, and a pipe or a socket (`O_NONBLOCK`, so that the open never waits
    for a reader). Its removal after the install takes away the name alone."""
    try:
        var fd = openat(
            at_cwd(), path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.NO_FOLLOW | OpenFlags.NONBLOCK, 0o644
        )
        _ = fd^
    except e:
        raise CommandLineToolsError(
            "the install marker " + path + " could not be made: " + String(IoError.os(Int(e.code)))
        )


def version_of(text: String) -> String:
    """The value of the `version:` line of `pkgutil --pkg-info`; empty when there is none."""
    for line in lines(text):
        var t = trim(line)
        if t.startswith("version:"):
            return trim(String(t[byte = String("version:").byte_length() :]))
    return String()


def _labels(listing: String) -> List[String]:
    """The labels of the `* Label: ` lines of `softwareupdate --list`, in its order."""
    var out = List[String]()
    for line in lines(listing):
        var t = trim(line)
        if t.startswith("* Label:"):
            out.append(trim(String(t[byte = String("* Label:").byte_length() :])))
    return out^


def tools_version(label: String) -> Optional[String]:
    """The version of the tools a label names: all that follows `Command Line Tools for Xcode` and a `-`, or, after a space, the last
    of `<version>-<version>`; none for a label of other software or with no version."""
    if not label.startswith(_LABEL_PREFIX):
        return Optional[String]()
    var rest = String(label[byte = String(_LABEL_PREFIX).byte_length() :])
    var version: String
    if rest.startswith("-"):
        version = String(rest[byte=1:])
    elif rest.startswith(" "):
        var tail = String(rest[byte=1:])
        var at = -1
        var bytes = tail.as_bytes()
        for i in range(len(bytes)):
            if bytes[i] == UInt8(ord("-")):
                at = i
        version = tail.copy() if at < 0 else String(tail[byte = at + 1 :])
    else:
        return Optional[String]()
    if version.byte_length() == 0:
        return Optional[String]()
    return Optional[String](version^)


def highest_label(listing: String) -> Optional[String]:
    """The label of the highest version among the labels of the tools in `softwareupdate --list` (`tools_version`); the first of equal
    versions."""
    var best_label = Optional[String]()
    var best_version = String()
    var all = _labels(listing)
    for i in range(len(all)):
        var version = tools_version(all[i])
        if not version:
            continue
        if not best_label or compare_dotted(version.value(), best_version) > 0:
            best_label = Optional[String](all[i].copy())
            best_version = version.value().copy()
    return best_label^


def _parse_u64(text: String) -> Optional[UInt64]:
    """`text` as the digits of a number, as Rust's `u64::parse` takes it (a leading `+` too); none otherwise."""
    var bytes = text.as_bytes()
    var start = 0
    if len(bytes) > 1 and bytes[0] == UInt8(ord("+")):
        start = 1
    if start >= len(bytes):
        return Optional[UInt64]()
    var value: UInt64 = 0
    for i in range(start, len(bytes)):
        if bytes[i] < UInt8(ord("0")) or bytes[i] > UInt8(ord("9")):
            return Optional[UInt64]()
        var digit = UInt64(Int(bytes[i]) - ord("0"))
        if value > (UInt64.max - digit) // 10:
            return Optional[UInt64]()
        value = value * 10 + digit
    return Optional[UInt64](value)


def _compare_bytes(left: String, right: String) -> Int:
    var a = left.as_bytes()
    var b = right.as_bytes()
    var n = min(len(a), len(b))
    for i in range(n):
        if a[i] != b[i]:
            return -1 if a[i] < b[i] else 1
    if len(a) == len(b):
        return 0
    return -1 if len(a) < len(b) else 1


def compare_dotted(left: String, right: String) -> Int:
    """`left` against `right` as dotted versions (-1, 0 or 1): part by part, numbers by value and any other part as text; the
    version with a part more is the higher."""
    var l = left.split(".")
    var r = right.split(".")
    var n = min(len(l), len(r))
    for i in range(n):
        var a = String(l[i])
        var b = String(r[i])
        var order = 0
        var x = _parse_u64(a)
        var y = _parse_u64(b)
        if x and y:
            if x.value() != y.value():
                order = -1 if x.value() < y.value() else 1
        else:
            order = _compare_bytes(a, b)
        if order != 0:
            return order
    if len(l) == len(r):
        return 0
    return -1 if len(l) < len(r) else 1


def first_line(text: String) -> String:
    """The first line of `text` that is not blank, trimmed; empty when there is none."""
    for line in lines(text):
        var t = trim(line)
        if t.byte_length() > 0:
            return t^
    return String()


def cut(text: String, max: Int) -> String:
    """The longest start of `text` of at most `max` bytes that ends at a character boundary."""
    var bytes = text.as_bytes()
    var end = min(len(bytes), max)
    while end > 0 and end < len(bytes) and (Int(bytes[end]) & 0xC0) == 0x80:
        end -= 1
    return String(text[byte=0:end])


def _stream(name: String, text: String) -> String:
    """`<name>: <first line>` of a stream, its first line that is not blank cut to `_LINE_MAX`, or `<name> empty` when it has none."""
    var line = first_line(text)
    if line.byte_length() == 0:
        return name + " empty"
    return name + ": " + cut(line, _LINE_MAX)


def sw_vers_value(text: String, key: String) -> String:
    """The value of the `key:` line of what `sw_vers` wrote, trimmed and cut to `_VERSION_PART_MAX`; `?` when there is none or it is
    empty."""
    for line in lines(text):
        var at = -1
        var bytes = line.as_bytes()
        for i in range(len(bytes)):
            if bytes[i] == UInt8(ord(":")):
                at = i
                break
        if at < 0:
            continue
        if trim(String(line[byte=0:at])) == key:
            var value = cut(trim(String(line[byte = at + 1 :])), _VERSION_PART_MAX)
            if value.byte_length() > 0:
                return value^
            return "?"
    return "?"


def is_xcode(directory: String) -> Bool:
    """Whether the developer directory `directory` is an Xcode's: it ends with `.app/Contents/Developer`, a `/` after it or not."""
    var end = directory.byte_length()
    var bytes = directory.as_bytes()
    while end > 0 and bytes[end - 1] == UInt8(ord("/")):
        end -= 1
    return String(directory[byte=0:end]).endswith(_XCODE_DEVELOPER)


def listing_reason(head: String, macos: String, listing: String, stderr: String) -> String:
    """The reason of a listing that failed: `head` (the step's failure, or the sentence of no tools), then `macos`, the first line of
    `listing` and of `stderr` that is not blank (or that the stream is empty), each cut to `_LINE_MAX`, then the labels that hold
    `command line tools` in any case or, with none, every label listed, in its order, each cut to `_LABEL_MAX`; the whole cut to
    `MAX_PREREQUISITE_REASON` at a character boundary."""
    var reason = head + "; " + macos + "; " + _stream("stdout", listing) + "; " + _stream("stderr", stderr)
    var listed = _labels(listing)
    var tools = List[String]()
    for i in range(len(listed)):
        if ascii_lower(listed[i]).find(_TOOLS_WORDS).or_else(-1) >= 0:
            tools.append(listed[i].copy())
    var name: String
    var quoted: List[String]
    if len(tools) == 0:
        name = "it listed"
        quoted = listed^
    else:
        name = "Command Line Tools labels"
        quoted = tools^
    for index in range(len(quoted)):
        if reason.byte_length() >= MAX_PREREQUISITE_REASON:
            break
        if index == 0:
            reason += "; " + name + ": "
        else:
            reason += "; "
        reason += cut(quoted[index], _LABEL_MAX)
    return cut(reason, MAX_PREREQUISITE_REASON)
