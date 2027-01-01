# =============================================================================
# macos_payload.mojo -- the payload of a component (packages-repositories.md section 4.7, `stage` steps 5 and 6): its `Bom`, as
# `lsbom -p fmug` lists it, and the expanded payload list the same paths with the same kinds, modes and owners; every entry is
# root's, of group `wheel` or `admin`, with no setuid, setgid or sticky bit, writable by neither group nor others, no device or
# fifo (the sealed tree is walked by checks that trust only those accounts and modes); the paths are the package's own to
# choose. Every `run` label is the plist of its path in the payload, of that `Label`, whose program is a file of the payload.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/macos_pkg/payload.rs.
#
# Deviations from the Rust: a tree is `Tree` of `macos_tree`; an error is one struct with a kind and the Rust `Display` text
# (`Meta`'s `Debug` text is `meta_debug`); `check_with`'s rule (a closure in the Rust, which only the test of `owned` gives
# another) is not ported, `check` applies `owned`; a plist is read with komira's `plist`, whose error text is komira's.
# =============================================================================

from plist import PlistKind, PlistValue, read_plist

from hostkeeper_launchd.label import Label

from hostkeeper_install._sys import join, read_file
from hostkeeper_install.host import GID_ADMIN, GID_WHEEL, Kind, Meta
from hostkeeper_install.macos_tree import Tree, meta_debug


def LSBOM_ARGS() -> List[String]:
    """The arguments of `lsbom` after which the `Bom`'s path comes: path, mode, uid and gid, one entry a line,
    tab-separated."""
    var out = List[String]()
    out.append("-p")
    out.append("fmug")
    return out^


def plist_path(label: Label) -> String:
    """Where a `run` label's plist goes."""
    return "/Library/LaunchDaemons/" + label.as_str() + ".plist"


