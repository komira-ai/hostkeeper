# =============================================================================
# fakes_apt_model.mojo -- for tests: the model the scripted package manager (`fakes_apt`) simulates apt, dpkg and dpkg-deb
# on: package files, a repository's index, the host's installed packages, the faults a test injects and the runs it saw.
# =============================================================================
#
# The port of the types of crates/hostkeeper-install/tests/support/apt_fake.rs.
#
# Deviations from the Rust: the bytes of a package model are made unique by random digits (the Rust counts builds with a
# process-wide counter; a fixed digit when there is no entropy), so two models of the same package and version are two files; a `BTreeMap` is a list sorted by key;
# `Sig`, `Health` and `Download` are values with `comptime` constants, as the other enums of this package are; the answer a
# test scripts (`Answer`) is the Rust `Result<ToolOutput, ToolError>` as a value; the faults' busy counts are a dictionary
# by verb.
# =============================================================================

from crypto import hex_lower_array_32, sha256

from hostkeeper_install._sys import random_hex16
from hostkeeper_install.repository_tools import Run, ToolError, ToolOutput


def out(code: Int, stdout: String, stderr: String) -> ToolOutput:
    """A tool's output that exited `code` and printed `stdout` and `stderr`."""
    var o = List[UInt8]()
    o.extend(stdout.as_bytes())
    var e = List[UInt8]()
    e.extend(stderr.as_bytes())
    return ToolOutput(Optional[Int](code), o^, e^, False)


struct Answer(Copyable, Movable):
    """What a scripted run answers: an output, or the failure of the tool to run at all."""

    var failed: Bool
    var result: ToolOutput
    var message: String

    def __init__(out self, failed: Bool, var result: ToolOutput, message: String):
        self.failed = failed
        self.result = result^
        self.message = message.copy()

    @staticmethod
    def output(result: ToolOutput) -> Self:
        """The run ends with `result`."""
        return Self(False, result.copy(), String())

    @staticmethod
    def error(message: String) -> Self:
        """The run cannot be made: `message` is why."""
        return Self(True, ToolOutput(), message)


@fieldwise_init
struct Node(Copyable, Movable):
    """One entry of a package's tree."""

    comptime FILE: Int = 0
    comptime DIR: Int = 1
    comptime LINK: Int = 2
    comptime FIFO: Int = 3
    var kind: Int
    var mode: Int
    """A file's or a directory's permission bits."""
    var text: String
    """A file's text, a link's target."""


struct TreeEntry(Copyable, Movable):
    """A path of a package's tree and what it holds."""

    var path: String
    var node: Node

    def __init__(out self, path: String, var node: Node):
        self.path = path.copy()
        self.node = node^


