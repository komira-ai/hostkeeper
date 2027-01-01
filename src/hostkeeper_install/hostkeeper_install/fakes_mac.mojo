# =============================================================================
# fakes_mac.mojo -- the fake package and the fake Mac the `macos-pkg` tests run against: `pkgutil`, `installer`, `lsbom` and
# `launchctl` over a scratch host root, an in-memory record store, and a rig that holds a host, a packages directory and a lock
# file, and stages versions as the core does.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/macos_pkg/support/{mod,fake}.rs. A fake package is identified by the content of
# the artifact file, `fake-pkg:<name>`, so the copy `stage` keeps in a version directory maps to the same package as the file
# it was given. Tools receive logical paths (`/Library/...`) for the host and real paths for the files of a version directory;
# the fake maps the first to its scratch root.
#
# Deviations from the Rust: a fault is data (`Fault.output`, `Fault.spawn`, `Fault.timed_out`, `Fault.root_becomes_a_file`),
# not a closure (the one hook of the Rust tests that is not the host root becoming a file is `Fault.make_file` and
# `Fault.remove_file`); an entry's bytes are text; the fake's misuse (an `installer` run without the lock, or with other
# arguments than the installer's) is answered as a run that exits 99 saying `FAKE MISUSE`, where the Rust panics; the host
# modes of a directory it makes are 0755 whatever the umask.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_config.names import ServiceName

from hostkeeper_steps._sys import chmod, rename, unlink_if_there, write_private

from hostkeeper_install._path import insert_sorted
from hostkeeper_install._sys import is_file, join, list_names, lstat, mkdir_mode, mkfifo, symlink
from hostkeeper_install._text import ascii_lower, trim
from hostkeeper_install.fakes_apt_verbs import is_dir, read_text, write_text
from hostkeeper_install.host import Host, Ids, remove_tree
from hostkeeper_install.lock import InstallerLock
from hostkeeper_install.macos_activate import Activated, Replaced
from hostkeeper_install.macos_order import Bounds, Order
from hostkeeper_install.macos_record import PkgRecord, PkgRecordError, PkgRecords
from hostkeeper_install.macos_signers import Fingerprint, Signers
from hostkeeper_install.macos_tree import less
from hostkeeper_install.macos_pkg import MacosInstaller
from hostkeeper_install.outcome import Failure
from hostkeeper_install.tools import Tool, ToolError, ToolOutput, Tools
from hostkeeper_launchd.label import Label

comptime SERVICE = "svc"
"""The service every test installs."""
comptime IDENTIFIER = "dev.svc.server"
"""Its component package's identifier."""
comptime TRUSTED = "signed by a certificate trusted by macOS"
"""The status line of a package signed by a chain the Mac trusts."""


def fp(byte: String) -> String:
    """A fingerprint made of `byte` (two hex digits) repeated."""
    return byte * 32


def fingerprint(hex: String) -> Fingerprint:
    """The fingerprint `hex`, which must be 64 hex digits."""
    return Fingerprint.parse(hex).value().copy()


def leaf() -> String:
    """The leaf certificate every fixture package is signed by, and the host's signer."""
    return fp("3d")


def _spaced(hex: String) -> String:
    var lines = List[String]()
    for half in range(2):
        var pairs = List[String]()
        for n in range(16):
            var at = (half * 16 + n) * 2
            pairs.append(ascii_upper(String(hex[byte=at : at + 2])))
        lines.append("           " + " ".join(pairs) + "\n")
    return lines[0].copy() + lines[1].copy()


def ascii_upper(text: String) -> String:
    var out = List[UInt8]()
    for b in text.as_bytes():
        if b >= UInt8(ord("a")) and b <= UInt8(ord("z")):
            out.append(b - 32)
        else:
            out.append(b)
    return String(unsafe_from_utf8=Span(out))


def signed_output(leaf: String, status: String) -> String:
    """What `pkgutil --check-signature` prints for a package signed by `leaf` under a trusted chain, the leaf first, then an
    intermediate and a root with fingerprints of their own."""
    var rule = "       ------------------------------------------------------------------------\n"
    return (
        'Package "svc.pkg":\n   Status: '
        + status
        + "\n   Certificate Chain:\n    1. Svc Installer\n       Expires: 2030-01-01 00:00:00 +0000\n       SHA256 Fingerprint:\n"
        + _spaced(leaf)
        + rule
        + "    2. Svc Intermediate\n       SHA256 Fingerprint:\n"
        + _spaced(fp("11"))
        + rule
        + "    3. Svc Root\n       SHA256 Fingerprint:\n"
        + _spaced(fp("22"))
        + rule
    )