struct PayloadError(Copyable, Equatable, Movable, Writable):
    """What the payload check found wrong; each is `manifest_invalid`."""

    comptime BAD_LINE: Int = 0
    comptime TWICE: Int = 1
    comptime NOT_IN_PAYLOAD: Int = 2
    comptime NOT_IN_BOM: Int = 3
    comptime DIFFERS: Int = 4
    comptime NOT_ROOT: Int = 5
    comptime GROUP: Int = 6
    comptime MODE: Int = 7
    comptime SPECIAL: Int = 8
    comptime NO_PLIST: Int = 9
    comptime BAD_PLIST: Int = 10
    comptime LABEL: Int = 11
    comptime PROGRAM: Int = 12
    var kind: Int
    """Which refusal this is."""
    var a: String
    """The line, the path or the plist's path."""
    var b: String
    """`NO_PLIST`: the plist's path; `BAD_PLIST`: why; `LABEL`: the label found; `PROGRAM`: the program."""
    var c: String
    """`LABEL`: the label wanted."""
    var n: Int
    """`NOT_ROOT`: the owner; `GROUP`: the group; `MODE`: the mode."""
    var listed: Meta
    var found: Meta

    def __init__(out self, kind: Int, a: String, b: String, c: String, n: Int, listed: Meta, found: Meta):
        self.kind = kind
        self.a = a.copy()
        self.b = b.copy()
        self.c = c.copy()
        self.n = n
        self.listed = listed
        self.found = found

    @staticmethod
    def _plain(kind: Int, a: String, b: String, c: String, n: Int) -> Self:
        var none = Meta(Kind.OTHER, 0, UInt32(0), UInt32(0))
        return Self(kind, a, b, c, n, none, none)

    @staticmethod
    def bad_line(line: String) -> Self:
        return Self._plain(Self.BAD_LINE, line, String(), String(), 0)

    @staticmethod
    def twice(path: String) -> Self:
        return Self._plain(Self.TWICE, path, String(), String(), 0)

    @staticmethod
    def not_in_payload(path: String) -> Self:
        return Self._plain(Self.NOT_IN_PAYLOAD, path, String(), String(), 0)

    @staticmethod
    def not_in_bom(path: String) -> Self:
        return Self._plain(Self.NOT_IN_BOM, path, String(), String(), 0)

    @staticmethod
    def differs(path: String, listed: Meta, found: Meta) -> Self:
        return Self(Self.DIFFERS, path, String(), String(), 0, listed, found)

    @staticmethod
    def not_root(path: String, uid: Int) -> Self:
        return Self._plain(Self.NOT_ROOT, path, String(), String(), uid)

    @staticmethod
    def group(path: String, gid: Int) -> Self:
        return Self._plain(Self.GROUP, path, String(), String(), gid)

    @staticmethod
    def mode(path: String, mode: Int) -> Self:
        return Self._plain(Self.MODE, path, String(), String(), mode)

    @staticmethod
    def special(path: String) -> Self:
        return Self._plain(Self.SPECIAL, path, String(), String(), 0)

    @staticmethod
    def no_plist(label: String, path: String) -> Self:
        return Self._plain(Self.NO_PLIST, label, path, String(), 0)

    @staticmethod
    def bad_plist(path: String, why: String) -> Self:
        return Self._plain(Self.BAD_PLIST, path, why, String(), 0)

    @staticmethod
    def label(path: String, found: String, wanted: String) -> Self:
        return Self._plain(Self.LABEL, path, found, wanted, 0)

    @staticmethod
    def program(path: String, program: String) -> Self:
        return Self._plain(Self.PROGRAM, path, program, String(), 0)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.a == other.a
            and self.b == other.b
            and self.c == other.c
            and self.n == other.n
            and self.listed == other.listed
            and self.found == other.found
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.BAD_LINE:
            writer.write("the Bom's listing line \"", self.a, "\" is not path, mode, uid and gid")
        elif self.kind == Self.TWICE:
            writer.write("the Bom lists ", self.a, " twice")
        elif self.kind == Self.NOT_IN_PAYLOAD:
            writer.write("the Bom lists ", self.a, ", which the payload lacks")
        elif self.kind == Self.NOT_IN_BOM:
            writer.write("the payload holds ", self.a, ", which the Bom does not list")
        elif self.kind == Self.DIFFERS:
            writer.write(self.a, " is ", meta_debug(self.listed), " in the Bom and ", meta_debug(self.found), " in the payload")
        elif self.kind == Self.NOT_ROOT:
            writer.write(self.a, " is owned by uid ", self.n, ", not root")
        elif self.kind == Self.GROUP:
            writer.write(self.a, " is of group ", self.n, ", neither wheel nor admin")
        elif self.kind == Self.MODE:
            writer.write(
                self.a,
                " has mode ",
                _octal(self.n),
                ": a setuid, setgid or sticky bit, or writable by group or others",
            )
        elif self.kind == Self.SPECIAL:
            writer.write(self.a, " is a device, a fifo or a socket")
        elif self.kind == Self.NO_PLIST:
            writer.write("the run label ", self.a, " has no plist ", self.b, " in the payload")
        elif self.kind == Self.BAD_PLIST:
            writer.write(self.a, " is no property list of a job: ", self.b)
        elif self.kind == Self.LABEL:
            writer.write(self.a, ' has the Label "', self.b, '", not "', self.c, '"')
        else:
            writer.write(self.a, ' names the program "', self.b, '", which is no file of the payload')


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


def _digits(text: String, base: Int) -> Optional[Int]:
    """`text` as an unsigned number of `base`, `None` when it is empty or holds anything else."""
    var bytes = text.as_bytes()
    if len(bytes) == 0:
        return None
    var value = 0
    for b in bytes:
        var d = -1
        if b >= UInt8(ord("0")) and b <= UInt8(ord("9")):
            d = Int(b) - ord("0")
        if d < 0 or d >= base:
            return None
        value = value * base + d
        if value > 0xFFFFFFFF:
            return None
    return Optional[Int](value)