struct Deb(Copyable, Movable):
    """A package file's model: its control fields, its control members and its tree. Its bytes are unique to the build, so the
    fake finds the model of a file by its content."""

    var package: String
    var version: String
    var arch: String
    var members: List[String]
    """The control members beside `control`."""
    var tree: List[TreeEntry]
    """The tree, sorted by path."""
    var _bytes: List[UInt8]

    def __init__(
        out self,
        package: String,
        version: String,
        arch: String,
        var members: List[String],
        var tree: List[TreeEntry],
        var bytes: List[UInt8],
    ):
        self.package = package.copy()
        self.version = version.copy()
        self.arch = arch.copy()
        self.members = members^
        self.tree = tree^
        self._bytes = bytes^

    @staticmethod
    def new(package: String, version: String, arch: String) -> Deb:
        """A model of `package` at `version` for `arch`, with no file."""
        var serial = String("0")
        try:
            serial = random_hex16()
        except:
            pass
        var bytes = List[UInt8]()
        bytes.extend(("!<arch>\ndeb " + package + " " + version + " " + arch + " #" + serial + "\n").as_bytes())
        return Deb(package, version, arch, List[String](), List[TreeEntry](), bytes^)

    def _put(self, path: String, var node: Node) -> Deb:
        var out = self.copy()
        var at = 0
        while at < len(out.tree) and out.tree[at].path < path:
            at += 1
        if at < len(out.tree) and out.tree[at].path == path:
            out.tree[at] = TreeEntry(path, node^)
        else:
            out.tree.insert(at, TreeEntry(path, node^))
        return out^

    def file(self, path: String, mode: Int, text: String) -> Deb:
        """The model with a file at `path`."""
        return self._put(path, Node(Node.FILE, mode, text))

    def dir(self, path: String, mode: Int) -> Deb:
        """The model with a directory at `path`."""
        return self._put(path, Node(Node.DIR, mode, String()))

    def link(self, path: String, target: String) -> Deb:
        """The model with a link at `path` to `target`."""
        return self._put(path, Node(Node.LINK, 0, target))

    def fifo(self, path: String) -> Deb:
        """The model with a fifo at `path`."""
        return self._put(path, Node(Node.FIFO, 0, String()))

    def member(self, name: String) -> Deb:
        """The model with the control member `name`."""
        var out = self.copy()
        out.members.append(name)
        return out^

    def without(self, path: String) -> Deb:
        """The model without the entry at `path`."""
        var out = self.copy()
        var kept = List[TreeEntry]()
        for entry in self.tree:
            if entry.path != path:
                kept.append(entry.copy())
        out.tree = kept^
        return out^

    def with_package(self, package: String) -> Deb:
        """The model of another package: its file is the same."""
        var out = self.copy()
        out.package = package.copy()
        return out^

    def with_version(self, version: String) -> Deb:
        """The model of another version: its file is the same."""
        var out = self.copy()
        out.version = version.copy()
        return out^

    def with_arch(self, arch: String) -> Deb:
        """The model of another architecture: its file is the same."""
        var out = self.copy()
        out.arch = arch.copy()
        return out^

    def paths(self) -> List[String]:
        """The paths of the tree, sorted."""
        var out = List[String]()
        for entry in self.tree:
            out.append(entry.path)
        return out^

    def bytes(self) -> List[UInt8]:
        """The file's bytes."""
        return self._bytes.copy()

    def size(self) -> UInt64:
        """The file's size in bytes."""
        return UInt64(len(self._bytes))

    def pin(self) -> String:
        """The SHA-256 of the file, lower-case hex."""
        return hex_lower_array_32(sha256(Span(self._bytes)))

    def file_name(self) -> String:
        """The file's name in apt's archives directory."""
        return self.package + "_" + String(self.version.replace(":", "%3a")) + "_" + self.arch + ".deb"


struct Entry(Copyable, Movable):
    """One package version of a repository's index."""

    var package: String
    var version: String
    var arch: String
    var sha256: String
    var size: UInt64
    var filename: Optional[String]
    """The stanza's `Filename`; none leaves the field out."""
    var deb: Deb

    def __init__(
        out self,
        package: String,
        version: String,
        arch: String,
        sha256: String,
        size: UInt64,
        var filename: Optional[String],
        var deb: Deb,
    ):
        self.package = package.copy()
        self.version = version.copy()
        self.arch = arch.copy()
        self.sha256 = sha256.copy()
        self.size = size
        self.filename = filename^
        self.deb = deb^

    @staticmethod
    def of(deb: Deb) -> Entry:
        """The entry that lists `deb`."""
        return Entry(
            deb.package,
            deb.version,
            deb.arch,
            deb.pin(),
            deb.size(),
            Optional[String]("pool/main/" + deb.file_name()),
            deb.copy(),
        )

    def stanza(self) -> String:
        """The entry as a stanza of the index."""
        var filename = String()
        if self.filename:
            filename = "Filename: " + self.filename.value() + "\n"
        return (
            "Package: "
            + self.package
            + "\nVersion: "
            + self.version
            + "\nArchitecture: "
            + self.arch
            + "\nSize: "
            + String(self.size)
            + "\n"
            + filename
            + "SHA256: "
            + self.sha256
            + "\n\n"
        )