def job_plist(label: String, program: String, disabled: Optional[Bool] = None) -> String:
    """A job plist: `Label`, `ProgramArguments` of `program`, and `Disabled` when given."""
    var tail = String()
    if disabled:
        if disabled.value():
            tail = "<key>Disabled</key><true/>"
        else:
            tail = "<key>Disabled</key><false/>"
    return (
        '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>Label</key><string>'
        + label
        + "</string><key>ProgramArguments</key><array><string>"
        + program
        + "</string></array>"
        + tail
        + "</dict></plist>\n"
    )


# ---------------------------------------------------------------------------------------------
# The fake package
# ---------------------------------------------------------------------------------------------


struct Content(Copyable, Equatable, Movable):
    """What an entry of a payload is."""

    comptime FILE: Int = 0
    comptime DIR: Int = 1
    comptime LINK: Int = 2
    comptime FIFO: Int = 3
    var kind: Int
    var text: String
    """`FILE`: the bytes as text; `LINK`: the target."""

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    @staticmethod
    def file(text: String) -> Self:
        return Self(Self.FILE, text)

    @staticmethod
    def dir() -> Self:
        return Self(Self.DIR, String())

    @staticmethod
    def link(target: String) -> Self:
        return Self(Self.LINK, target)

    @staticmethod
    def fifo() -> Self:
        return Self(Self.FIFO, String())

    def type_bits(self) -> Int:
        if self.kind == Self.FILE:
            return 0o100000
        if self.kind == Self.DIR:
            return 0o040000
        if self.kind == Self.LINK:
            return 0o120000
        return 0o010000

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Entry(Copyable, Movable):
    """One payload entry: its logical path, content and permission bits, and the permission bits the Bom lists when they are
    not the real ones (`-1`: the real ones)."""

    var path: String
    var content: Content
    var mode: Int
    var bom_mode: Int

    def __init__(out self, path: String, var content: Content, mode: Int, bom_mode: Int = -1):
        self.path = path.copy()
        self.content = content^
        self.mode = mode
        self.bom_mode = bom_mode


struct Install(Copyable, Movable):
    """What `installer` does with a package."""

    comptime NORMAL: Int = 0
    """Installs the payload and records the receipt."""
    comptime FAILS: Int = 1
    """Exits with `code`, printing `stdout` and `stderr`, installing nothing."""
    comptime KEEPS_OLD_RECEIPT: Int = 2
    """Installs the payload, but the receipt keeps what it was."""
    comptime OTHER_BYTES: Int = 3
    """Installs the payload and the receipt, but one file with other bytes."""
    var kind: Int
    var code: Int
    var stdout: String
    var stderr: String
    var path: String
    var bytes: String

    def __init__(out self, kind: Int, code: Int, stdout: String, stderr: String, path: String, bytes: String):
        self.kind = kind
        self.code = code
        self.stdout = stdout.copy()
        self.stderr = stderr.copy()
        self.path = path.copy()
        self.bytes = bytes.copy()

    @staticmethod
    def normal() -> Self:
        return Self(Self.NORMAL, 0, String(), String(), String(), String())

    @staticmethod
    def fails(code: Int, stdout: String, stderr: String) -> Self:
        return Self(Self.FAILS, code, stdout, stderr, String(), String())

    @staticmethod
    def keeps_old_receipt() -> Self:
        return Self(Self.KEEPS_OLD_RECEIPT, 0, String(), String(), String(), String())

    @staticmethod
    def other_bytes(path: String, bytes: String) -> Self:
        return Self(Self.OTHER_BYTES, 0, String(), String(), path, bytes)


