# =============================================================================
# testing.mojo -- what the tests of this package stand on: the fixtures and the fakes of the network, of `pkgutil`, `installer` and
# `launchctl`, of the pause and of the log, and the scratch files of a run.
# =============================================================================
#
# The port of crates/hostkeeper-bootstrap/tests/bootstrap/support.rs (`Repo`, `Tool_`, `Pauses`, `World`, `paths_in`,
# `descriptor`, `pointer`, `good_pkgutil`, `pkgutil_output`, `leaf_hex`) and of the plist writers the Rust tests call.
#
# Deviations from the Rust: each fake is a handle whose copies share one state (`ArcPointer`), which a test keeps one of and
# hands the other to the code under test. The pause that runs a closure at each pause is `Pauses.arrive`: at the first pause it
# writes one file, which is what the Rust test's closure did. A binary property list is built by `BinPlist` (komira's `plist`
# writes the XML form only), which writes the few kinds the tests need.
# =============================================================================

from std.memory import ArcPointer

from crypto import hex_lower_array_32, sha256
from libc.process_calls import geteuid

from hostkeeper_install.tools import Tool, ToolError, ToolOutput, Tools
from hostkeeper_package.net import BodyReader, ReadError, Response, Timeouts, Transport
from hostkeeper_package.ports import NetError
from hostkeeper_steps._sys import IoError, chmod, join, lstat, mkdir_p, read_file, write_atomic
from hostkeeper_steps._text import utf8_lossy

from hostkeeper_bootstrap.run import GaveUp, Log, Outcome, Paths, Pause, Ports, run
from hostkeeper_bootstrap.settings import Sources

comptime BASE = "https://repo.example"
"""The repository of the fakes."""
comptime TEAM = "U7RTX4XD3X"
"""The Team ID of the good pkg's signer."""
comptime CA = "3d2a0000000000000000000000000000000000000000000000000000000000aa"
"""The CA hash of the settings."""
comptime VERSION = "1.2.3"
"""The version the pointer names."""
comptime PKG_BYTES = "a signed pkg, as far as the transport knows"
"""The bytes of the pkg."""
comptime DESCRIPTOR_URL = "https://repo.example/hostkeeper-repository.json"
comptime POINTER_URL = "https://repo.example/pkg/hostkeeper/stable.json"
comptime PKG_URL = "https://repo.example/pkg/hostkeeper/1.2.3/hostkeeper-1.2.3-macos-arm64.pkg"