@fieldwise_init
struct Sig(Equatable, ImplicitlyCopyable, Movable):
    """How a repository's signature fails."""

    var _value: Int

    comptime NO_PUBKEY = Sig(0)
    """apt before 3.0, gpgv: no key."""
    comptime BAD_SIGNATURE = Sig(1)
    comptime EXPIRED_KEY = Sig(2)
    comptime REVOKED_KEY = Sig(3)
    comptime SQV_MISSING_KEY = Sig(4)
    """apt 3.0, sqv: no key."""
    comptime SQV_MANIPULATED = Sig(5)
    """apt 3.0, sqv: a manipulated message."""
    comptime EXPIRED = Sig(6)
    comptime NO_LONGER_SIGNED = Sig(7)

    @staticmethod
    def all() -> List[Sig]:
        """Every way a signature fails."""
        var out = List[Sig]()
        for i in range(8):
            out.append(Sig(i))
        return out^

    def name(self) -> String:
        var names: List[String] = [
            "NoPubkey",
            "BadSignature",
            "ExpiredKey",
            "RevokedKey",
            "SqvMissingKey",
            "SqvManipulated",
            "Expired",
            "NoLongerSigned",
        ]
        return names[self._value].copy()

    def stderr(self, uri: String) -> String:
        """What apt prints of this failure of the repository at `uri`."""
        var tokens: List[String] = ["NO_PUBKEY", "BADSIG", "EXPKEYSIG", "REVKEYSIG"]
        if self._value < 4:
            var token = tokens[self._value].copy()
            return (
                "Err:1 "
                + uri
                + " stable InRelease\n  The following signatures couldn't be verified: "
                + token
                + " 0123456789ABCDEF\nW: GPG error: "
                + uri
                + " stable InRelease: "
                + token
                + " 0123456789ABCDEF\nE: The repository '"
                + uri
                + " stable InRelease' is not signed.\n"
            )
        if self._value == 4 or self._value == 5:
            var why = String("Missing key 0123456789ABCDEF, which is needed to verify signature.")
            if self._value == 5:
                why = "Message has been manipulated"
            return (
                "Err:1 "
                + uri
                + " stable InRelease\n  Sub-process /usr/bin/sqv returned an error code (1), error message is:\n   "
                + why
                + "\nE: The repository '"
                + uri
                + " stable InRelease' is not signed.\n"
            )
        if self._value == 6:
            return (
                "E: Release file for "
                + uri
                + "/dists/stable/InRelease is expired (invalid since 3d 2h). Updates for this repository will not be"
                " applied.\n"
            )
        return "E: The repository '" + uri + " stable InRelease' is no longer signed.\n"

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value


struct Health(Copyable, Equatable, Movable):
    """What a repository does when it is asked."""

    comptime UP: Int = 0
    comptime UNREACHABLE: Int = 1
    comptime SIGNATURE: Int = 2
    var kind: Int
    var sig: Sig

    def __init__(out self, kind: Int, sig: Sig):
        self.kind = kind
        self.sig = sig

    @staticmethod
    def up() -> Self:
        return Self(Self.UP, Sig.NO_PUBKEY)

    @staticmethod
    def unreachable() -> Self:
        return Self(Self.UNREACHABLE, Sig.NO_PUBKEY)

    @staticmethod
    def signature(sig: Sig) -> Self:
        return Self(Self.SIGNATURE, sig)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.sig == other.sig

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Repo(Copyable, Movable):
    """A repository: how it answers and the versions it lists."""

    var health: Health
    var entries: List[Entry]

    def __init__(out self, var health: Health, var entries: List[Entry]):
        self.health = health^
        self.entries = entries^


@fieldwise_init
struct Download(Equatable, ImplicitlyCopyable, Movable):
    """What a download gives."""

    var _value: Int

    comptime RIGHT = Download(0)
    """The index's bytes."""
    comptime WRONG_BYTES = Download(1)
    """Other bytes than the index's."""
    comptime HASH_FAILURE = Download(2)
    """apt's own `Hash Sum mismatch` failure."""
    comptime UNREACHABLE = Download(3)
    """The repository could not be reached."""
    comptime NO_FILE = Download(4)
    """A success that leaves no package file."""
    comptime TWO_FILES = Download(5)
    """A success that leaves two package files."""
    comptime UNREADABLE = Download(6)
    """A package file the daemon cannot read."""
    comptime NO_ARCHIVES_DIR = Download(7)
    """A success after which the archives directory is gone."""

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value


struct Faults(Copyable, Movable):
    """The faults a test injects."""

    var busy: Dict[String, UInt32]
    """Per verb (`simulate`, `install`, `purge`, `hold` for both of apt-mark's): the tries the package manager's lock is held."""
    var interrupted: Bool
    """dpkg was interrupted before the run."""
    var unmet: Bool
    """The simulation and the install find an unmet dependency."""
    var sim_extra: List[String]
    """Lines the simulation prints beside its own."""
    var script_fails_for: Optional[String]
    """An install of this version fails in a maintainer script (status `iF`)."""
    var leaves: Optional[String]
    """An install that exits 0 and leaves this version."""
    var incomplete: Bool
    """An install that exits 0 and leaves the package half-configured."""
    var noop: Bool
    """An install that exits 0 and leaves no package."""
    var purge_refused: Bool
    """A purge another package's dependency refuses."""
    var download: Download
    var litter: List[String]
    """Directories an update makes in the work directory, beside the lists."""
    var index_as_link: Bool
    """An update leaves the index as a link to the repository's own file, outside the work directory, as apt does for an
    uncompressed index of a `file:` repository."""

    def __init__(out self):
        self.busy = Dict[String, UInt32]()
        self.interrupted = False
        self.unmet = False
        self.sim_extra = List[String]()
        self.script_fails_for = None
        self.leaves = None
        self.incomplete = False
        self.noop = False
        self.purge_refused = False
        self.download = Download.RIGHT
        self.litter = List[String]()
        self.index_as_link = False