struct FakePkg(Copyable, Movable):
    """A package the fake Mac knows."""

    var name: String
    var service: String
    var identifier: String
    var version: String
    var check_code: Int
    """`pkgutil --check-signature`'s exit code."""
    var check_out: String
    """`pkgutil --check-signature`'s standard output."""
    var product: Bool
    var distribution: Optional[String]
    var extras: List[String]
    """Entries a product archive's expansion holds beside its component."""
    var component_extras: List[String]
    """Directories the component's expansion holds beside its `Bom`, `PackageInfo` and `Payload` (`Scripts`)."""
    var script_files: List[String]
    """The files of each directory of `component_extras` (a package's scripts)."""
    var has_payload: Bool
    var package_info: Optional[String]
    var payload: List[Entry]
    var has_lsbom: Bool
    var lsbom_code: Int
    var lsbom_text: String
    var install: Install

    def __init__(out self, service: String, identifier: String, version: String):
        """A signed component package of `service` at `version`: the directories above, the service's directory with its
        program and a `VERSION` file, and the plist of the job named `service`."""
        self.name = service + "-" + version
        self.service = service.copy()
        self.identifier = identifier.copy()
        self.version = version.copy()
        self.check_code = 0
        self.check_out = signed_output(leaf(), TRUSTED)
        self.product = False
        self.distribution = None
        self.extras = List[String]()
        self.component_extras = List[String]()
        self.script_files = ["postinstall"]
        self.has_payload = True
        self.package_info = None
        self.payload = List[Entry]()
        self.has_lsbom = False
        self.lsbom_code = 0
        self.lsbom_text = String()
        self.install = Install.normal()

    @staticmethod
    def standard(service: String, identifier: String, version: String) -> FakePkg:
        var pkg = FakePkg(service, identifier, version)
        var dirs: List[String] = ["/Library", "/Library/Application Support", "/Library/LaunchDaemons"]
        for dir in dirs:
            pkg = pkg.put(dir, Content.dir(), 0o755)
        pkg = pkg.put(pkg.home(), Content.dir(), 0o755)
        pkg = pkg.file(service, "program " + service + " " + version, 0o755)
        pkg = pkg.file("VERSION", version, 0o644)
        return pkg.label(service)

    def home(self) -> String:
        """`/Library/Application Support/<service>`."""
        return "/Library/Application Support/" + self.service

    def path(self, rel: String) -> String:
        """The logical path of `rel` under the service's directory."""
        return self.home() + "/" + rel

    def _at(self, path: String) -> Int:
        for i in range(len(self.payload)):
            if self.payload[i].path == path:
                return i
        return -1

    def put(self, path: String, var content: Content, mode: Int) -> FakePkg:
        var out = self.copy()
        var at = out._at(path)
        if at >= 0:
            out.payload[at] = Entry(path, content^, mode)
            return out^
        var place = 0
        while place < len(out.payload) and less(out.payload[place].path, path):
            place += 1
        out.payload.insert(place, Entry(path, content^, mode))
        return out^

    def file(self, rel: String, text: String, mode: Int) -> FakePkg:
        """A file under the service's directory, with the directories between listed too."""
        var out = self.copy()
        var parts = List[String]()
        for part in rel.split("/"):
            parts.append(String(part))
        for n in range(1, len(parts)):
            var dir = out.path("/".join(parts[:n]))
            if out._at(dir) < 0:
                out = out.put(dir, Content.dir(), 0o755)
        return out.put(out.path(rel), Content.file(text), mode)

    def dir(self, rel: String) -> FakePkg:
        """A directory under the service's directory."""
        return self.put(self.path(rel), Content.dir(), 0o755)

    def label(self, label: String) -> FakePkg:
        """The plist of a job named `label`, disabled, running the service's program."""
        var text = job_plist(label, self.path(self.service), Optional[Bool](True))
        return self.plist(label, text)

    def plist(self, label: String, text: String) -> FakePkg:
        """The plist of `label` with `text` as its content."""
        return self.put("/Library/LaunchDaemons/" + label + ".plist", Content.file(text), 0o644)

    def without(self, path: String) -> FakePkg:
        var out = self.copy()
        var at = out._at(path)
        if at >= 0:
            _ = out.payload.pop(at)
        return out^

    def bom_mode(self, path: String, mode: Int) -> FakePkg:
        """The Bom lists `mode` for `path` where the payload has another."""
        var out = self.copy()
        var at = out._at(path)
        if at >= 0:
            out.payload[at].bom_mode = mode
        return out^

    def with_install(self, install: Install) -> FakePkg:
        var out = self.copy()
        out.install = install.copy()
        return out^

    def with_check(self, code: Int, stdout: String) -> FakePkg:
        var out = self.copy()
        out.check_code = code
        out.check_out = stdout.copy()
        return out^

    def as_product(self) -> FakePkg:
        var out = self.copy()
        out.product = True
        return out^

    def package_info_text(self) -> String:
        """The `PackageInfo` the package carries: its own, or the default of its identity in the form `pkgbuild` writes, with
        its empty `bundle-version`, `relocate` and `scripts`."""
        if self.package_info:
            return self.package_info.value().copy()
        return (
            '<?xml version="1.0" encoding="utf-8"?>\n<pkg-info overwrite-permissions="true" relocatable="false" identifier="'
            + self.identifier
            + '" postinstall-action="none" version="'
            + self.version
            + '" format-version="2" generator-version="InstallCmds-865 (24A335)" install-location="/" auth="root">\n    <payload numberOfFiles="'
            + String(len(self.payload))
            + '" installKBytes="1"/>\n    <bundle-version/>\n    <upgrade-bundle/>\n    <update-bundle/>\n    <atomic-update-bundle/>\n    <strict-identifier/>\n    <relocate/>\n    <scripts/>\n</pkg-info>\n'
        )

    def distribution_text(self) -> String:
        """The `Distribution` of a product archive: its own, or one component selected by default."""
        if self.distribution:
            return self.distribution.value().copy()
        var id = self.identifier
        return (
            '<?xml version="1.0" encoding="utf-8"?>\n<installer-gui-script minSpecVersion="1"><pkg-ref id="'
            + id
            + '"/><options customize="never" require-scripts="false"/><choices-outline><line choice="default"><line choice="'
            + id
            + '"/></line></choices-outline><choice id="default"/><choice id="'
            + id
            + '" visible="false"><pkg-ref id="'
            + id
            + '"/></choice><pkg-ref id="'
            + id
            + '" version="'
            + self.version
            + '" onConclusion="none">#'
            + self.name
            + ".pkg</pkg-ref></installer-gui-script>\n"
        )

    def receipt_files(self) -> List[String]:
        """The files a receipt of this package lists: the payload's files and links, relative."""
        var out = List[String]()
        for entry in self.payload:
            if entry.content.kind == Content.FILE or entry.content.kind == Content.LINK:
                out.append(String(entry.path[byte=1:]))
        return out^