def parse_bom(listing: String) raises PayloadError -> Tree:
    """The `Bom`'s entries from `lsbom -p fmug`'s output, by logical path (`.` and `./x` as `/` and `/x`; `/` itself is not
    listed)."""
    var entries = Tree()
    for line in listing.split("\n"):
        var text = String(line)
        if text.byte_length() == 0:
            continue
        var fields = List[String]()
        for field in text.split("\t"):
            fields.append(String(field))
        if len(fields) != 4:
            raise PayloadError.bad_line(text)
        var path = fields[0].copy()
        if path == ".":
            continue
        if not path.startswith("./"):
            raise PayloadError.bad_line(text)
        var rest = String(path[byte=2:])
        var mode = _digits(fields[1], 8)
        var uid = _digits(fields[2], 10)
        var gid = _digits(fields[3], 10)
        if not mode or not uid or not gid:
            raise PayloadError.bad_line(text)
        var meta = Meta(Kind.of_mode(mode.value()), mode.value() & 0o7777, UInt32(uid.value()), UInt32(gid.value()))
        var logical = "/" + rest
        if entries.has(logical):
            raise PayloadError.twice(logical)
        entries.insert(logical, meta)
    return entries^


def check(bom: Tree, payload: Tree) raises PayloadError:
    """Checks the `Bom`'s entries against the expanded payload's: the same paths with the same kinds, modes and owners, and
    every entry against `owned`."""
    for entry in bom.entries:
        if not payload.has(entry.path):
            raise PayloadError.not_in_payload(entry.path)
    for entry in payload.entries:
        if not bom.has(entry.path):
            raise PayloadError.not_in_bom(entry.path)
    for entry in bom.entries:
        var found = payload.get(entry.path).value()
        if entry.meta != found:
            raise PayloadError.differs(entry.path, entry.meta, found)
        owned(entry.path, entry.meta)


def owned(path: String, meta: Meta) raises PayloadError:
    """The rules every entry of every package keeps: owned by root, of group `wheel` or `admin`, no setuid, setgid or sticky
    bit, not writable by group or others, no device or fifo."""
    if meta.uid != 0:
        raise PayloadError.not_root(path, Int(meta.uid))
    if Int(meta.gid) != GID_WHEEL and Int(meta.gid) != GID_ADMIN:
        raise PayloadError.group(path, Int(meta.gid))
    if meta.mode & 0o7022 != 0:
        raise PayloadError.mode(path, meta.mode)
    if meta.kind == Kind.OTHER:
        raise PayloadError.special(path)


def _program(job: PlistValue) -> String:
    """A job's program: `Program`, or else the first of `ProgramArguments`; empty when it names none."""
    try:
        if job.has("Program"):
            ref program = job.get("Program")
            if program.kind() == PlistKind.STRING:
                return program.as_string()
        if job.has("ProgramArguments"):
            ref args = job.get("ProgramArguments")
            if args.kind() == PlistKind.ARRAY and len(args) > 0:
                ref first = args.at(0)
                if first.kind() == PlistKind.STRING:
                    return first.as_string()
    except:
        pass
    return String()


def _label_of(job: PlistValue) -> String:
    try:
        if job.has("Label"):
            ref label = job.get("Label")
            if label.kind() == PlistKind.STRING:
                return label.as_string()
    except:
        pass
    return String()


def check_jobs(payload: String, bom: Tree, run: List[Label]) raises PayloadError:
    """Checks each `run` label's plist in the expanded payload at `payload` (which stands for `/`): its `Label` and a program
    (`Program`, else the first of `ProgramArguments`) that is a file of `bom`."""
    for label in run:
        var path = plist_path(label)
        var listed = bom.get(path)
        if not listed or listed.value().kind != Kind.FILE:
            raise PayloadError.no_plist(label.as_str(), path)
        var real = join(payload, String(path[byte=1:]))
        var bytes: List[UInt8]
        try:
            bytes = read_file(real)
        except e:
            raise PayloadError.bad_plist(path, String(e))
        var job: PlistValue
        try:
            job = read_plist(Span(bytes))
        except e:
            raise PayloadError.bad_plist(path, String(e))
        if job.kind() != PlistKind.DICTIONARY:
            raise PayloadError.bad_plist(path, "not a dictionary")
        var found = _label_of(job)
        if found != label.as_str():
            raise PayloadError.label(path, found, label.as_str())
        var program = _program(job)
        var in_bom = bom.get(program)
        if not in_bom or in_bom.value().kind != Kind.FILE:
            raise PayloadError.program(path, program)