struct Inst(Copyable, Equatable, Movable):
    """A package as the host's database holds it."""

    var package: String
    var version: String
    var state: String
    """dpkg's state letter: `i` installed, `F` half-configured."""
    var held: Bool

    def __init__(out self, package: String, version: String, state: String, held: Bool):
        self.package = package.copy()
        self.version = version.copy()
        self.state = state.copy()
        self.held = held

    def __eq__(self, other: Self) -> Bool:
        return (
            self.package == other.package
            and self.version == other.version
            and self.state == other.state
            and self.held == other.held
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct PolicySeen(Copyable, Equatable, Movable):
    """The policy file as a run saw it."""

    var text: String
    var mode: Int

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text and self.mode == other.mode

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Call(Copyable, Movable):
    """One run the fake saw."""

    var run: Run
    var label: String
    var locked: Bool
    """Whether the installer lock was held while it ran."""
    var policy: Optional[PolicySeen]
    """The text of the host root's `usr/sbin/policy-rc.d` and its mode while it ran; `None`: no file, or no host root watched."""

    def __init__(out self, var run: Run, label: String, locked: Bool, var policy: Optional[PolicySeen]):
        self.run = run^
        self.label = label.copy()
        self.locked = locked
        self.policy = policy^


struct Rule(Copyable, Movable):
    """An answer a test scripted to the runs with a label, after `skip` runs that are simulated."""

    var label: String
    var skip: Int
    var answer: Answer

    def __init__(out self, label: String, skip: Int, var answer: Answer):
        self.label = label.copy()
        self.skip = skip
        self.answer = answer^


struct RepoSlot(Copyable, Movable):
    """A repository by its URI."""

    var uri: String
    var repo: Repo

    def __init__(out self, uri: String, var repo: Repo):
        self.uri = uri.copy()
        self.repo = repo^


struct UnitDir(Copyable, Movable):
    """The service manager's unit directory: where it is on disk and how the host names it."""

    var disk: String
    var spelled: String

    def __init__(out self, disk: String, spelled: String):
        self.disk = disk.copy()
        self.spelled = spelled.copy()


struct State(Movable):
    """The model and the record of the runs."""

    var repos: List[RepoSlot]
    var debs: List[Deb]
    var installed: List[Inst]
    """The installed packages, sorted by package."""
    var calls: List[Call]
    var faults: Faults
    var rules: List[Rule]
    var units: Optional[UnitDir]
    var root: Optional[String]
    """The host's root, whose policy file each call records."""

    def __init__(out self):
        self.repos = List[RepoSlot]()
        self.debs = List[Deb]()
        self.installed = List[Inst]()
        self.calls = List[Call]()
        self.faults = Faults()
        self.rules = List[Rule]()
        self.units = None
        self.root = None

    def repo_at(self, uri: String) -> Int:
        """The index of the repository at `uri`, -1 when there is none."""
        for i in range(len(self.repos)):
            if self.repos[i].uri == uri:
                return i
        return -1

    def installed_at(self, package: String) -> Int:
        """The index of `package` among the installed, -1 when it is not."""
        for i in range(len(self.installed)):
            if self.installed[i].package == package:
                return i
        return -1

    def set_installed(mut self, package: String, version: String, state: String, held: Bool):
        """Sets the package as the database holds it."""
        var at = self.installed_at(package)
        if at >= 0:
            self.installed[at] = Inst(package, version, state, held)
            return
        var place = 0
        while place < len(self.installed) and self.installed[place].package < package:
            place += 1
        self.installed.insert(place, Inst(package, version, state, held))

    def remove_installed(mut self, package: String):
        """Drops the package from the database."""
        var kept = List[Inst]()
        for item in self.installed:
            if item.package != package:
                kept.append(item.copy())
        self.installed = kept^