# ---------------------------------------------------------------------------------------------
# The fake Mac
# ---------------------------------------------------------------------------------------------


struct Call(Copyable, Equatable, Movable):
    """One tool run, as the fake saw it."""

    var tool: Tool
    var args: List[String]

    def __init__(out self, tool: Tool, var args: List[String]):
        self.tool = tool
        self.args = args^

    def __eq__(self, other: Self) -> Bool:
        return self.tool == other.tool and self.args == other.args

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Fault(Copyable, Movable):
    """What a faulty tool does instead of answering."""

    comptime OUTPUT: Int = 0
    comptime SPAWN: Int = 1
    comptime TIMED_OUT: Int = 2
    comptime ROOT_BECOMES_A_FILE: Int = 3
    """Makes the host root a file, then answers as the tool does: every later look at the host fails with `ENOTDIR`, which
    is no "not found"."""
    comptime MAKE_FILE: Int = 4
    """Writes the file `path` (a change of the host between two steps), then answers as the tool does."""
    comptime REMOVE_FILE: Int = 5
    """Removes the file `path`, then answers as the tool does."""
    var kind: Int
    var code: Int
    var stdout: String
    var stderr: String
    var path: String

    def __init__(out self, kind: Int, code: Int, stdout: String, stderr: String, path: String):
        self.kind = kind
        self.code = code
        self.stdout = stdout.copy()
        self.stderr = stderr.copy()
        self.path = path.copy()

    @staticmethod
    def output(code: Int, stdout: String, stderr: String) -> Self:
        return Self(Self.OUTPUT, code, stdout, stderr, String())

    @staticmethod
    def spawn() -> Self:
        return Self(Self.SPAWN, 0, String(), String(), String())

    @staticmethod
    def timed_out() -> Self:
        return Self(Self.TIMED_OUT, 0, String(), String(), String())

    @staticmethod
    def root_becomes_a_file() -> Self:
        return Self(Self.ROOT_BECOMES_A_FILE, 0, String(), String(), String())

    @staticmethod
    def make_file(path: String) -> Self:
        return Self(Self.MAKE_FILE, 0, String(), String(), path)

    @staticmethod
    def remove_file(path: String) -> Self:
        return Self(Self.REMOVE_FILE, 0, String(), String(), path)


struct _Rule(Copyable, Movable):
    var tool: Tool
    var prefix: List[String]
    var skip: Int
    var remaining: Int
    var fault: Fault

    def __init__(out self, tool: Tool, var prefix: List[String], skip: Int, remaining: Int, var fault: Fault):
        self.tool = tool
        self.prefix = prefix^
        self.skip = skip
        self.remaining = remaining
        self.fault = fault^