def bytes_of(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    out.extend(text.as_bytes())
    return out^


def repeat(text: String, count: Int) -> String:
    """`text` written `count` times."""
    var out = String()
    for _ in range(count):
        out += text
    return out^


def sha256_hex(bytes: List[UInt8]) -> String:
    """The SHA-256 of `bytes` as lower-case hex."""
    return hex_lower_array_32(sha256(Span(bytes)))


def settings_text(extra: String) -> String:
    """The settings text of a manual install; `extra` is appended (more keys or tables)."""
    return (
        'coordinator = "https://coordinator.example"\nca_sha256 = "'
        + CA
        + '"\nrelease_channel = "'
        + BASE
        + '"\n'
        + extra
    )


def exists(path: String) raises -> Bool:
    """Whether anything, a link included, is at `path`."""
    return Bool(lstat(path))


def read(path: String) raises -> String:
    """The text of the file `path`."""
    return utf8_lossy(Span(read_file(path)))


def mode_of(path: String) raises -> Int:
    """The permission bits of `path`."""
    return lstat(path).value().mode & 0o7777


def write_mode(path: String, text: String, mode: Int) raises:
    """Makes the file `path` with `text` and exactly `mode`, and the directory above it when it is not there."""
    var cut = path.rfind("/").or_else(-1)
    var dir = String(path[byte=:cut])
    var name = String(path[byte = cut + 1 :])
    mkdir_p(dir)
    write_atomic(dir, name, text.as_bytes())
    chmod(path, mode)


def me() -> UInt32:
    """The user a test runs as, which owns every file it makes."""
    return geteuid()


def paths_in(dir: String, extra: String) raises -> Paths:
    """The paths of a run under `dir`, with a fallback settings file holding `settings_text(extra)`."""
    var paths = Paths(
        Sources(join(dir, "managed.plist"), join(dir, "bootstrap.toml"), me()),
        join(dir, "usr/local/bin/hostkeeper"),
        join(dir, "etc/updater/pki/current"),
        join(dir, "etc/hostkeeper"),
        join(dir, "var/bootstrap"),
        join(dir, "Library/hostkeeper/update-account"),
        join(dir, "Library/LaunchDaemons/dev.hostkeeper.hostkeeper.plist"),
    )
    write_mode(paths.sources.fallback, settings_text(extra), 0o600)
    return paths^


def descriptor_json() -> String:
    """The descriptor of a repository with the macos-pkg format."""
    return (
        '{"version":1,"channels":["testing","stable"],'
        '"key":{"keyring":"apt/k.gpg","fingerprints":["CB09CF205649494A92DFC22C70D1F2A25906CB22"]},'
        '"formats":{"apt":{"path":"apt","components":["main"]},'
        '"macos-pkg":{"path":"pkg","platforms":["macos-arm64"],"packages":{"hostkeeper":{"dir":"hostkeeper"}}}}}'
    )


def pointer_json(sha256: String, size: Int) -> String:
    """The pointer of version `VERSION` naming the file with `sha256` and `size`."""
    return (
        '{"version":"'
        + VERSION
        + '","files":{"hostkeeper-'
        + VERSION
        + '-macos-arm64.pkg":{"sha256":"'
        + sha256
        + '","size":'
        + String(size)
        + "}}}"
    )


# ----------------------------------------------------------------------------------------------------------------------
# The network.
# ----------------------------------------------------------------------------------------------------------------------


struct _Served(Copyable, Movable):
    var url: String
    var status: UInt16
    var body: List[UInt8]
    var announced: Optional[UInt64]

    def __init__(out self, url: String, status: UInt16, var body: List[UInt8]):
        self.url = url.copy()
        self.status = status
        self.body = body^
        self.announced = Optional[UInt64]()


struct _RepoState(Movable):
    var served: List[_Served]
    var asked: List[String]
    var down: Bool
    var broken: Bool

    def __init__(out self):
        self.served = List[_Served]()
        self.asked = List[String]()
        self.down = False
        self.broken = False


struct _Reader(BodyReader, Movable):
    var data: List[UInt8]
    var at: Int
    var broken: Bool

    def __init__(out self, var data: List[UInt8], broken: Bool):
        self.data = data^
        self.at = 0
        self.broken = broken

    def read(mut self, max: Int) raises ReadError -> List[UInt8]:
        if self.broken:
            raise ReadError.other()
        var out = List[UInt8]()
        while len(out) < max and self.at < len(self.data):
            out.append(self.data[self.at])
            self.at += 1
        return out^


struct Repo(Transport, Copyable, Movable):
    """A repository that serves each URL's status and body, and remembers what was asked. A URL it serves nothing for answers 404."""

    comptime Body = _Reader

    var _state: ArcPointer[_RepoState]

    def __init__(out self):
        self._state = ArcPointer[_RepoState](_RepoState())

    @staticmethod
    def good() -> Repo:
        """A repository serving a good pkg."""
        var repo = Repo()
        repo.serve(DESCRIPTOR_URL, descriptor_json())
        repo.serve(POINTER_URL, pointer_json(sha256_hex(bytes_of(PKG_BYTES)), PKG_BYTES.byte_length()))
        repo.serve(PKG_URL, PKG_BYTES)
        return repo^

    def serve(self, url: String, body: String):
        """Serves `body` with status 200 at `url`."""
        self.serve_bytes(url, bytes_of(body))

    def serve_bytes(self, url: String, var body: List[UInt8]):
        """Serves `body` with status 200 at `url`, in place of what was served there."""
        self.remove(url)
        self._state[].served.append(_Served(url, UInt16(200), body^))

    def remove(self, url: String):
        """Serves nothing at `url`."""
        var kept = List[_Served]()
        for item in self._state[].served:
            if item.url != url:
                kept.append(item.copy())
        self._state[].served = kept^

    def announce(self, url: String, length: UInt64):
        """Makes the answer at `url` announce `length` bytes whatever its body holds."""
        for i in range(len(self._state[].served)):
            if self._state[].served[i].url == url:
                self._state[].served[i].announced = Optional[UInt64](length)

    def set_down(self, down: Bool):
        """Makes every request fail to connect."""
        self._state[].down = down

    def set_broken(self, broken: Bool):
        """Makes every body fail to read, and announce no length."""
        self._state[].broken = broken

    def asked(self) -> List[String]:
        """Every URL asked for, in order."""
        return self._state[].asked.copy()

    def open(self, url: String, timeouts: Timeouts) raises NetError -> Response[_Reader]:
        self._state[].asked.append(url.copy())
        if self._state[].down:
            raise NetError.connect()
        if self._state[].broken:
            return Response(UInt16(200), Optional[UInt64](), Optional[String](), Optional[String](), _Reader(List[UInt8](), True))
        var status = UInt16(404)
        var body = List[UInt8]()
        var announced = Optional[UInt64]()
        for item in self._state[].served:
            if item.url == url:
                status = item.status
                body = item.body.copy()
                announced = item.announced
        if not announced:
            announced = Optional[UInt64](UInt64(len(body)))
        return Response(status, announced, Optional[String](), Optional[String](), _Reader(body^, False))


# ----------------------------------------------------------------------------------------------------------------------
# `pkgutil`, `installer` and `launchctl`.
# ----------------------------------------------------------------------------------------------------------------------


def leaf_hex() -> String:
    """The leaf's fingerprint, as `pkgutil` prints it (two lines of 16 bytes) and as the signers file holds it."""
    return "3d2a" + repeat("00", 13) + "aa" + repeat("00", 15) + "bb"


def _hex_words(count: Int) -> String:
    var words = List[String]()
    for _ in range(count):
        words.append("00")
    return " ".join(words)


def pkgutil_output(status: String, leaf: String) -> String:
    """What `pkgutil --check-signature` prints for a pkg signed as `status` and `leaf` say."""
    var first = "3D 2A " + _hex_words(13) + " AA"
    var second = _hex_words(15) + " BB"
    return (
        'Package "hostkeeper.pkg":\n   Status: '
        + status
        + "\n   Signed with a trusted timestamp on: 2026-11-14 10:00:00 +0000\n   Certificate Chain:\n    1. "
        + leaf
        + "\n       Expires: 2031-11-14 10:00:00 +0000\n       SHA256 Fingerprint:\n           "
        + first
        + "\n           "
        + second
        + "\n       ------------------------------------------------------------------------\n    2. Developer ID Certification Authority\n       Expires: 2031-11-14 10:00:00 +0000\n"
    )


def good_pkgutil() -> String:
    """What `pkgutil --check-signature` prints for the good pkg."""
    return pkgutil_output(
        "signed by a developer certificate issued by Apple for distribution",
        "Developer ID Installer: Komira AI, Inc. (" + TEAM + ")",
    )


def exit_output(code: Int, stderr: String) -> ToolOutput:
    """An output that ended with `code` and printed `stderr`."""
    return ToolOutput(Optional[Int](code), List[UInt8](), bytes_of(stderr))


struct Answer(Copyable, Movable):
    """What a scripted tool answers with: an output, or the reason it could not be started."""

    var output: Optional[ToolOutput]
    var why: String

    def __init__(out self, var output: Optional[ToolOutput], why: String):
        self.output = output^
        self.why = why.copy()

    @staticmethod
    def ok(var output: ToolOutput) -> Self:
        return Self(Optional[ToolOutput](output^), String())

    @staticmethod
    def exits(code: Int, stderr: String) -> Self:
        return Self(Optional[ToolOutput](exit_output(code, stderr)), String())

    @staticmethod
    def cannot_start() -> Self:
        return Self(Optional[ToolOutput](), "no such file")


struct ToolCall(Copyable, Movable):
    """One call of a fake tool."""

    var tool: Tool
    var args: List[String]
    var deadline_secs: UInt64

    def __init__(out self, tool: Tool, var args: List[String], deadline_secs: UInt64):
        self.tool = tool
        self.args = args^
        self.deadline_secs = deadline_secs


struct _ToolState(Movable):
    var pkgutil: Answer
    var installer_code: Optional[Int]
    var installer_spawn_fails: Bool
    var prints: List[Answer]
    var enable: Answer
    var bootstrap: Answer
    var calls: List[ToolCall]
    var seen_pkg: List[String]
    var watch: List[String]
    var at_installer: List[List[Optional[String]]]

    def __init__(out self, pkgutil_stdout: String):
        self.pkgutil = Answer.ok(ToolOutput.success(pkgutil_stdout))
        self.installer_code = Optional[Int](0)
        self.installer_spawn_fails = False
        self.prints = List[Answer]()
        self.enable = Answer.ok(ToolOutput.success(String()))
        self.bootstrap = Answer.ok(ToolOutput.success(String()))
        self.calls = List[ToolCall]()
        self.seen_pkg = List[String]()
        self.watch = List[String]()
        self.at_installer = List[List[Optional[String]]]()


struct FakeTools(Tools, Copyable, Movable):
    """`pkgutil`, `installer` and `launchctl`, scripted; every call is recorded. The answers of `launchctl print` come one for each
    call in order; once they are used up, the job is loaded (exit 0)."""

    var _state: ArcPointer[_ToolState]

    def __init__(out self, pkgutil_stdout: String):
        self._state = ArcPointer[_ToolState](_ToolState(pkgutil_stdout))

    @staticmethod
    def good() -> FakeTools:
        return FakeTools(good_pkgutil())

    def set_pkgutil(self, var answer: Answer):
        self._state[].pkgutil = answer^

    def set_installer_code(self, code: Optional[Int]):
        self._state[].installer_code = code

    def set_installer_spawn_fails(self, fails: Bool):
        self._state[].installer_spawn_fails = fails

    def print_answers(self, var answers: List[Answer]):
        """Scripts the answers of the `launchctl print` calls, in order."""
        self._state[].prints = answers^

    def set_enable(self, var answer: Answer):
        self._state[].enable = answer^

    def set_bootstrap(self, var answer: Answer):
        self._state[].bootstrap = answer^

    def watch_path(self, path: String):
        """Has `installer` record the bytes of `path` when it is run: what its postinstall would find."""
        self._state[].watch.append(path.copy())

    def at_installer(self) -> List[List[Optional[String]]]:
        """For each run of `installer`, the text of each watched file, nothing when it is not there."""
        return self._state[].at_installer.copy()

    def seen_pkg(self) -> List[String]:
        """The text of the staged pkg each time `pkgutil` was run."""
        return self._state[].seen_pkg.copy()

    def launchctl_calls(self) -> List[List[String]]:
        """The arguments of each `launchctl` call, in order."""
        var out = List[List[String]]()
        for call in self._state[].calls:
            if call.tool == Tool.LAUNCHCTL:
                out.append(call.args.copy())
        return out^

    def calls(self) -> List[ToolCall]:
        return self._state[].calls.copy()

    def ran(self) -> List[Tool]:
        """The tool of each call, in order."""
        var out = List[Tool]()
        for call in self._state[].calls:
            out.append(call.tool)
        return out^

    def _answer(self, answer: Answer, args: List[String]) raises ToolError -> ToolOutput:
        if answer.output:
            return answer.output.value().copy()
        raise ToolError.spawn(" ".join(args), answer.why)

    def run(self, tool: Tool, args: List[String], deadline_secs: UInt64) raises ToolError -> ToolOutput:
        self._state[].calls.append(ToolCall(tool, args.copy(), deadline_secs))
        if tool == Tool.INSTALLER:
            var seen = List[Optional[String]]()
            for path in self._state[].watch:
                try:
                    seen.append(Optional[String](read(path)))
                except:
                    seen.append(Optional[String]())
            self._state[].at_installer.append(seen^)
        if tool == Tool.LAUNCHCTL:
            if args[0] == "print":
                if len(self._state[].prints) == 0:
                    return ToolOutput.success("system/x = { state = running }")
                var next = self._state[].prints[0].copy()
                var rest = List[Answer]()
                for i in range(1, len(self._state[].prints)):
                    rest.append(self._state[].prints[i].copy())
                self._state[].prints = rest^
                return self._answer(next, args)
            if args[0] == "enable":
                return self._answer(self._state[].enable, args)
            return self._answer(self._state[].bootstrap, args)
        if tool == Tool.PKGUTIL:
            var staged = String()
            try:
                staged = read(args[len(args) - 1])
            except:
                pass
            self._state[].seen_pkg.append(staged^)
            return self._answer(self._state[].pkgutil, args)
        if self._state[].installer_spawn_fails:
            raise ToolError.spawn(" ".join(args), "no such file")
        return ToolOutput(self._state[].installer_code, List[UInt8](), bytes_of("installer: the install failed\n"))


# ----------------------------------------------------------------------------------------------------------------------
# The pause and the log.
# ----------------------------------------------------------------------------------------------------------------------


struct _PauseState(Movable):
    var secs: List[UInt64]
    var arrive_path: String
    var arrive_text: String

    def __init__(out self):
        self.secs = List[UInt64]()
        self.arrive_path = String()
        self.arrive_text = String()


struct Pauses(Pause, Copyable, Movable):
    """A pause that returns at once and remembers its lengths."""

    var _state: ArcPointer[_PauseState]

    def __init__(out self):
        self._state = ArcPointer[_PauseState](_PauseState())

    def arrive(self, path: String, text: String):
        """Writes `text` to `path` (mode 0600) at the first pause: what happens in the world while the bootstrap waits."""
        self._state[].arrive_path = path.copy()
        self._state[].arrive_text = text.copy()

    def pause(self, secs: UInt64):
        self._state[].secs.append(secs)
        if self._state[].arrive_path.byte_length() > 0:
            try:
                write_mode(self._state[].arrive_path, self._state[].arrive_text, 0o600)
            except:
                pass
            self._state[].arrive_path = String()

    def secs(self) -> List[UInt64]:
        return self._state[].secs.copy()


struct MemLog(Log, Copyable, Movable):
    """A log that keeps its lines."""

    var _lines: ArcPointer[List[String]]

    def __init__(out self):
        self._lines = ArcPointer[List[String]](List[String]())

    def line(self, text: String):
        self._lines[].append(text.copy())

    def lines(self) -> List[String]:
        return self._lines[].copy()


struct World(Movable):
    """A run's ports and what they recorded."""

    var repo: Repo
    var tools: FakeTools
    var pauses: Pauses
    var log: MemLog

    def __init__(out self):
        self.repo = Repo.good()
        self.tools = FakeTools.good()
        self.pauses = Pauses()
        self.log = MemLog()

    def run(self, paths: Paths) raises GaveUp -> Outcome:
        return run(paths, Ports(self.repo.copy(), self.tools.copy(), self.pauses.copy(), self.log.copy()))

    def installed(self, paths: Paths) raises -> Outcome:
        """The outcome of a run that ended well."""
        return self.run(paths)

    def gave_up(self, paths: Paths) raises -> GaveUp:
        """What a run that gave up gave up with."""
        var got = Optional[GaveUp]()
        try:
            _ = self.run(paths)
        except e:
            got = Optional[GaveUp](e^)
        return got.take()


# ----------------------------------------------------------------------------------------------------------------------
# Property lists.
# ----------------------------------------------------------------------------------------------------------------------


def plist_xml(body: String) -> String:
    """The XML property list whose top-level dictionary holds `body`."""
    return (
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        '<plist version="1.0">\n<dict>\n'
        + body
        + "</dict>\n</plist>\n"
    )


def plist_entry(key: String, value_xml: String) -> String:
    """One key of a property list's dictionary."""
    return "<key>" + key + "</key>\n" + value_xml + "\n"


def plist_string(text: String) -> String:
    return "<string>" + text + "</string>"


def farm_plist(coordinator: String, extra: String) -> String:
    """The managed preferences with the farm's two values, and `extra` entries after them."""
    return plist_xml(
        plist_entry("coordinator", plist_string(coordinator)) + plist_entry("ca_sha256", plist_string(CA)) + extra
    )


struct BinPlist(Movable):
    """The binary form of a property list, built object by object: one-byte references, two-byte offsets, strings and arrays
    shorter than 15, dictionaries of strings."""

    var objects: List[List[UInt8]]

    def __init__(out self):
        self.objects = List[List[UInt8]]()

    def _add(mut self, var object: List[UInt8]) -> Int:
        self.objects.append(object^)
        return len(self.objects) - 1

    def string(mut self, text: String) -> Int:
        var object = List[UInt8]()
        var n = text.byte_length()
        if n < 15:
            object.append(UInt8(0x50 | n))
        else:
            object.append(UInt8(0x5F))
            object.append(UInt8(0x10))
            object.append(UInt8(n))
        object.extend(text.as_bytes())
        return self._add(object^)

    def uid(mut self, value: Int) -> Int:
        var object = List[UInt8]()
        object.append(UInt8(0x80))
        object.append(UInt8(value))
        return self._add(object^)

    def array(mut self, items: List[Int]) -> Int:
        var object = List[UInt8]()
        object.append(UInt8(0xA0 | len(items)))
        for item in items:
            object.append(UInt8(item))
        return self._add(object^)

    def dict(mut self, keys: List[Int], values: List[Int]) -> Int:
        var object = List[UInt8]()
        object.append(UInt8(0xD0 | len(keys)))
        for key in keys:
            object.append(UInt8(key))
        for value in values:
            object.append(UInt8(value))
        return self._add(object^)

    def render(self, top: Int) -> List[UInt8]:
        var out = bytes_of("bplist00")
        var offsets = List[Int]()
        for object in self.objects:
            offsets.append(len(out))
            out.extend(Span(object))
        var table_at = len(out)
        for offset in offsets:
            out.append(UInt8(offset >> 8))
            out.append(UInt8(offset & 0xFF))
        for _ in range(6):
            out.append(UInt8(0))
        out.append(UInt8(2))
        out.append(UInt8(1))
        for value in [len(self.objects), top, table_at]:
            for shift in range(7, -1, -1):
                out.append(UInt8((value >> (8 * shift)) & 0xFF))
        return out^


def write_bytes_mode(path: String, bytes: List[UInt8], mode: Int) raises:
    """Makes the file `path` with `bytes` and exactly `mode`."""
    var cut = path.rfind("/").or_else(-1)
    var dir = String(path[byte=:cut])
    var name = String(path[byte = cut + 1 :])
    mkdir_p(dir)
    write_atomic(dir, name, Span(bytes))
    chmod(path, mode)