struct FakeReceipt(Copyable, Equatable, Movable):
    """A receipt the fake keeps: the identifier, the version, the install prefix (always `/`) and the files, relative."""

    var identifier: String
    var version: String
    var files: List[String]

    def __init__(out self, identifier: String, version: String, var files: List[String]):
        self.identifier = identifier.copy()
        self.version = version.copy()
        self.files = files^

    def __eq__(self, other: Self) -> Bool:
        return self.identifier == other.identifier and self.version == other.version and self.files == other.files

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct _MacState(Movable):
    var pkgs: List[FakePkg]
    var receipts: List[FakeReceipt]
    var calls: List[Call]
    var rules: List[_Rule]
    var enabled_labels: List[String]
    var enabled_values: List[Bool]
    var ids: Ids

    def __init__(out self, ids: Ids):
        self.pkgs = List[FakePkg]()
        self.receipts = List[FakeReceipt]()
        self.calls = List[Call]()
        self.rules = List[_Rule]()
        self.enabled_labels = List[String]()
        self.enabled_values = List[Bool]()
        self.ids = Ids(ids.root, ids.wheel, ids.admin)


def _mkdir_p(path: String) raises:
    """Creates `path` and the directories above it that are missing, each 0755 whatever the umask."""
    if is_dir(path):
        return
    var cut = path.rfind("/").or_else(-1)
    if cut > 0:
        _mkdir_p(String(path[byte=:cut]))
    _ = mkdir_mode(path, 0o755)
    chmod(path, 0o755)


def _parent_of(path: String) -> String:
    var cut = path.rfind("/").or_else(-1)
    return String(path[byte=:cut])


def put_file(path: String, text: String, mode: Int) raises:
    """A file at `path` with exactly `mode`, a file or link there replaced."""
    _mkdir_p(_parent_of(path))
    _ = unlink_if_there(path)
    write_private(path, text.as_bytes())
    chmod(path, mode)


def _no_receipt(identifier: String) -> ToolOutput:
    return _exit(1, "No receipt for '" + identifier + "' found at '/'.\n")


def _exit(code: Int, stderr: String) -> ToolOutput:
    var err = List[UInt8]()
    err.extend(stderr.as_bytes())
    return ToolOutput(Optional[Int](code), List[UInt8](), err^)


struct FakeMac(Copyable, Movable, Tools):
    """`pkgutil`, `installer`, `lsbom` and `launchctl` over a scratch host root. A handle: its copies share one state."""

    var _root: String
    var _lock_path: String
    var _euid: UInt32
    var _egid: UInt32
    var _s: ArcPointer[_MacState]

    def __init__(out self, root: String, lock_path: String, ids: Ids, euid: UInt32, egid: UInt32):
        self._root = root.copy()
        self._lock_path = lock_path.copy()
        self._euid = euid
        self._egid = egid
        self._s = ArcPointer[_MacState](_MacState(ids))

    def _real(self, logical: String) -> String:
        return join(self._root, String(logical[byte=1:]))

    def set_ids(self, ids: Ids):
        self._s[].ids = Ids(ids.root, ids.wheel, ids.admin)

    def pkg_named(self, name: String) raises -> FakePkg:
        """The package the Mac knows as `name`."""
        for pkg in self._s[].pkgs:
            if pkg.name == name:
                return pkg.copy()
        raise Error("the fake Mac knows no package " + name)

    def add(self, pkg: FakePkg):
        """Teaches the Mac a package."""
        for i in range(len(self._s[].pkgs)):
            if self._s[].pkgs[i].name == pkg.name:
                self._s[].pkgs[i] = pkg.copy()
                return
        self._s[].pkgs.append(pkg.copy())

    def calls(self) -> List[Call]:
        """The tool runs so far."""
        return self._s[].calls.copy()

    def calls_of(self, tool: Tool) -> List[List[String]]:
        """The arguments of each run of `tool`."""
        var out = List[List[String]]()
        for call in self._s[].calls:
            if call.tool == tool:
                out.append(call.args.copy())
        return out^

    def verbs_of(self, tool: Tool) -> List[String]:
        """The first argument of each run of `tool`."""
        var out = List[String]()
        for args in self.calls_of(tool):
            out.append(args[0].copy())
        return out^

    def runs_of(self, tool: Tool, verb: String) -> Int:
        """The runs of `tool` whose first argument is `verb`."""
        var n = 0
        for args in self.calls_of(tool):
            if len(args) > 0 and args[0] == verb:
                n += 1
        return n

    def clear_calls(self):
        self._s[].calls = List[Call]()

    def fault(self, tool: Tool, prefix: List[String], fault: Fault):
        """Makes every run of `tool` whose arguments start with `prefix` end as `fault`."""
        self.fault_nth(tool, prefix, 0, 1 << 30, fault)

    def fault_nth(self, tool: Tool, prefix: List[String], skip: Int, times: Int, fault: Fault):
        """Lets `skip` matching runs pass, then makes the next `times` end as `fault`."""
        self._s[].rules.append(_Rule(tool, prefix.copy(), skip, times, fault.copy()))

    def exit(self, tool: Tool, prefix: List[String], code: Int, stderr: String):
        """Makes the matching runs exit with `code` printing `stderr`."""
        self.fault(tool, prefix, Fault.output(code, String(), stderr))

    def clear_faults(self):
        self._s[].rules = List[_Rule]()

    def receipts(self) -> List[FakeReceipt]:
        return self._s[].receipts.copy()

    def receipt(self, identifier: String) -> Optional[FakeReceipt]:
        for one in self._s[].receipts:
            if one.identifier == identifier:
                return Optional[FakeReceipt](one.copy())
        return None

    def set_receipt(self, identifier: String, version: String, files: List[String]) raises:
        """A receipt of `identifier` as if installed by another package: no files are made."""
        var recorded = FakeReceipt(identifier, version, files.copy())
        self._write_receipt(recorded)
        self._put_receipt(recorded)

    def _put_receipt(self, recorded: FakeReceipt):
        for i in range(len(self._s[].receipts)):
            if self._s[].receipts[i].identifier == recorded.identifier:
                self._s[].receipts[i] = recorded.copy()
                return
        self._s[].receipts.append(recorded.copy())

    def forget(self, identifier: String) raises:
        """`pkgutil --forget` by hand."""
        _ = self._drop_receipt(identifier)

    def _drop_receipt(self, identifier: String) raises -> Bool:
        var kept = List[FakeReceipt]()
        var found = False
        for one in self._s[].receipts:
            if one.identifier == identifier:
                found = True
            else:
                kept.append(one.copy())
        self._s[].receipts = kept^
        _ = unlink_if_there(self._receipt_path(identifier))
        return found

    def enabled(self, label: String) -> Optional[Bool]:
        """Whether `launchctl enable` (true) or `disable` (false) last ran for `label`."""
        for i in range(len(self._s[].enabled_labels)):
            if self._s[].enabled_labels[i] == label:
                return Optional[Bool](self._s[].enabled_values[i])
        return None

    def install_by_hand(self, name: String) raises:
        """`installer -pkg` by hand: installs the package `name` as `installer` does, with no lock asserted and no run
        recorded."""
        self._install_payload(self.pkg_named(name), True)

    def _receipt_path(self, identifier: String) -> String:
        return self._real("/var/db/receipts/" + identifier + ".plist")

    def _write_receipt(self, recorded: FakeReceipt) raises:
        _mkdir_p(_parent_of(self._receipt_path(recorded.identifier)))
        write_text(
            self._receipt_path(recorded.identifier),
            '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>PackageIdentifier</key><string>'
            + recorded.identifier
            + "</string><key>PackageVersion</key><string>"
            + recorded.version
            + "</string><key>InstallPrefixPath</key><string>/</string></dict></plist>\n",
        )

    def _pkg_of(self, file: String) raises -> FakePkg:
        """The package an artifact file names."""
        var text = read_text(file)
        var prefix = "fake-pkg:"
        if not text.startswith(prefix):
            raise Error("not a fake package: " + file)
        return self.pkg_named(trim(String(text[byte=prefix.byte_length() :])))

    def materialize(self, pkg: FakePkg, dir: String) raises:
        """Writes the package's expansion at `dir`, as `pkgutil --expand-full` does."""
        var comp = dir.copy()
        if pkg.product:
            _mkdir_p(dir)
            write_text(join(dir, "Distribution"), pkg.distribution_text())
            for extra in pkg.extras:
                _mkdir_p(join(dir, extra))
            comp = join(dir, pkg.name + ".pkg")
        _mkdir_p(comp)
        write_text(join(comp, "PackageInfo"), pkg.package_info_text())
        write_text(join(comp, "Bom"), "fake-bom:" + pkg.name)
        for extra in pkg.component_extras:
            _mkdir_p(join(comp, extra))
            for file in pkg.script_files:
                write_text(join(join(comp, extra), file), "#!/bin/sh\n")
        if not pkg.has_payload:
            return
        var payload = join(comp, "Payload")
        _mkdir_p(payload)
        for entry in pkg.payload:
            var real = join(payload, String(entry.path[byte=1:]))
            if entry.content.kind == Content.DIR:
                _mkdir_p(real)
            elif entry.content.kind == Content.FILE:
                put_file(real, entry.content.text, entry.mode)
            elif entry.content.kind == Content.LINK:
                _mkdir_p(_parent_of(real))
                symlink(entry.content.text, real)
            else:
                _mkdir_p(_parent_of(real))
                mkfifo(real, entry.mode)
        var at = len(pkg.payload)
        while at > 0:
            at -= 1
            if pkg.payload[at].content.kind == Content.DIR:
                chmod(join(payload, String(pkg.payload[at].path[byte=1:])), pkg.payload[at].mode)

    def bom_listing(self, pkg: FakePkg) -> String:
        """The listing `lsbom -p fmug` prints for the Bom of `pkg`."""
        var ids = self._s[].ids.copy()
        var uid = ids.uid(self._euid)
        var gid = ids.gid(self._egid)
        var out = ".\t40755\t" + String(uid) + "\t" + String(gid) + "\n"
        for entry in pkg.payload:
            var mode = entry.content.type_bits() | (entry.bom_mode if entry.bom_mode >= 0 else entry.mode)
            out += "." + entry.path + "\t" + _octal(mode) + "\t" + String(uid) + "\t" + String(gid) + "\n"
        return out^

    def _install_payload(self, pkg: FakePkg, receipt: Bool) raises:
        """What `installer` puts on the host for `pkg`, and the receipt it records."""
        for entry in pkg.payload:
            var real = self._real(entry.path)
            if entry.content.kind == Content.DIR:
                if lstat(real) is None:
                    _mkdir_p(real)
                    chmod(real, entry.mode)
            elif entry.content.kind == Content.FILE:
                put_file(real, entry.content.text, entry.mode)
            elif entry.content.kind == Content.LINK:
                _mkdir_p(_parent_of(real))
                _ = unlink_if_there(real)
                symlink(entry.content.text, real)
        if pkg.install.kind == Install.OTHER_BYTES:
            write_text(self._real(pkg.install.path), pkg.install.bytes)
        if receipt:
            var recorded = FakeReceipt(pkg.identifier, pkg.version, pkg.receipt_files())
            self._write_receipt(recorded)
            self._put_receipt(recorded)

    def _take_fault(self, tool: Tool, args: List[String]) -> Optional[Fault]:
        for i in range(len(self._s[].rules)):
            ref rule = self._s[].rules[i]
            if rule.tool != tool or rule.remaining == 0 or len(args) < len(rule.prefix):
                continue
            var matches = True
            for k in range(len(rule.prefix)):
                if args[k] != rule.prefix[k]:
                    matches = False
            if not matches:
                continue
            if rule.skip > 0:
                rule.skip -= 1
                continue
            rule.remaining -= 1
            return Optional[Fault](rule.fault.copy())
        return None

    def _pkgutil(self, args: List[String]) raises -> ToolOutput:
        var verb = args[0].copy()
        if verb == "--check-signature":
            var pkg = self._pkg_of(args[1])
            var out = List[UInt8]()
            out.extend(pkg.check_out.as_bytes())
            return ToolOutput(Optional[Int](pkg.check_code), out^, List[UInt8]())
        if verb == "--expand-full":
            self.materialize(self._pkg_of(args[1]), args[2])
            return ToolOutput.success("")
        if verb == "--pkg-info-plist":
            var found = self.receipt(args[1])
            if not found:
                return _no_receipt(args[1])
            return ToolOutput.success(
                '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>pkgid</key><string>'
                + args[1]
                + "</string><key>pkg-version</key><string>"
                + found.value().version
                + "</string><key>volume</key><string>/</string><key>install-location</key><string>/</string></dict></plist>\n"
            )
        if verb == "--file-info-plist":
            var path = args[1].copy()
            var infos = String()
            var any = False
            for one in self._s[].receipts:
                for file in one.files:
                    if "/" + file == path:
                        any = True
                        infos += "<dict><key>pkgid</key><string>" + one.identifier + "</string></dict>"
            var info = String()
            if any:
                info = "<key>path-info</key><array>" + infos + "</array>"
            return ToolOutput.success(
                '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>path</key><string>'
                + path
                + "</string>"
                + info
                + "</dict></plist>\n"
            )
        if verb == "--only-files":
            var found = self.receipt(args[2])
            if not found:
                return _no_receipt(args[2])
            return ToolOutput.success("\n".join(found.value().files) + "\n")
        if verb == "--forget":
            if self._drop_receipt(args[1]):
                return ToolOutput.success("Forgot package '" + args[1] + "' on '/'.\n")
            return _no_receipt(args[1])
        return _exit(99, "FAKE MISUSE: the fake pkgutil does not know " + verb)

    def _installer(self, args: List[String]) raises -> ToolOutput:
        if len(args) != 5 or args[0] != "-allowUntrusted" or args[1] != "-pkg" or args[3] != "-target" or args[4] != "/":
            return _exit(99, "FAKE MISUSE: installer must run with -allowUntrusted -pkg <path> -target /")
        var held = InstallerLock(self._lock_path).try_hold()
        if held:
            return _exit(99, "FAKE MISUSE: installer ran without the installer lock held")
        var pkg_path = args[2].copy()
        if not pkg_path.endswith(".pkg"):
            return _exit(1, "installer: Error - the package path specified was invalid: '" + pkg_path + "'.\n")
        var pkg = self._pkg_of(pkg_path)
        if pkg.install.kind == Install.FAILS:
            var out = List[UInt8]()
            out.extend(pkg.install.stdout.as_bytes())
            var err = List[UInt8]()
            err.extend(pkg.install.stderr.as_bytes())
            return ToolOutput(Optional[Int](pkg.install.code), out^, err^)
        if pkg.install.kind == Install.KEEPS_OLD_RECEIPT:
            self._install_payload(pkg, False)
        else:
            self._install_payload(pkg, True)
        return ToolOutput.success("installer: The install was successful.\n")

    def _lsbom(self, args: List[String]) raises -> ToolOutput:
        if args[0] != "-p" or args[1] != "fmug":
            return _exit(99, "FAKE MISUSE: lsbom must list path, mode, uid, gid")
        var bom = read_text(args[2])
        var name = String(bom[byte="fake-bom:".byte_length() :])
        var pkg = self.pkg_named(name)
        if pkg.has_lsbom:
            var out = List[UInt8]()
            out.extend(pkg.lsbom_text.as_bytes())
            return ToolOutput(Optional[Int](pkg.lsbom_code), out^, List[UInt8]())
        return ToolOutput.success(self.bom_listing(pkg))

    def _launchctl(self, args: List[String]) -> ToolOutput:
        var verb = args[0].copy()
        if verb != "enable" and verb != "disable":
            return _exit(99, "FAKE MISUSE: the fake launchctl does not know " + verb)
        var label = String(args[1][byte="system/".byte_length() :])
        for i in range(len(self._s[].enabled_labels)):
            if self._s[].enabled_labels[i] == label:
                self._s[].enabled_values[i] = verb == "enable"
                return ToolOutput.success("")
        self._s[].enabled_labels.append(label)
        self._s[].enabled_values.append(verb == "enable")
        return ToolOutput.success("")

    def run(self, tool: Tool, args: List[String], deadline_secs: UInt64) raises ToolError -> ToolOutput:
        self._s[].calls.append(Call(tool, args.copy()))
        var fault = self._take_fault(tool, args)
        var joined = " ".join(args)
        if fault:
            var one = fault.take()
            if one.kind == Fault.OUTPUT:
                var out = List[UInt8]()
                out.extend(one.stdout.as_bytes())
                var err = List[UInt8]()
                err.extend(one.stderr.as_bytes())
                return ToolOutput(Optional[Int](one.code), out^, err^)
            if one.kind == Fault.SPAWN:
                raise ToolError.spawn(joined, "no such file")
            if one.kind == Fault.TIMED_OUT:
                raise ToolError.timed_out(joined)
            try:
                if one.kind == Fault.ROOT_BECOMES_A_FILE:
                    rename(self._root, self._root + ".moved")
                    write_text(self._root, "")
                elif one.kind == Fault.MAKE_FILE:
                    write_text(one.path, "x")
                else:
                    _ = unlink_if_there(one.path)
            except e:
                raise ToolError.spawn(joined, String(e))
        try:
            if tool == Tool.PKGUTIL:
                return self._pkgutil(args)
            if tool == Tool.INSTALLER:
                return self._installer(args)
            if tool == Tool.LSBOM:
                return self._lsbom(args)
            return self._launchctl(args)
        except e:
            return _exit(99, "FAKE MISUSE: " + String(e))


def _octal(value: Int) -> String:
    if value == 0:
        return "0"
    var digits = String()
    var rest = value
    while rest > 0:
        var prefixed = chr(ord("0") + rest % 8) + digits
        digits = prefixed^
        rest //= 8
    return digits^
